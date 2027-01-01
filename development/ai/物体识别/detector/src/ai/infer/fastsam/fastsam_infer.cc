#include "ai/infer/fastsam/fastsam_infer.h"
#include "hardware/vpu_decoder.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <unistd.h>

namespace {

inline float sigmoid(float x) {
    if (x >= 0.0f) {
        float e = std::exp(-x);
        return 1.0f / (1.0f + e);
    } else {
        float e = std::exp(x);
        return e / (1.0f + e);
    }
}

inline float compute_iou(const FastSamObject& a, const FastSamObject& b) {
    int x1 = std::max(a.left, b.left);
    int y1 = std::max(a.top, b.top);
    int x2 = std::min(a.right, b.right);
    int y2 = std::min(a.bottom, b.bottom);
    int inter_w = std::max(0, x2 - x1);
    int inter_h = std::max(0, y2 - y1);
    float inter = (float)(inter_w * inter_h);
    float area_a = (float)std::max(1, (a.right - a.left) * (a.bottom - a.top));
    float area_b = (float)std::max(1, (b.right - b.left) * (b.bottom - b.top));
    return inter / std::max(1.0f, area_a + area_b - inter);
}

bool file_exists(const std::string& p) {
    return !p.empty() && ::access(p.c_str(), R_OK) == 0;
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

float point_line_dist(const std::pair<float, float>& p,
                      const std::pair<float, float>& a,
                      const std::pair<float, float>& b) {
    float dx = b.first - a.first;
    float dy = b.second - a.second;
    float len_sq = dx * dx + dy * dy;
    if (len_sq < 1e-6f) {
        return std::hypot(p.first - a.first, p.second - a.second);
    }
    float t = ((p.first - a.first) * dx + (p.second - a.second) * dy) / len_sq;
    t = std::max(0.0f, std::min(1.0f, t));
    float px = a.first + t * dx;
    float py = a.second + t * dy;
    return std::hypot(p.first - px, p.second - py);
}

void rdp_simplify(const std::vector<std::pair<float, float>>& pts,
                  size_t start,
                  size_t end,
                  float eps,
                  std::vector<uint8_t>& keep) {
    if (end <= start + 1) return;
    float max_d = 0.0f;
    size_t max_i = start;
    for (size_t i = start + 1; i < end; ++i) {
        float d = point_line_dist(pts[i], pts[start], pts[end]);
        if (d > max_d) {
            max_d = d;
            max_i = i;
        }
    }
    if (max_d > eps && max_i > start) {
        keep[max_i] = 1;
        rdp_simplify(pts, start, max_i, eps, keep);
        rdp_simplify(pts, max_i, end, eps, keep);
    }
}

// 从 160x160 二值掩码（限定在 [bx1..bx2, by1..by2] 内）追踪最大外轮廓并简化到 <= 48 个顶点
std::vector<std::pair<float, float>> extract_contour_polygon(const uint8_t* mask,
                                                             int mw,
                                                             int mh,
                                                             int bx1,
                                                             int by1,
                                                             int bx2,
                                                             int by2,
                                                             float scale_x,
                                                             float scale_y) {
    int sx = -1, sy = -1;
    for (int y = by1; y <= by2 && sx < 0; ++y) {
        const uint8_t* row = mask + y * mw;
        for (int x = bx1; x <= bx2; ++x) {
            if (row[x]) {
                sx = x;
                sy = y;
                break;
            }
        }
    }
    if (sx < 0) return {};

    // Moore-neighbor 8-连通顺时针边界追踪
    static const int dx[8] = {1, 1, 0, -1, -1, -1, 0, 1};
    static const int dy[8] = {0, 1, 1, 1, 0, -1, -1, -1};

    std::vector<std::pair<float, float>> raw;
    raw.reserve(256);

    int cx = sx, cy = sy;
    int dir = 0; // 从上一个背景像素开始的搜索方向
    const int max_steps = 1200;

    for (int step = 0; step < max_steps; ++step) {
        raw.emplace_back(((float)cx + 0.5f) * scale_x, ((float)cy + 0.5f) * scale_y);

        int search_start = (dir + 5) & 7;
        bool found = false;
        int nx = cx, ny = cy, ndir = dir;
        for (int k = 0; k < 8; ++k) {
            int d = (search_start + k) & 7;
            int tx = cx + dx[d];
            int ty = cy + dy[d];
            if (tx >= bx1 && tx <= bx2 && ty >= by1 && ty <= by2 && mask[ty * mw + tx]) {
                nx = tx;
                ny = ty;
                ndir = d;
                found = true;
                break;
            }
        }
        if (!found) break;
        cx = nx;
        cy = ny;
        dir = ndir;
        if (cx == sx && cy == sy && step > 3) break;
    }

    if (raw.size() < 4) return raw;

    // 逐步提高 Douglas-Peucker 容差，将多边形控制在最多 48 个顶点
    float eps = 3.0f;
    std::vector<std::pair<float, float>> out;
    for (int iter = 0; iter < 6; ++iter) {
        std::vector<uint8_t> keep(raw.size(), 0);
        keep.front() = 1;
        keep.back() = 1;
        rdp_simplify(raw, 0, raw.size() - 1, eps, keep);
        out.clear();
        for (size_t i = 0; i < raw.size(); ++i) {
            if (keep[i]) out.push_back(raw[i]);
        }
        if (out.size() <= 48) break;
        eps *= 1.6f;
    }
    if (out.size() > 48) {
        std::vector<std::pair<float, float>> decimated;
        size_t step = (out.size() + 47) / 48;
        for (size_t i = 0; i < out.size(); i += step) {
            decimated.push_back(out[i]);
        }
        return decimated;
    }
    return out;
}

struct RawCand {
    FastSamObject obj;
    std::vector<float> mask_coeff;
};

} // namespace

FastSamInfer& FastSamInfer::instance() {
    static FastSamInfer inst;
    return inst;
}

FastSamInfer::FastSamInfer() : _last_used(std::chrono::steady_clock::now()) {}

FastSamInfer::~FastSamInfer() {
    _stop_watcher = true;
    if (_watcher_thread.joinable()) {
        _watcher_thread.join();
    }
    std::lock_guard<std::mutex> lk(_mutex);
    unload_locked();
}

void FastSamInfer::set_model_path(const std::string& path) {
    std::lock_guard<std::mutex> lk(_mutex);
    _model_path = path;
}

std::string FastSamInfer::find_model_path(const std::string& user_path) const {
    if (file_exists(user_path)) return user_path;
    if (file_exists(_model_path)) return _model_path;
    return "";
}

bool FastSamInfer::load(const std::string& user_path) {
    std::lock_guard<std::mutex> lk(_mutex);
    return load_locked(user_path);
}

void FastSamInfer::unload() {
    std::lock_guard<std::mutex> lk(_mutex);
    unload_locked();
}

void FastSamInfer::touch_locked() {
    _last_used = std::chrono::steady_clock::now();
}

void FastSamInfer::start_idle_watcher_locked() {
    if (_idle_timeout_sec <= 0) {
        return; // 常驻模式，不启动空闲卸载线程
    }
    if (_watcher_thread.joinable()) {
        _stop_watcher = true;
        _mutex.unlock();
        _watcher_thread.join();
        _mutex.lock();
    }
    _stop_watcher = false;
    _watcher_thread = std::thread([this]() {
        while (!_stop_watcher.load()) {
            std::this_thread::sleep_for(std::chrono::seconds(2));
            if (_stop_watcher.load()) break;

            std::lock_guard<std::mutex> lk(_mutex);
            if (!_is_loaded.load()) {
                break;
            }
            auto idle_sec = std::chrono::duration_cast<std::chrono::seconds>(
                                std::chrono::steady_clock::now() - _last_used)
                                .count();
            if (idle_sec >= _idle_timeout_sec) {
                fprintf(stderr, "[FastSamInfer] 空闲 %lds (>= %ds)，自动卸载释放内存\n",
                        (long)idle_sec, _idle_timeout_sec);
                unload_locked();
                break;
            }
        }
    });
}

bool FastSamInfer::load_locked(const std::string& user_path) {
    if (_is_loaded.load()) {
        touch_locked();
        return true;
    }

    std::string path = find_model_path(user_path);
    if (path.empty()) {
        fprintf(stderr, "[FastSamInfer] 未找到 fastsam_s.rknn\n");
        return false;
    }

    auto model_bytes = read_file_bytes(path);
    if (model_bytes.empty()) {
        fprintf(stderr, "[FastSamInfer] 读取模型失败: %s\n", path.c_str());
        return false;
    }

    auto t0 = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());

