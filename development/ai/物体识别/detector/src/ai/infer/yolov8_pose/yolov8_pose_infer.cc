#include "ai/infer/yolov8_pose/yolov8_pose_infer.h"
#include "hardware/rknn_model_loader.h"
#include "hardware/vpu_decoder.h"
#include "model_label.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <unistd.h>

namespace {

struct PoseCand {
    int left = 0;
    int top = 0;
    int right = 0;
    int bottom = 0;
    float score = 0.0f;
    float kpts[17][3];
};

inline float box_iou(const PoseCand& a, const PoseCand& b) {
    int x1 = std::max(a.left, b.left);
    int y1 = std::max(a.top, b.top);
    int x2 = std::min(a.right, b.right);
    int y2 = std::min(a.bottom, b.bottom);
    float inter = (float)(std::max(0, x2 - x1) * std::max(0, y2 - y1));
    float area_a = (float)std::max(1, (a.right - a.left) * (a.bottom - a.top));
    float area_b = (float)std::max(1, (b.right - b.left) * (b.bottom - b.top));
    return inter / std::max(1.0f, area_a + area_b - inter);
}

// 基于 17 关键点躯干倾角 + 外接框长宽比的摔倒判定
inline bool is_falling_pose(const PoseCand& c) {
    float bw = (float)std::max(1, c.right - c.left);
    float bh = (float)std::max(1, c.bottom - c.top);

    // 肩部中点 (5,6) 与胯部中点 (11,12)
    float lsh_c = c.kpts[5][2], rsh_c = c.kpts[6][2];
    float lhp_c = c.kpts[11][2], rhp_c = c.kpts[12][2];

    if ((lsh_c > 0.35f || rsh_c > 0.35f) && (lhp_c > 0.35f || rhp_c > 0.35f)) {
        float sh_x = 0.0f, sh_y = 0.0f, sh_w = 0.0f;
        if (lsh_c > 0.35f) { sh_x += c.kpts[5][0]; sh_y += c.kpts[5][1]; sh_w += 1.0f; }
        if (rsh_c > 0.35f) { sh_x += c.kpts[6][0]; sh_y += c.kpts[6][1]; sh_w += 1.0f; }
        sh_x /= sh_w; sh_y /= sh_w;

        float hp_x = 0.0f, hp_y = 0.0f, hp_w = 0.0f;
        if (lhp_c > 0.35f) { hp_x += c.kpts[11][0]; hp_y += c.kpts[11][1]; hp_w += 1.0f; }
        if (rhp_c > 0.35f) { hp_x += c.kpts[12][0]; hp_y += c.kpts[12][1]; hp_w += 1.0f; }
        hp_x /= hp_w; hp_y /= hp_w;

        float dx = std::fabs(sh_x - hp_x);
        float dy = std::fabs(sh_y - hp_y);
        // 躯干接近水平（倾角 > 50°）
        if (dx > dy * 1.19f) {
            return true;
        }
    }
    // 兜底：宽高比明显大于 1.25 视为横向躺倒
    return (bw / bh) > 1.25f;
}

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

} // namespace

Yolov8PoseInfer::Yolov8PoseInfer(const std::string& model_id,
                                 const std::string& model_path,
                                 float conf_thresh,
                                 float nms_thresh)
    : _model_id(model_id),
      _model_path(model_path),
      _conf_thresh(conf_thresh > 0.0f ? conf_thresh : 0.45f),
      _nms_thresh(nms_thresh > 0.0f ? nms_thresh : 0.45f),
      _labels({"person", "fall"}),
      _ctx_mutex(std::make_shared<std::mutex>()) {
    memset(&_app_ctx, 0, sizeof(_app_ctx));
}

Yolov8PoseInfer::~Yolov8PoseInfer() {
    release();
}

const char* Yolov8PoseInfer::get_label_name(int cls_id) {
    if (cls_id >= 0 && cls_id < (int)_labels.size()) {
        return _labels[cls_id].c_str();
    }
    return "unknown";
}

