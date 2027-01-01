#include "ai/infer/ppocr/ppocr_infer.h"
#include "hardware/rknn_model_loader.h"
#include "hardware/vpu_decoder.h"
#include "model_label.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <queue>
#include <unistd.h>

namespace {

std::vector<uint8_t> read_file_bytes(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) return {};
    std::streamsize sz = ifs.tellg();
    if (sz <= 0) return {};
    ifs.seekg(0, std::ios::beg);
    std::vector<uint8_t> buf((size_t)sz);
    if (!ifs.read(reinterpret_cast<char*>(buf.data()), sz)) return {};
    return buf;
}

bool init_rknn_basic(const std::string& path, rknn_app_context_t& ctx, const char* tag) {
    if (path.empty() || ::access(path.c_str(), R_OK) != 0) {
        fprintf(stderr, "[%s] 模型文件不存在: %s\n", tag, path.c_str());
        return false;
    }
    auto bytes = read_file_bytes(path);
    if (bytes.empty()) {
        fprintf(stderr, "[%s] 读取模型失败: %s\n", tag, path.c_str());
        return false;
    }
    std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
    int ret = rknn_init(&ctx.rknn_ctx, bytes.data(), (uint32_t)bytes.size(), 0, nullptr);
    if (ret < 0) {
        fprintf(stderr, "[%s] rknn_init 失败: %d\n", tag, ret);
        return false;
    }
    rknn_input_output_num io_num;
    memset(&io_num, 0, sizeof(io_num));
    if (rknn_query(ctx.rknn_ctx, RKNN_QUERY_IN_OUT_NUM, &io_num, sizeof(io_num)) < 0 ||
        io_num.n_input < 1 || io_num.n_output < 1) {
        rknn_destroy(ctx.rknn_ctx);
        memset(&ctx, 0, sizeof(ctx));
        return false;
    }
    ctx.io_num = io_num;
    ctx.input_attrs = (rknn_tensor_attr*)std::calloc(io_num.n_input, sizeof(rknn_tensor_attr));
    for (uint32_t i = 0; i < io_num.n_input; ++i) {
        ctx.input_attrs[i].index = i;
        rknn_query(ctx.rknn_ctx, RKNN_QUERY_INPUT_ATTR, &ctx.input_attrs[i], sizeof(rknn_tensor_attr));
    }
    ctx.output_attrs = (rknn_tensor_attr*)std::calloc(io_num.n_output, sizeof(rknn_tensor_attr));
    for (uint32_t i = 0; i < io_num.n_output; ++i) {
        ctx.output_attrs[i].index = i;
        rknn_query(ctx.rknn_ctx, RKNN_QUERY_OUTPUT_ATTR, &ctx.output_attrs[i], sizeof(rknn_tensor_attr));
    }
    if (ctx.input_attrs[0].fmt == RKNN_TENSOR_NCHW) {
        ctx.model_channel = ctx.input_attrs[0].dims[1];
        ctx.model_height = ctx.input_attrs[0].dims[2];
        ctx.model_width = ctx.input_attrs[0].dims[3];
    } else {
        ctx.model_height = ctx.input_attrs[0].dims[1];
        ctx.model_width = ctx.input_attrs[0].dims[2];
        ctx.model_channel = ctx.input_attrs[0].dims[3];
    }
    fprintf(stderr, "[%s] 初始化成功: %s (%dx%dx%d, outputs=%u)\n",
            tag, path.c_str(), ctx.model_width, ctx.model_height, ctx.model_channel, io_num.n_output);
    return true;
}

} // namespace

// ===================== PpocrDetInfer =====================

PpocrDetInfer::PpocrDetInfer(const std::string& model_id,
                             const std::string& model_path,
                             float thresh)
    : _model_id(model_id),
      _model_path(model_path),
      _thresh(thresh > 0.0f ? thresh : 0.30f),
      _labels({"text"}),
      _ctx_mutex(std::make_shared<std::mutex>()) {
    memset(&_app_ctx, 0, sizeof(_app_ctx));
}