    rknn_context ctx = 0;
    int ret = rknn_init(&ctx, model_bytes.data(), (uint32_t)model_bytes.size(), 0, nullptr);
    if (ret < 0) {
        fprintf(stderr, "[FastSamInfer] rknn_init 失败: ret=%d, path=%s\n", ret, path.c_str());
        return false;
    }

    rknn_input_output_num io_num;
    memset(&io_num, 0, sizeof(io_num));
    ret = rknn_query(ctx, RKNN_QUERY_IN_OUT_NUM, &io_num, sizeof(io_num));
    if (ret < 0 || io_num.n_input < 1 || io_num.n_output < 2) {
        fprintf(stderr, "[FastSamInfer] io_num 异常: ret=%d, in=%u, out=%u\n",
                ret, io_num.n_input, io_num.n_output);
        rknn_destroy(ctx);
        return false;
    }

    _input_attrs.assign(io_num.n_input, rknn_tensor_attr{});
    for (uint32_t i = 0; i < io_num.n_input; ++i) {
        _input_attrs[i].index = i;
        rknn_query(ctx, RKNN_QUERY_INPUT_ATTR, &_input_attrs[i], sizeof(rknn_tensor_attr));
    }

    _output_attrs.assign(io_num.n_output, rknn_tensor_attr{});
    for (uint32_t i = 0; i < io_num.n_output; ++i) {
        _output_attrs[i].index = i;
        rknn_query(ctx, RKNN_QUERY_OUTPUT_ATTR, &_output_attrs[i], sizeof(rknn_tensor_attr));
    }