const std::vector<std::string>& Yolov8PoseInfer::get_labels() const {
    return _labels;
}

bool Yolov8PoseInfer::allocate_buffers() {
    free_buffers();
    if (_app_ctx.model_width <= 0 || _app_ctx.model_height <= 0) {
        return false;
    }
    _input_buf_size = (size_t)_app_ctx.model_width * (size_t)_app_ctx.model_height * 3;
    _input_buf = std::malloc(_input_buf_size);
    if (!_input_buf) {
        _input_buf_size = 0;
        return false;
    }
    _work_rgb_buf.resize(_input_buf_size);
    return true;
}

void Yolov8PoseInfer::free_buffers() {
    if (_input_buf) {
        std::free(_input_buf);
        _input_buf = nullptr;
        _input_buf_size = 0;
    }
    _work_rgb_buf.clear();
}

bool Yolov8PoseInfer::init(const std::string& model_path, const std::string&) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (_is_initialized) {
        return true;
    }
    std::string mp = !model_path.empty() ? model_path : _model_path;
    std::string path = RknnModelLoader::instance().find_model_path(mp, _model_id);
    if (path.empty() || ::access(path.c_str(), R_OK) != 0) {
        fprintf(stderr, "[Yolov8PoseInfer:%s] 模型文件不存在: %s\n", _model_id.c_str(), path.c_str());
        return false;
    }
    const char* const* lbls = get_model_labels_list(_model_id.c_str());
    if (lbls && lbls[0]) {
        _labels.clear();
        for (int i = 0; lbls[i] != nullptr; ++i) {
            _labels.emplace_back(lbls[i]);
        }
    }
    auto bytes = read_file_bytes(path);
    if (bytes.empty()) {
        fprintf(stderr, "[Yolov8PoseInfer:%s] 读取模型失败: %s\n", _model_id.c_str(), path.c_str());
        return false;
    }

    std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
    int ret = rknn_init(&_app_ctx.rknn_ctx, bytes.data(), (uint32_t)bytes.size(), 0, nullptr);
    if (ret < 0) {
        fprintf(stderr, "[Yolov8PoseInfer:%s] rknn_init 失败: %d\n", _model_id.c_str(), ret);
        return false;
    }

    rknn_input_output_num io_num;
    memset(&io_num, 0, sizeof(io_num));
    ret = rknn_query(_app_ctx.rknn_ctx, RKNN_QUERY_IN_OUT_NUM, &io_num, sizeof(io_num));
    if (ret < 0 || io_num.n_input < 1 || io_num.n_output < 1) {
        rknn_destroy(_app_ctx.rknn_ctx);
        memset(&_app_ctx, 0, sizeof(_app_ctx));
        return false;
    }
    _app_ctx.io_num = io_num;

    _app_ctx.input_attrs = (rknn_tensor_attr*)std::calloc(io_num.n_input, sizeof(rknn_tensor_attr));
    for (uint32_t i = 0; i < io_num.n_input; ++i) {
        _app_ctx.input_attrs[i].index = i;
        rknn_query(_app_ctx.rknn_ctx, RKNN_QUERY_INPUT_ATTR, &_app_ctx.input_attrs[i], sizeof(rknn_tensor_attr));
    }

    _app_ctx.output_attrs = (rknn_tensor_attr*)std::calloc(io_num.n_output, sizeof(rknn_tensor_attr));
    for (uint32_t i = 0; i < io_num.n_output; ++i) {
        _app_ctx.output_attrs[i].index = i;
        rknn_query(_app_ctx.rknn_ctx, RKNN_QUERY_OUTPUT_ATTR, &_app_ctx.output_attrs[i], sizeof(rknn_tensor_attr));
    }

    if (_app_ctx.input_attrs[0].fmt == RKNN_TENSOR_NCHW) {
        _app_ctx.model_channel = _app_ctx.input_attrs[0].dims[1];
        _app_ctx.model_height = _app_ctx.input_attrs[0].dims[2];
        _app_ctx.model_width = _app_ctx.input_attrs[0].dims[3];
    } else {
        _app_ctx.model_height = _app_ctx.input_attrs[0].dims[1];
        _app_ctx.model_width = _app_ctx.input_attrs[0].dims[2];
        _app_ctx.model_channel = _app_ctx.input_attrs[0].dims[3];
    }

    _model_path = path;
    if (!allocate_buffers()) {
        release();
        return false;
    }

    _is_initialized = true;
    fprintf(stderr, "[Yolov8PoseInfer:%s] 初始化成功: %s (%dx%dx%d, outputs=%u)\n",
            _model_id.c_str(), path.c_str(),
            _app_ctx.model_width, _app_ctx.model_height, _app_ctx.model_channel,
            io_num.n_output);
    return true;
}