PpocrDetInfer::~PpocrDetInfer() {
    release();
}

const char* PpocrDetInfer::get_label_name(int) {
    return "text";
}

const std::vector<std::string>& PpocrDetInfer::get_labels() const {
    return _labels;
}

bool PpocrDetInfer::allocate_buffers() {
    free_buffers();
    if (_app_ctx.model_width <= 0 || _app_ctx.model_height <= 0) return false;
    _input_buf_size = (size_t)_app_ctx.model_width * (size_t)_app_ctx.model_height * 3;
    _input_buf = std::malloc(_input_buf_size);
    return _input_buf != nullptr;
}

void PpocrDetInfer::free_buffers() {
    if (_input_buf) {
        std::free(_input_buf);
        _input_buf = nullptr;
        _input_buf_size = 0;
    }
}

bool PpocrDetInfer::init(const std::string& model_path, const std::string&) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (_is_initialized) return true;
    std::string mp = !model_path.empty() ? model_path : _model_path;
    std::string path = RknnModelLoader::instance().find_model_path(mp, _model_id);
    if (!init_rknn_basic(path, _app_ctx, "PpocrDetInfer")) return false;
    const char* const* lbls = get_model_labels_list(_model_id.c_str());
    if (lbls && lbls[0]) {
        _labels.clear();
        for (int i = 0; lbls[i] != nullptr; ++i) {
            _labels.emplace_back(lbls[i]);
        }
    }
    _model_path = path;
    if (!allocate_buffers()) {
        release();
        return false;
    }
    _is_initialized = true;
    return true;
}

void PpocrDetInfer::release() {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    free_buffers();
    if (!_is_shared_ctx && _app_ctx.rknn_ctx != 0) {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_destroy(_app_ctx.rknn_ctx);
        if (_app_ctx.input_attrs) std::free(_app_ctx.input_attrs);
        if (_app_ctx.output_attrs) std::free(_app_ctx.output_attrs);
    }
    memset(&_app_ctx, 0, sizeof(_app_ctx));
    _is_initialized = false;
    _master_model.reset();
}

std::shared_ptr<IModelInfer> PpocrDetInfer::clone(uint32_t core_mask) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized) return nullptr;
    auto c = std::make_shared<PpocrDetInfer>(_model_id, _model_path, _thresh);
    c->_app_ctx = _app_ctx;
    c->_is_shared_ctx = true;
    c->_core_mask = core_mask;
    c->_master_model = _master_model ? _master_model : shared_from_this();
    c->_ctx_mutex = _ctx_mutex;
    if (!c->allocate_buffers()) return nullptr;
    c->_is_initialized = true;
    return c;
}