    if (_input_attrs[0].fmt == RKNN_TENSOR_NCHW) {
        _model_c = _input_attrs[0].dims[1];
        _model_h = _input_attrs[0].dims[2];
        _model_w = _input_attrs[0].dims[3];
    } else {
        _model_h = _input_attrs[0].dims[1];
        _model_w = _input_attrs[0].dims[2];
        _model_c = _input_attrs[0].dims[3];
    }

    _ctx = ctx;
    _model_path = path;
    _is_loaded = true;
    touch_locked();

    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                  std::chrono::steady_clock::now() - t0)
                  .count();
    fprintf(stderr, "[FastSamInfer] 按需加载成功: %s (%dx%dx%d, outputs=%u, 耗时 %ldms)\n",
            path.c_str(), _model_w, _model_h, _model_c, io_num.n_output, (long)ms);

    start_idle_watcher_locked();
    return true;
}

void FastSamInfer::unload_locked() {
    if (_ctx != 0) {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_destroy(_ctx);
        _ctx = 0;
    }
    _input_attrs.clear();
    _output_attrs.clear();
    _is_loaded = false;
}

bool FastSamInfer::segment(const image_buffer_t& rgb_640,
                           std::vector<FastSamObject>& out_objects,
                           float conf_thresh,
                           float nms_thresh,
                           int max_objects) {
    out_objects.clear();
    if (!rgb_640.virt_addr || rgb_640.width <= 0 || rgb_640.height <= 0) {
        return false;
    }

    std::lock_guard<std::mutex> lk(_mutex);
    if (!_is_loaded.load()) {
        if (!load_locked("")) {
            return false;
        }
    }
    touch_locked();

    const int in_w = _model_w;
    const int in_h = _model_h;

    // 准备输入 buffer（尺寸匹配时直接复用，否则最近邻缩放）
    std::vector<uint8_t> resized;
    uint8_t* input_ptr = rgb_640.virt_addr;
    if (rgb_640.width != in_w || rgb_640.height != in_h) {
        resized.resize((size_t)in_w * (size_t)in_h * 3);
        int sw = rgb_640.width_stride > 0 ? rgb_640.width_stride : rgb_640.width;
        for (int y = 0; y < in_h; ++y) {
            int sy = y * rgb_640.height / in_h;
            const uint8_t* srow = rgb_640.virt_addr + (size_t)sy * (size_t)sw * 3;
            uint8_t* drow = resized.data() + (size_t)y * (size_t)in_w * 3;
            for (int x = 0; x < in_w; ++x) {
                int sx = x * rgb_640.width / in_w;
                drow[x * 3 + 0] = srow[sx * 3 + 0];
                drow[x * 3 + 1] = srow[sx * 3 + 1];
                drow[x * 3 + 2] = srow[sx * 3 + 2];
            }
        }
        input_ptr = resized.data();
    }

    rknn_input inputs[1];
    memset(inputs, 0, sizeof(inputs));
    inputs[0].index = 0;
    inputs[0].type = RKNN_TENSOR_UINT8;
    inputs[0].fmt = RKNN_TENSOR_NHWC;
    inputs[0].size = (uint32_t)(in_w * in_h * 3);
    inputs[0].buf = input_ptr;

    const uint32_t n_out = (uint32_t)_output_attrs.size();
    std::vector<rknn_output> outputs(n_out);
    memset(outputs.data(), 0, sizeof(rknn_output) * n_out);
    for (uint32_t i = 0; i < n_out; ++i) {
        outputs[i].index = i;
        outputs[i].want_float = 1;
    }

    int ret = 0;
    {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        ret = rknn_inputs_set(_ctx, 1, inputs);
        if (ret < 0) {
            fprintf(stderr, "[FastSamInfer] rknn_inputs_set 失败: %d\n", ret);
            return false;
        }
        ret = rknn_run(_ctx, nullptr);
        if (ret < 0) {
            fprintf(stderr, "[FastSamInfer] rknn_run 失败: %d\n", ret);
            return false;
        }
        ret = rknn_outputs_get(_ctx, n_out, outputs.data(), nullptr);
        if (ret < 0) {
            fprintf(stderr, "[FastSamInfer] rknn_outputs_get 失败: %d\n", ret);
            return false;
        }
    }

    // 识别 det output (n_dims=3, 37x8400) 和 proto output (n_dims=4, 32x160x160)
    int det_idx = -1, proto_idx = -1;
    for (uint32_t i = 0; i < n_out; ++i) {
        if (_output_attrs[i].n_dims == 3 && det_idx < 0) det_idx = (int)i;
        else if (_output_attrs[i].n_dims == 4 && proto_idx < 0) proto_idx = (int)i;
    }
    if (det_idx < 0 || proto_idx < 0 || !outputs[det_idx].buf || !outputs[proto_idx].buf) {
        fprintf(stderr, "[FastSamInfer] 输出张量布局不符合预期 (det=%d, proto=%d)\n", det_idx, proto_idx);
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_ctx, n_out, outputs.data());
        return false;
    }

    const auto& da = _output_attrs[det_idx];
    const auto& pa = _output_attrs[proto_idx];
    const float* det_data = (const float*)outputs[det_idx].buf;
    const float* proto_data = (const float*)outputs[proto_idx].buf;

    // 兼容 [1, 37, 8400] 与 [1, 8400, 37]
    int channels = da.dims[1];
    int anchors = da.dims[2];
    bool transposed = false;
    if (channels > anchors) {
        std::swap(channels, anchors);
        transposed = true;
    }
    const int mask_dim = channels - 5;
    if (mask_dim <= 0) {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_ctx, n_out, outputs.data());
        return false;
    }

    const int proto_c = pa.dims[1];
    const int proto_h = pa.dims[2];
    const int proto_w = pa.dims[3];

    auto get_det = [&](int c, int a) -> float {
        return transposed ? det_data[a * channels + c] : det_data[c * anchors + a];
    };

    std::vector<RawCand> cands;
    cands.reserve(64);
    const int img_area = in_w * in_h;

    float max_score = -1e9f;
    for (int a = 0; a < anchors; ++a) {
        float score = get_det(4, a);
        if (score > max_score) max_score = score;
        if (score < conf_thresh) continue;

        float cx = get_det(0, a);
        float cy = get_det(1, a);
        float bw = get_det(2, a);
        float bh = get_det(3, a);
        int l = std::max(0, std::min(in_w - 1, (int)(cx - bw * 0.5f)));
        int t = std::max(0, std::min(in_h - 1, (int)(cy - bh * 0.5f)));
        int r = std::max(0, std::min(in_w - 1, (int)(cx + bw * 0.5f)));
        int b = std::max(0, std::min(in_h - 1, (int)(cy + bh * 0.5f)));
        int box_area = (r - l) * (b - t);
        if (box_area < 400 || box_area > (int)(img_area * 0.88f)) continue;

        RawCand rc;
        rc.obj.left = l;
        rc.obj.top = t;
        rc.obj.right = r;
        rc.obj.bottom = b;
        rc.obj.score = score;
        rc.obj.area = box_area;
        rc.mask_coeff.resize(mask_dim);
        for (int m = 0; m < mask_dim; ++m) {
            rc.mask_coeff[m] = get_det(5 + m, a);
        }
        cands.push_back(std::move(rc));
    }

    std::sort(cands.begin(), cands.end(),
              [](const RawCand& a, const RawCand& b) { return a.obj.score > b.obj.score; });

    std::vector<RawCand> kept;
    kept.reserve(max_objects);
    for (size_t i = 0; i < cands.size() && (int)kept.size() < max_objects; ++i) {
        bool suppressed = false;
        for (const auto& k : kept) {
            if (compute_iou(cands[i].obj, k.obj) > nms_thresh) {
                suppressed = true;
                break;
            }
        }
        if (!suppressed) {
            kept.push_back(std::move(cands[i]));
        }
    }

    // 为保留下来的目标生成掩码与不规则轮廓多边形
    const float sx_to_proto = (float)proto_w / (float)in_w;
    const float sy_to_proto = (float)proto_h / (float)in_h;
    const float proto_to_img_x = (float)in_w / (float)proto_w;
    const float proto_to_img_y = (float)in_h / (float)proto_h;
    const int use_c = std::min(proto_c, mask_dim);
    const int proto_hw = proto_h * proto_w;
    std::vector<uint8_t> bin_mask((size_t)proto_hw, 0);

    for (auto& k : kept) {
        int bx1 = std::max(0, std::min(proto_w - 1, (int)(k.obj.left * sx_to_proto)));
        int by1 = std::max(0, std::min(proto_h - 1, (int)(k.obj.top * sy_to_proto)));
        int bx2 = std::max(0, std::min(proto_w - 1, (int)(k.obj.right * sx_to_proto)));
        int by2 = std::max(0, std::min(proto_h - 1, (int)(k.obj.bottom * sy_to_proto)));

        memset(bin_mask.data(), 0, bin_mask.size());
        int mask_pixels = 0;
        for (int y = by1; y <= by2; ++y) {
            for (int x = bx1; x <= bx2; ++x) {
                float val = 0.0f;
                int pix = y * proto_w + x;
                for (int c = 0; c < use_c; ++c) {
                    val += k.mask_coeff[c] * proto_data[c * proto_hw + pix];
                }
                if (sigmoid(val) > 0.5f) {
                    bin_mask[pix] = 1;
                    ++mask_pixels;
                }
            }
        }
        if (mask_pixels < 12) continue;

        k.obj.polygon = extract_contour_polygon(bin_mask.data(), proto_w, proto_h,
                                                bx1, by1, bx2, by2,
                                                proto_to_img_x, proto_to_img_y);
        k.obj.area = (int)(mask_pixels * proto_to_img_x * proto_to_img_y);
        out_objects.push_back(std::move(k.obj));
    }

    fprintf(stderr, "[FastSamInfer] det_dims=[%u,%u,%u](t=%d) proto_dims=[%u,%u,%u,%u] max_score=%.3f cands=%zu kept=%zu out=%zu\n",
            da.dims[0], da.dims[1], da.dims[2], (int)transposed,
            pa.dims[0], pa.dims[1], pa.dims[2], pa.dims[3],
            max_score, cands.size(), kept.size(), out_objects.size());

    {
        std::lock_guard<std::mutex> npu_lk(get_global_npu_mutex());
        rknn_outputs_release(_ctx, n_out, outputs.data());
    }
    return true;
}