void Yolov8PoseInfer::release() {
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

std::shared_ptr<IModelInfer> Yolov8PoseInfer::clone(uint32_t core_mask) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized) {
        return nullptr;
    }
    auto c = std::make_shared<Yolov8PoseInfer>(_model_id, _model_path, _conf_thresh, _nms_thresh);
    c->_app_ctx = _app_ctx;
    c->_is_shared_ctx = true;
    c->_core_mask = core_mask;
    c->_master_model = _master_model ? _master_model : shared_from_this();
    c->_ctx_mutex = _ctx_mutex;
    if (!c->allocate_buffers()) {
        return nullptr;
    }
    c->_is_initialized = true;
    return c;
}

bool Yolov8PoseInfer::run_and_decode(const letterbox_t& lb, int orig_w, int orig_h, DetectResult& result) {
    result.objects.clear();
    result.orig_width = orig_w;
    result.orig_height = orig_h;

    if (!_input_buf || _input_buf_size == 0) {
        return false;
    }

    rknn_input inputs[1];
    memset(inputs, 0, sizeof(inputs));
    inputs[0].index = 0;
    inputs[0].type = RKNN_TENSOR_UINT8;
    inputs[0].fmt = RKNN_TENSOR_NHWC;
    inputs[0].size = (uint32_t)_input_buf_size;
    inputs[0].buf = _input_buf;

    const uint32_t n_out = _app_ctx.io_num.n_output;
    std::vector<rknn_output> outputs(n_out);
    memset(outputs.data(), 0, sizeof(rknn_output) * n_out);
    for (uint32_t i = 0; i < n_out; ++i) {
        outputs[i].index = i;
        outputs[i].want_float = 1;
    }

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        if (rknn_inputs_set(_app_ctx.rknn_ctx, 1, inputs) < 0) return false;
        if (rknn_run(_app_ctx.rknn_ctx, nullptr) < 0) return false;
        if (rknn_outputs_get(_app_ctx.rknn_ctx, n_out, outputs.data(), nullptr) < 0) return false;
    }

    // 兼容单输出 [1, 56, 8400] 或 [1, 8400, 56]
    std::vector<PoseCand> cands;
    if (n_out >= 1 && outputs[0].buf && _app_ctx.output_attrs[0].n_dims == 3) {
        const auto& a = _app_ctx.output_attrs[0];
        const float* data = (const float*)outputs[0].buf;
        int ch = a.dims[1];
        int anchors = a.dims[2];
        bool transposed = false;
        if (ch > anchors) {
            std::swap(ch, anchors);
            transposed = true;
        }
        auto get_v = [&](int c, int i) -> float {
            return transposed ? data[i * ch + c] : data[c * anchors + i];
        };

        if (ch >= 5 + 17 * 3) {
            for (int i = 0; i < anchors; ++i) {
                float score = get_v(4, i);
                if (score < _conf_thresh) continue;
                float cx = get_v(0, i);
                float cy = get_v(1, i);
                float bw = get_v(2, i);
                float bh = get_v(3, i);

                PoseCand pc;
                pc.left = (int)(cx - bw * 0.5f);
                pc.top = (int)(cy - bh * 0.5f);
                pc.right = (int)(cx + bw * 0.5f);
                pc.bottom = (int)(cy + bh * 0.5f);
                pc.score = score;
                for (int k = 0; k < 17; ++k) {
                    pc.kpts[k][0] = get_v(5 + k * 3 + 0, i);
                    pc.kpts[k][1] = get_v(5 + k * 3 + 1, i);
                    pc.kpts[k][2] = get_v(5 + k * 3 + 2, i);
                }
                cands.push_back(pc);
            }
        }
    }

    {
        std::lock_guard<std::mutex> ctx_lk(*_ctx_mutex);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_app_ctx.rknn_ctx, n_out, outputs.data());
    }

    std::sort(cands.begin(), cands.end(),
              [](const PoseCand& a, const PoseCand& b) { return a.score > b.score; });

    const float inv_scale = (lb.scale > 1e-6f) ? (1.0f / lb.scale) : 1.0f;
    std::vector<PoseCand> kept;
    for (const auto& c : cands) {
        bool sup = false;
        for (const auto& k : kept) {
            if (box_iou(c, k) > _nms_thresh) {
                sup = true;
                break;
            }
        }
        if (sup) continue;
        kept.push_back(c);

        bool falling = is_falling_pose(c);
        YoloDetectObject obj;
        obj.model_id = _model_id;
        obj.class_id = falling ? 1 : 0;
        obj.label = falling ? "fall" : "person";
        obj.score = c.score;

        int ol = std::max(0, std::min(orig_w, (int)(((float)c.left - (float)lb.x_pad) * inv_scale)));
        int ot = std::max(0, std::min(orig_h, (int)(((float)c.top - (float)lb.y_pad) * inv_scale)));
        int orr = std::max(0, std::min(orig_w, (int)(((float)c.right - (float)lb.x_pad) * inv_scale)));
        int ob = std::max(0, std::min(orig_h, (int)(((float)c.bottom - (float)lb.y_pad) * inv_scale)));
        obj.box[0] = ol;
        obj.box[1] = ot;
        obj.box[2] = orr;
        obj.box[3] = ob;
        if (orig_w > 0 && orig_h > 0) {
            obj.rel_box[0] = (float)ol / (float)orig_w;
            obj.rel_box[1] = (float)ot / (float)orig_h;
            obj.rel_box[2] = (float)orr / (float)orig_w;
            obj.rel_box[3] = (float)ob / (float)orig_h;
        }
        obj.keypoints.reserve(17 * 3);
        for (int k = 0; k < 17; ++k) {
            float kx = std::max(0.0f, std::min((float)orig_w, (c.kpts[k][0] - (float)lb.x_pad) * inv_scale));
            float ky = std::max(0.0f, std::min((float)orig_h, (c.kpts[k][1] - (float)lb.y_pad) * inv_scale));
            obj.keypoints.push_back(kx);
            obj.keypoints.push_back(ky);
            obj.keypoints.push_back(c.kpts[k][2]);
        }
        result.objects.push_back(std::move(obj));
    }

    return true;
}

bool Yolov8PoseInfer::infer(image_buffer_t& img, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !img.virt_addr || img.width <= 0 || img.height <= 0) {
        return false;
    }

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
    if (convert_image_with_letterbox(&img, &dst, &lb, 114) != 0) {
        return false;
    }
    return run_and_decode(lb, img.width, img.height, result);
}

bool Yolov8PoseInfer::infer_frame(const std::shared_ptr<VpuDecoder::FrameBuffer>& frame, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lk(_mutex);
    if (!_is_initialized || !frame || (frame->dma_fd < 0 && frame->data.empty())) {
        return false;
    }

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
    if (!VpuDecoder::letterbox_frame(frame, &dst, &lb, &orig_w, &orig_h)) {
        return false;
    }
    return run_and_decode(lb, orig_w, orig_h, result);
}