bool PpocrDetInfer::run_and_decode(const letterbox_t& lb, int orig_w, int orig_h, DetectResult& result) {
    result.objects.clear();
    result.orig_width = orig_w;
    result.orig_height = orig_h;
    if (!_input_buf || _input_buf_size == 0) return false;

    rknn_input inputs[1];
    memset(inputs, 0, sizeof(inputs));
    inputs[0].index = 0;
    inputs[0].type = RKNN_TENSOR_UINT8;
    inputs[0].fmt = RKNN_TENSOR_NHWC;
    inputs[0].size = (uint32_t)_input_buf_size;
    inputs[0].buf = _input_buf;

    rknn_output outputs[1];
    memset(outputs, 0, sizeof(outputs));
    outputs[0].index = 0;
    outputs[0].want_float = 1;

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        if (rknn_inputs_set(_app_ctx.rknn_ctx, 1, inputs) < 0) return false;
        if (rknn_run(_app_ctx.rknn_ctx, nullptr) < 0) return false;
        if (rknn_outputs_get(_app_ctx.rknn_ctx, 1, outputs, nullptr) < 0) return false;
    }

    if (outputs[0].buf) {
        const auto& oa = _app_ctx.output_attrs[0];
        int map_h = (oa.n_dims == 4) ? oa.dims[2] : _app_ctx.model_height;
        int map_w = (oa.n_dims == 4) ? oa.dims[3] : _app_ctx.model_width;
        const float* prob = (const float*)outputs[0].buf;
        const int hw = map_h * map_w;

        std::vector<uint8_t> visited((size_t)hw, 0);
        std::queue<int> q;
        const int dx[4] = {1, -1, 0, 0};
        const int dy[4] = {0, 0, 1, -1};
        const float inv_scale = (lb.scale > 1e-6f) ? (1.0f / lb.scale) : 1.0f;
        const float sx = (float)_app_ctx.model_width / (float)std::max(1, map_w);
        const float sy = (float)_app_ctx.model_height / (float)std::max(1, map_h);

        for (int y = 0; y < map_h; ++y) {
            for (int x = 0; x < map_w; ++x) {
                int idx0 = y * map_w + x;
                if (visited[idx0] || prob[idx0] < _thresh) continue;
                visited[idx0] = 1;
                q.push(idx0);

                int cnt = 0, min_x = x, max_x = x, min_y = y, max_y = y;
                float sum_p = 0.0f;
                while (!q.empty()) {
                    int cur = q.front(); q.pop();
                    int cy = cur / map_w, cx = cur % map_w;
                    ++cnt;
                    sum_p += prob[cur];
                    if (cx < min_x) min_x = cx;
                    if (cx > max_x) max_x = cx;
                    if (cy < min_y) min_y = cy;
                    if (cy > max_y) max_y = cy;
                    for (int d = 0; d < 4; ++d) {
                        int nx = cx + dx[d], ny = cy + dy[d];
                        if (nx >= 0 && nx < map_w && ny >= 0 && ny < map_h) {
                            int nidx = ny * map_w + nx;
                            if (!visited[nidx] && prob[nidx] >= _thresh) {
                                visited[nidx] = 1;
                                q.push(nidx);
                            }
                        }
                    }
                }
                if (cnt < 24) continue;
                // 稍微外扩 3 像素以完整包住文字笔画
                int l = std::max(0, (int)(min_x * sx) - 3);
                int t = std::max(0, (int)(min_y * sy) - 3);
                int r = std::min(_app_ctx.model_width, (int)((max_x + 1) * sx) + 3);
                int b = std::min(_app_ctx.model_height, (int)((max_y + 1) * sy) + 3);

                int ol = std::max(0, std::min(orig_w, (int)(((float)l - (float)lb.x_pad) * inv_scale)));
                int ot = std::max(0, std::min(orig_h, (int)(((float)t - (float)lb.y_pad) * inv_scale)));
                int orr = std::max(0, std::min(orig_w, (int)(((float)r - (float)lb.x_pad) * inv_scale)));
                int ob = std::max(0, std::min(orig_h, (int)(((float)b - (float)lb.y_pad) * inv_scale)));
                if (orr - ol < 8 || ob - ot < 6) continue;

                YoloDetectObject obj;
                obj.model_id = _model_id;
                obj.class_id = 0;
                obj.label = "text";
                obj.score = sum_p / (float)cnt;
                obj.box[0] = ol; obj.box[1] = ot; obj.box[2] = orr; obj.box[3] = ob;
                if (orig_w > 0 && orig_h > 0) {
                    obj.rel_box[0] = (float)ol / (float)orig_w;
                    obj.rel_box[1] = (float)ot / (float)orig_h;
                    obj.rel_box[2] = (float)orr / (float)orig_w;
                    obj.rel_box[3] = (float)ob / (float)orig_h;
                }
                result.objects.push_back(std::move(obj));
            }
        }
    }

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_app_ctx.rknn_ctx, 1, outputs);
    }
    return true;
}

bool PpocrDetInfer::infer(image_buffer_t& img, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !img.virt_addr) return false;

    image_buffer_t dst;
    memset(&dst, 0, sizeof(dst));
    dst.width = _app_ctx.model_width;
    dst.height = _app_ctx.model_height;
    dst.width_stride = dst.width;
    dst.height_stride = dst.height;
    dst.format = IMAGE_FORMAT_RGB888;
    dst.virt_addr = static_cast<uint8_t*>(_input_buf);
    dst.size = (int)_input_buf_size;
    dst.fd = -1;

    letterbox_t lb;
    memset(&lb, 0, sizeof(lb));
    if (convert_image_with_letterbox(&img, &dst, &lb, 114) != 0) return false;
    return run_and_decode(lb, img.width, img.height, result);
}

bool PpocrDetInfer::infer_frame(const std::shared_ptr<VpuDecoder::FrameBuffer>& frame, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !frame || (frame->dma_fd < 0 && frame->data.empty())) return false;

    image_buffer_t dst;
    memset(&dst, 0, sizeof(dst));
    dst.width = _app_ctx.model_width;
    dst.height = _app_ctx.model_height;
    dst.width_stride = dst.width;
    dst.height_stride = dst.height;
    dst.format = IMAGE_FORMAT_RGB888;
    dst.virt_addr = static_cast<uint8_t*>(_input_buf);
    dst.size = (int)_input_buf_size;
    dst.fd = -1;

    letterbox_t lb;
    memset(&lb, 0, sizeof(lb));
    int orig_w = 0, orig_h = 0;
    if (!VpuDecoder::letterbox_frame(frame, &dst, &lb, &orig_w, &orig_h)) return false;
    return run_and_decode(lb, orig_w, orig_h, result);
}

// ===================== PpocrRecInfer =====================

PpocrRecInfer::PpocrRecInfer(const std::string& model_id,
                             const std::string& model_path,
                             const std::string& dict_path)
    : _model_id(model_id),
      _model_path(model_path),
      _dict_path(dict_path),
      _labels({"text"}),
      _dict(std::make_shared<std::vector<std::string>>()),
      _ctx_mutex(std::make_shared<std::mutex>()) {
    memset(&_app_ctx, 0, sizeof(_app_ctx));
}

PpocrRecInfer::~PpocrRecInfer() {
    release();
}

const char* PpocrRecInfer::get_label_name(int) {
    return "text";
}

const std::vector<std::string>& PpocrRecInfer::get_labels() const {
    return _labels;
}

bool PpocrRecInfer::load_dict(const std::string& path) {
    _dict->clear();
    _dict->push_back(""); // index 0 = CTC blank
    // 优先从内嵌 model_label 静态库加载字典（零外部文件依赖）
    const char* const* embedded = get_model_labels_list(_model_id.c_str());
    if (embedded && embedded[0]) {
        for (int i = 0; embedded[i] != nullptr; ++i) {
            _dict->emplace_back(embedded[i]);
        }
        _dict->push_back(" ");
        return true;
    }
    if (!path.empty() && ::access(path.c_str(), R_OK) == 0) {
        std::ifstream ifs(path);
        std::string line;
        while (std::getline(ifs, line)) {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            _dict->push_back(line);
        }
        _dict->push_back(" ");
        return true;
    }
    // 无外部字典时回退常见数字/字母/符号（至少支持英文铭牌与数字读数）
    const char* ascii = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-:/_ ";
    for (const char* p = ascii; *p; ++p) {
        _dict->emplace_back(1, *p);
    }
    return false;
}

bool PpocrRecInfer::allocate_buffers() {
    free_buffers();
    if (_app_ctx.model_width <= 0 || _app_ctx.model_height <= 0) return false;
    _input_buf_size = (size_t)_app_ctx.model_width * (size_t)_app_ctx.model_height * 3;
    _input_buf = std::malloc(_input_buf_size);
    return _input_buf != nullptr;
}

void PpocrRecInfer::free_buffers() {
    if (_input_buf) {
        std::free(_input_buf);
        _input_buf = nullptr;
        _input_buf_size = 0;
    }
}

bool PpocrRecInfer::init(const std::string& model_path, const std::string& label_path) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (_is_initialized) return true;
    std::string mp = !model_path.empty() ? model_path : _model_path;
    std::string path = RknnModelLoader::instance().find_model_path(mp, _model_id);
    if (!init_rknn_basic(path, _app_ctx, "PpocrRecInfer")) return false;
    std::string dp = !label_path.empty() ? label_path : _dict_path;
    load_dict(dp);
    _model_path = path;
    _dict_path = dp;
    if (!allocate_buffers()) {
        release();
        return false;
    }
    _is_initialized = true;
    return true;
}

void PpocrRecInfer::release() {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    free_buffers();
    if (!_is_shared_ctx && _app_ctx.rknn_ctx != 0) {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_destroy(_app_ctx.rknn_ctx);
        if (_app_ctx.input_attrs) std::free(_app_ctx.input_attrs);
        if (_app_ctx.output_attrs) std::free(_app_ctx.output_attrs);
    }
    memset(&_app_ctx, 0, sizeof(_app_ctx));
    _is_initialized = false;
    _master_model.reset();
}

std::shared_ptr<IModelInfer> PpocrRecInfer::clone(uint32_t core_mask) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized) return nullptr;
    auto c = std::make_shared<PpocrRecInfer>(_model_id, _model_path, _dict_path);
    c->_app_ctx = _app_ctx;
    c->_dict = _dict;
    c->_is_shared_ctx = true;
    c->_core_mask = core_mask;
    c->_master_model = _master_model ? _master_model : shared_from_this();
    c->_ctx_mutex = _ctx_mutex;
    if (!c->allocate_buffers()) return nullptr;
    c->_is_initialized = true;
    return c;
}

bool PpocrRecInfer::recognize_crop(const uint8_t* rgb, int w, int h, int stride_w,
                                   std::string& out_text, float& out_score) {
    out_text.clear();
    out_score = 0.0f;
    if (!rgb || w <= 0 || h <= 0 || !_input_buf) return false;

    const int dst_w = _app_ctx.model_width;
    const int dst_h = _app_ctx.model_height;
    uint8_t* dst = static_cast<uint8_t*>(_input_buf);
    for (int y = 0; y < dst_h; ++y) {
        int sy = std::min(h - 1, y * h / dst_h);
        const uint8_t* srow = rgb + (size_t)sy * (size_t)stride_w * 3;
        uint8_t* drow = dst + (size_t)y * (size_t)dst_w * 3;
        for (int x = 0; x < dst_w; ++x) {
            int sx = std::min(w - 1, x * w / dst_w);
            drow[x * 3 + 0] = srow[sx * 3 + 0];
            drow[x * 3 + 1] = srow[sx * 3 + 1];
            drow[x * 3 + 2] = srow[sx * 3 + 2];
        }
    }

    rknn_input inputs[1];
    memset(inputs, 0, sizeof(inputs));
    inputs[0].index = 0;
    inputs[0].type = RKNN_TENSOR_UINT8;
    inputs[0].fmt = RKNN_TENSOR_NHWC;
    inputs[0].size = (uint32_t)_input_buf_size;
    inputs[0].buf = _input_buf;

    rknn_output outputs[1];
    memset(outputs, 0, sizeof(outputs));
    outputs[0].index = 0;
    outputs[0].want_float = 1;

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        if (rknn_inputs_set(_app_ctx.rknn_ctx, 1, inputs) < 0) return false;
        if (rknn_run(_app_ctx.rknn_ctx, nullptr) < 0) return false;
        if (rknn_outputs_get(_app_ctx.rknn_ctx, 1, outputs, nullptr) < 0) return false;
    }

    if (outputs[0].buf && _app_ctx.output_attrs[0].n_dims == 3) {
        const auto& oa = _app_ctx.output_attrs[0];
        int seq_len = oa.dims[1];
        int vocab = oa.dims[2];
        const float* data = (const float*)outputs[0].buf;

        int prev_idx = -1;
        int char_cnt = 0;
        float score_sum = 0.0f;
        for (int t = 0; t < seq_len; ++t) {
            const float* row = data + t * vocab;
            int best_i = 0;
            float best_v = row[0];
            for (int v = 1; v < vocab; ++v) {
                if (row[v] > best_v) {
                    best_v = row[v];
                    best_i = v;
                }
            }
            if (best_i > 0 && best_i != prev_idx && best_i < (int)_dict->size()) {
                out_text += (*_dict)[best_i];
                score_sum += best_v;
                ++char_cnt;
            }
            prev_idx = best_i;
        }
        if (char_cnt > 0) out_score = score_sum / (float)char_cnt;
    }

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_app_ctx.rknn_ctx, 1, outputs);
    }
    return true;
}

bool PpocrRecInfer::infer(image_buffer_t& img, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !img.virt_addr || img.width <= 0 || img.height <= 0) return false;

    const int sw = img.width_stride > 0 ? img.width_stride : img.width;
    if (result.objects.empty()) {
        // InferGroup 级联调用：传入的 img 本身就是裁剪好的文字区域，识别后写入统一字段 obj.text
        std::string txt;
        float sc = 0.0f;
        if (recognize_crop(img.virt_addr, img.width, img.height, sw, txt, sc) && !txt.empty()) {
            YoloDetectObject obj;
            obj.model_id = _model_id;
            obj.class_id = 0;
            obj.label = "text";
            obj.text = txt;
            obj.score = sc;
            obj.box[0] = 0; obj.box[1] = 0; obj.box[2] = img.width; obj.box[3] = img.height;
            obj.rel_box[0] = 0.0f; obj.rel_box[1] = 0.0f; obj.rel_box[2] = 1.0f; obj.rel_box[3] = 1.0f;
            result.objects.push_back(std::move(obj));
            return true;
        }
        return false;
    }

    for (auto& obj : result.objects) {
        int l = std::max(0, std::min(img.width - 1, obj.box[0]));
        int t = std::max(0, std::min(img.height - 1, obj.box[1]));
        int r = std::max(l + 1, std::min(img.width, obj.box[2]));
        int b = std::max(t + 1, std::min(img.height, obj.box[3]));
        const uint8_t* crop_ptr = img.virt_addr + ((size_t)t * (size_t)sw + (size_t)l) * 3;
        std::string txt;
        float sc = 0.0f;
        if (recognize_crop(crop_ptr, r - l, b - t, sw, txt, sc) && !txt.empty()) {
            obj.text = txt;
            obj.score = sc;
        }
    }
    return true;
}

bool PpocrRecInfer::infer_frame(const std::shared_ptr<VpuDecoder::FrameBuffer>& frame, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !frame || result.objects.empty()) return true;

    // 使用 frame 尺寸做 RGB 转换后再裁剪识别
    int w = result.orig_width > 0 ? result.orig_width : 640;
    int h = result.orig_height > 0 ? result.orig_height : 640;
    std::vector<uint8_t> rgb((size_t)w * (size_t)h * 3);
    image_buffer_t dst;
    memset(&dst, 0, sizeof(dst));
    dst.width = w;
    dst.height = h;
    dst.width_stride = w;
    dst.height_stride = h;
    dst.format = IMAGE_FORMAT_RGB888;
    dst.virt_addr = rgb.data();
    dst.size = (int)rgb.size();
    dst.fd = -1;

    letterbox_t lb;
    memset(&lb, 0, sizeof(lb));
    int orig_w = 0, orig_h = 0;
    if (!VpuDecoder::letterbox_frame(frame, &dst, &lb, &orig_w, &orig_h)) {
        return false;
    }
    return infer(dst, result);
}
