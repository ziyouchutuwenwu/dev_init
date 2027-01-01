#include "ai/infer/dinov2/dinov2_infer.h"
#include "hardware/rknn_model_loader.h"
#include "image_utils.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <unistd.h>

static std::mutex s_dinov2_shared_mutex;
static std::mutex s_dinov2_core_mutexes[4];
static const std::vector<std::string> s_empty_dinov2_labels;

DinoV2Infer::DinoV2Infer(const std::string& model_id,
                         const std::string& model_path,
                         float sim_thresh)
    : _model_id(model_id),
      _model_path(model_path),
      _feature_dim(0),
      _config(std::make_shared<DinoV2Config>()),
      _config_mutex(std::make_shared<std::mutex>()),
      _labels(std::make_shared<std::vector<std::string>>()),
      _templates(std::make_shared<std::vector<DinoV2Template>>()),
      _templates_mutex(std::make_shared<std::mutex>()),
      _is_initialized(false),
      _is_shared_ctx(false),
      _core_mask(0),
      _input_buf(nullptr),
      _input_buf_size(0) {
    _config->sim_threshold = sim_thresh > 0.0f ? sim_thresh : 0.70f;
    memset(&_app_ctx, 0, sizeof(rknn_app_context_t));
}

DinoV2Infer::~DinoV2Infer() {
    release();
}

std::string DinoV2Infer::find_model_path(const std::string& user_path) {
    std::string path_to_try = !user_path.empty() ? user_path : _model_path;
    return RknnModelLoader::instance().find_model_path(path_to_try, _model_id);
}

void DinoV2Infer::l2_normalize(std::vector<float>& vec) {
    double sum_sq = 0.0;
    for (float v : vec) {
        sum_sq += (double)v * (double)v;
    }
    if (sum_sq <= 1e-12) {
        return;
    }
    float inv_norm = (float)(1.0 / std::sqrt(sum_sq));
    for (float& v : vec) {
        v *= inv_norm;
    }
}

float DinoV2Infer::cosine_dot(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.size() != b.size() || a.empty()) {
        return -1.0f;
    }
    double dot = 0.0;
    for (size_t i = 0; i < a.size(); ++i) {
        dot += (double)a[i] * (double)b[i];
    }
    return (float)dot;
}

bool DinoV2Infer::allocate_buffers() {
    free_buffers();

    if (_app_ctx.model_width <= 0 || _app_ctx.model_height <= 0 || _app_ctx.model_channel <= 0) {
        return false;
    }

    size_t raw_size = (size_t)_app_ctx.model_width * _app_ctx.model_height * _app_ctx.model_channel;
    _input_buf_size = ((raw_size + 4095) / 4096) * 4096 + 4096;
    _input_buf = nullptr;
    if (posix_memalign(&_input_buf, 4096, _input_buf_size) != 0 || !_input_buf) {
        _input_buf = malloc(_input_buf_size);
    }
    if (!_input_buf) {
        return false;
    }
    memset(_input_buf, 0, _input_buf_size);
    return true;
}

void DinoV2Infer::free_buffers() {
    if (_input_buf) {
        free(_input_buf);
        _input_buf = nullptr;
        _input_buf_size = 0;
    }
    _work_rgb_buf.clear();
    _work_rgb_buf.shrink_to_fit();
}

void DinoV2Infer::rebuild_labels_locked() {
    _labels->clear();
    for (auto& tpl : *_templates) {
        int cls_id = -1;
        for (size_t i = 0; i < _labels->size(); ++i) {
            if ((*_labels)[i] == tpl.label) {
                cls_id = (int)i;
                break;
            }
        }
        if (cls_id < 0) {
            cls_id = (int)_labels->size();
            _labels->push_back(tpl.label);
        }
        tpl.class_id = cls_id;
    }
}

bool DinoV2Infer::init(const std::string& model_path, const std::string& label_path) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    if (_is_initialized) {
        return true;
    }

    std::string mp = !_model_path.empty() ? _model_path : model_path;
    _model_path = find_model_path(mp);

    if (_model_path.empty() || access(_model_path.c_str(), R_OK) != 0) {
        fprintf(stderr, "[%s] 模型加载失败: 找不到模型文件或不可读取 (path=%s)\n",
                _model_id.c_str(), _model_path.empty() ? mp.c_str() : _model_path.c_str());
        return false;
    }

    int ret = RknnModelLoader::instance().init_model(_model_path, &_app_ctx, _model_id, _model_id);
    if (ret < 0) {
        fprintf(stderr, "[%s] 模型加载失败: 初始化失败 (ret=%d, path=%s)\n",
                _model_id.c_str(), ret, _model_path.c_str());
        return false;
    }

    if (_app_ctx.io_num.n_output > 0 && _app_ctx.output_attrs) {
        _feature_dim = (int)_app_ctx.output_attrs[0].n_elems;
    }

    _ctx_mutex = std::make_shared<std::mutex>();

    if (!allocate_buffers()) {
        fprintf(stderr, "[%s] 模型加载失败: 缓冲区分配失败\n", _model_id.c_str());
        release();
        return false;
    }

    // 模板文件路径默认与 .rknn 同目录同名 .templates（不存在也不阻断模型加载）
    std::string tpl_path = label_path;
    if (tpl_path.empty() && !_model_path.empty()) {
        size_t dot_pos = _model_path.find_last_of('.');
        if (dot_pos != std::string::npos) {
            tpl_path = _model_path.substr(0, dot_pos) + ".templates";
        }
    }
    if (!tpl_path.empty()) {
        _template_path = tpl_path;
        if (access(tpl_path.c_str(), R_OK) == 0) {
            load_templates(tpl_path);
        }
    }

    _is_initialized = true;
    printf("[%s] DINOv2 特征模型加载成功: %s (in=%dx%dx%d, feat_dim=%d)\n",
           _model_id.c_str(), _model_path.c_str(),
           _app_ctx.model_width, _app_ctx.model_height, _app_ctx.model_channel,
           _feature_dim);
    fflush(stdout);
    return true;
}

std::shared_ptr<IModelInfer> DinoV2Infer::clone(uint32_t core_mask) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    if (!_is_initialized || _app_ctx.rknn_ctx == 0 ||
        !_app_ctx.input_attrs || !_app_ctx.output_attrs ||
        _app_ctx.io_num.n_input == 0 || _app_ctx.io_num.n_output == 0) {
        return nullptr;
    }

    auto cloned = std::make_shared<DinoV2Infer>(_model_id, _model_path, sim_threshold());
    cloned->_master_model = _master_model ? _master_model : shared_from_this();
    cloned->_config = _config;
    cloned->_config_mutex = _config_mutex;
    cloned->_labels = _labels;
    cloned->_templates = _templates;
    cloned->_templates_mutex = _templates_mutex;
    cloned->_model_path = _model_path;
    cloned->_template_path = _template_path;
    cloned->_feature_dim = _feature_dim;
    cloned->_core_mask = core_mask;

    rknn_context dup_ctx = 0;
    int dup_ret = rknn_dup_context(&_app_ctx.rknn_ctx, &dup_ctx);
    if (dup_ret != RKNN_SUCC) {
        return nullptr;
    }

    cloned->_app_ctx.rknn_ctx = dup_ctx;
    cloned->_app_ctx.is_quant = _app_ctx.is_quant;
    cloned->_app_ctx.io_num = _app_ctx.io_num;
    cloned->_app_ctx.model_channel = _app_ctx.model_channel;
    cloned->_app_ctx.model_width = _app_ctx.model_width;
    cloned->_app_ctx.model_height = _app_ctx.model_height;

    cloned->_app_ctx.input_attrs = (rknn_tensor_attr*)malloc(_app_ctx.io_num.n_input * sizeof(rknn_tensor_attr));
    cloned->_app_ctx.output_attrs = (rknn_tensor_attr*)malloc(_app_ctx.io_num.n_output * sizeof(rknn_tensor_attr));
    if (!cloned->_app_ctx.input_attrs || !cloned->_app_ctx.output_attrs) {
        if (cloned->_app_ctx.input_attrs) {
            free(cloned->_app_ctx.input_attrs);
            cloned->_app_ctx.input_attrs = nullptr;
        }
        if (cloned->_app_ctx.output_attrs) {
            free(cloned->_app_ctx.output_attrs);
            cloned->_app_ctx.output_attrs = nullptr;
        }
        rknn_destroy(dup_ctx);
        cloned->_app_ctx.rknn_ctx = 0;
        return nullptr;
    }
    memcpy(cloned->_app_ctx.input_attrs, _app_ctx.input_attrs, _app_ctx.io_num.n_input * sizeof(rknn_tensor_attr));
    memcpy(cloned->_app_ctx.output_attrs, _app_ctx.output_attrs, _app_ctx.io_num.n_output * sizeof(rknn_tensor_attr));
    cloned->_ctx_mutex = std::make_shared<std::mutex>();
    cloned->_is_shared_ctx = false;

    if (core_mask != RKNN_NPU_CORE_AUTO) {
        int ret_mask = rknn_set_core_mask(cloned->_app_ctx.rknn_ctx, (rknn_core_mask)core_mask);
        if (ret_mask != RKNN_SUCC) {
            cloned->_core_mask = RKNN_NPU_CORE_AUTO;
        }
    }

    if (!cloned->allocate_buffers()) {
        cloned->release();
        return nullptr;
    }

    cloned->_is_initialized = true;
    return cloned;
}

bool DinoV2Infer::run_embedding(std::vector<float>& out_embedding) {
    if (!_ctx_mutex || _app_ctx.rknn_ctx == 0 || !_input_buf) {
        return false;
    }

    std::lock_guard<std::mutex> npu_global_lock(get_global_npu_mutex());
    std::unique_lock<std::mutex> ctx_lock(*_ctx_mutex);
    std::unique_lock<std::mutex> core_lock;
    std::unique_lock<std::mutex> secondary_lock;
    std::unique_lock<std::mutex> tertiary_lock;
    if (_is_shared_ctx) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_shared_mutex, std::defer_lock);
        secondary_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[0], std::defer_lock);
        std::lock(core_lock, secondary_lock);
    } else if (_core_mask == RKNN_NPU_CORE_0) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[0]);
    } else if (_core_mask == RKNN_NPU_CORE_1) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[1]);
    } else if (_core_mask == RKNN_NPU_CORE_2) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[2]);
    } else if (_core_mask == RKNN_NPU_CORE_0_1) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[0], std::defer_lock);
        secondary_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[1], std::defer_lock);
        std::lock(core_lock, secondary_lock);
    } else if (_core_mask == RKNN_NPU_CORE_0_1_2) {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[0], std::defer_lock);
        secondary_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[1], std::defer_lock);
        tertiary_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[2], std::defer_lock);
        std::lock(core_lock, secondary_lock, tertiary_lock);
    } else {
        core_lock = std::unique_lock<std::mutex>(s_dinov2_core_mutexes[0]);
    }

    rknn_input inputs[1];
    memset(inputs, 0, sizeof(inputs));
    inputs[0].index = 0;
    inputs[0].type = RKNN_TENSOR_UINT8;
    inputs[0].fmt = RKNN_TENSOR_NHWC;
    inputs[0].size = (uint32_t)(_app_ctx.model_width * _app_ctx.model_height * _app_ctx.model_channel);
    inputs[0].buf = _input_buf;

    int ret = rknn_inputs_set(_app_ctx.rknn_ctx, 1, inputs);
    if (ret < 0) {
        return false;
    }

    ret = rknn_run(_app_ctx.rknn_ctx, nullptr);
    if (ret < 0) {
        return false;
    }

    rknn_output outputs[1];
    memset(outputs, 0, sizeof(outputs));
    outputs[0].index = 0;
    outputs[0].want_float = 1;

    ret = rknn_outputs_get(_app_ctx.rknn_ctx, 1, outputs, nullptr);
    if (ret < 0) {
        return false;
    }

    int dim = (int)(outputs[0].size / sizeof(float));
    if (_app_ctx.output_attrs && _app_ctx.output_attrs[0].n_elems > 0) {
        int max_elems = (int)_app_ctx.output_attrs[0].n_elems;
        if (dim > max_elems) {
            dim = max_elems;
        }
    }
    if (dim <= 0 || !outputs[0].buf) {
        rknn_outputs_release(_app_ctx.rknn_ctx, 1, outputs);
        return false;
    }

    const float* data = static_cast<const float*>(outputs[0].buf);
    out_embedding.assign(data, data + dim);
    _feature_dim = dim;

    rknn_outputs_release(_app_ctx.rknn_ctx, 1, outputs);

    l2_normalize(out_embedding);
    return true;
}

bool DinoV2Infer::match_embedding_box(const std::vector<float>& embedding,
                                      DetectResult& result,
                                      int left, int top, int right, int bottom,
                                      int orig_w, int orig_h) {
    if (orig_w > 0 && result.orig_width <= 0) result.orig_width = orig_w;
    if (orig_h > 0 && result.orig_height <= 0) result.orig_height = orig_h;

    const int rw = (orig_w > 0) ? orig_w : result.orig_width;
    const int rh = (orig_h > 0) ? orig_h : result.orig_height;
    const float global_thresh = sim_threshold();

    std::lock_guard<std::mutex> lock(*_templates_mutex);
    if (!_templates || _templates->empty()) {
        return true;
    }

    int best_idx = -1;
    float best_score = -1.0f;

    for (size_t i = 0; i < _templates->size(); ++i) {
        const auto& tpl = (*_templates)[i];
        float score = cosine_dot(embedding, tpl.embedding);
        if (score > best_score) {
            best_score = score;
            best_idx = (int)i;
        }
    }

    if (best_idx >= 0) {
        const auto& best = (*_templates)[best_idx];
        float thresh = best.threshold > 0.0f ? best.threshold : global_thresh;
        if (best_score >= thresh) {
            YoloDetectObject obj;
            obj.model_id = _model_id;
            obj.class_id = best.class_id;
            obj.label = best.label;
            obj.score = best_score;

            obj.box[0] = std::max(0, std::min(left, rw));
            obj.box[1] = std::max(0, std::min(top, rh));
            obj.box[2] = std::max(0, std::min(right, rw));
            obj.box[3] = std::max(0, std::min(bottom, rh));

            obj.rel_box[0] = (rw > 0) ? ((float)obj.box[0] / (float)rw) : 0.0f;
            obj.rel_box[1] = (rh > 0) ? ((float)obj.box[1] / (float)rh) : 0.0f;
            obj.rel_box[2] = (rw > 0) ? ((float)obj.box[2] / (float)rw) : 0.0f;
            obj.rel_box[3] = (rh > 0) ? ((float)obj.box[3] / (float)rh) : 0.0f;
            result.objects.push_back(obj);
        }
    }

    return true;
}

bool DinoV2Infer::extract_feature(image_buffer_t& img, std::vector<float>& out_embedding) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    if (!_is_initialized || !img.virt_addr || !_input_buf || _app_ctx.rknn_ctx == 0) {
        return false;
    }

    if (img.virt_addr != _input_buf || img.width != _app_ctx.model_width || img.height != _app_ctx.model_height) {
        image_buffer_t dst_img;
        memset(&dst_img, 0, sizeof(image_buffer_t));
        dst_img.width = _app_ctx.model_width;
        dst_img.height = _app_ctx.model_height;
        dst_img.width_stride = _app_ctx.model_width;
        dst_img.height_stride = _app_ctx.model_height;
        dst_img.format = IMAGE_FORMAT_RGB888;
        dst_img.virt_addr = (unsigned char*)_input_buf;
        dst_img.size = (int)(_app_ctx.model_width * _app_ctx.model_height * _app_ctx.model_channel);
        dst_img.fd = -1;

        letterbox_t letter_box;
        memset(&letter_box, 0, sizeof(letterbox_t));
        if (convert_image_with_letterbox(&img, &dst_img, &letter_box, 114) < 0) {
            return false;
        }
    }

    return run_embedding(out_embedding);
}

bool DinoV2Infer::extract_feature_roi(const image_buffer_t& src_rgb,
                                      int left, int top, int right, int bottom,
                                      std::vector<float>& out_embedding,
                                      bool deskew) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    if (!_is_initialized || !src_rgb.virt_addr || !_input_buf || _app_ctx.rknn_ctx == 0) {
        return false;
    }

    if (right <= left || bottom <= top) {
        image_buffer_t mutable_copy = src_rgb;
        return extract_feature(mutable_copy, out_embedding);
    }

    ExtractedRoi roi;
    roi.left = std::max(0, std::min(left, src_rgb.width - 1));
    roi.top = std::max(0, std::min(top, src_rgb.height - 1));
    roi.right = std::max(roi.left + 1, std::min(right, src_rgb.width));
    roi.bottom = std::max(roi.top + 1, std::min(bottom, src_rgb.height));
    roi.cx = 0.5f * (float)(roi.left + roi.right);
    roi.cy = 0.5f * (float)(roi.top + roi.bottom);
    roi.major_len = (float)(roi.right - roi.left);
    roi.minor_len = (float)(roi.bottom - roi.top);

    const DinoV2Config cfg = get_config();
    if (!RoiExtractor::crop_and_deskew_rgb(
            src_rgb, roi,
            _app_ctx.model_width, _app_ctx.model_height,
            static_cast<uint8_t*>(_input_buf),
            cfg.roi_cfg.crop_padding,
            deskew)) {
        return false;
    }

    return run_embedding(out_embedding);
}

bool DinoV2Infer::infer_frame(const std::shared_ptr<VpuDecoder::FrameBuffer>& frame, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    if (!_is_initialized || !frame || (frame->dma_fd < 0 && frame->data.empty()) || !_input_buf || _app_ctx.rknn_ctx == 0) {
        return false;
    }

    const DinoV2Config cfg = get_config();
    if (!cfg.roi_extract_enabled) {
        // 整图模式
        image_buffer_t dst_img;
        memset(&dst_img, 0, sizeof(image_buffer_t));
        dst_img.width = _app_ctx.model_width;
        dst_img.height = _app_ctx.model_height;
        dst_img.width_stride = _app_ctx.model_width;
        dst_img.height_stride = _app_ctx.model_height;
        dst_img.format = IMAGE_FORMAT_RGB888;
        dst_img.virt_addr = (unsigned char*)_input_buf;
        dst_img.size = (int)(_app_ctx.model_width * _app_ctx.model_height * _app_ctx.model_channel);
        dst_img.fd = -1;

        letterbox_t letter_box;
        memset(&letter_box, 0, sizeof(letterbox_t));
        int orig_w = 0, orig_h = 0;

        if (!VpuDecoder::letterbox_frame(frame, &dst_img, &letter_box, &orig_w, &orig_h)) {
            return false;
        }

        std::vector<float> embedding;
        if (!run_embedding(embedding)) {
            return false;
        }
        return match_embedding_box(embedding, result, 0, 0, orig_w, orig_h, orig_w, orig_h);
    }

    // ROI 自动抠图转正模式：先用 RGA 将帧缩放到 640x640 RGB888 工作缓冲，再走 RoiExtractor + DINOv2
    const int work_w = 640;
    const int work_h = 640;
    const size_t work_size = (size_t)work_w * (size_t)work_h * 3;
    if (_work_rgb_buf.size() < work_size) {
        _work_rgb_buf.resize(work_size);
    }

    image_buffer_t work_img;
    memset(&work_img, 0, sizeof(image_buffer_t));
    work_img.width = work_w;
    work_img.height = work_h;
    work_img.width_stride = work_w;
    work_img.height_stride = work_h;
    work_img.format = IMAGE_FORMAT_RGB888;
    work_img.virt_addr = _work_rgb_buf.data();
    work_img.size = (int)work_size;
    work_img.fd = -1;

    letterbox_t letter_box;
    memset(&letter_box, 0, sizeof(letterbox_t));
    int orig_w = 0, orig_h = 0;

    if (!VpuDecoder::letterbox_frame(frame, &work_img, &letter_box, &orig_w, &orig_h)) {
        return false;
    }

    if (orig_w > 0 && result.orig_width <= 0) result.orig_width = orig_w;
    if (orig_h > 0 && result.orig_height <= 0) result.orig_height = orig_h;

    std::vector<ExtractedRoi> rois;
    if (!RoiExtractor::detect_foreground_rois(work_img, rois, cfg.roi_cfg)) {
        return true;
    }

    const float inv_scale = (letter_box.scale > 1e-6f) ? (1.0f / letter_box.scale) : 1.0f;

    for (const auto& roi : rois) {
        if (!RoiExtractor::crop_and_deskew_rgb(
                work_img, roi,
                _app_ctx.model_width, _app_ctx.model_height,
                static_cast<uint8_t*>(_input_buf),
                cfg.roi_cfg.crop_padding,
                cfg.roi_cfg.auto_deskew)) {
            continue;
        }

        std::vector<float> embedding;
        if (!run_embedding(embedding)) {
            continue;
        }

        int orig_l = (int)(((float)roi.left - (float)letter_box.x_pad) * inv_scale);
        int orig_t = (int)(((float)roi.top - (float)letter_box.y_pad) * inv_scale);
        int orig_r = (int)(((float)roi.right - (float)letter_box.x_pad) * inv_scale);
        int orig_b = (int)(((float)roi.bottom - (float)letter_box.y_pad) * inv_scale);
        if (orig_r <= orig_l || orig_b <= orig_t) {
            continue;
        }

        match_embedding_box(embedding, result, orig_l, orig_t, orig_r, orig_b, orig_w, orig_h);
    }

    return true;
}

bool DinoV2Infer::infer(image_buffer_t& img, DetectResult& result) {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    int orig_w = result.orig_width > 0 ? result.orig_width : img.width;
    int orig_h = result.orig_height > 0 ? result.orig_height : img.height;
    if (orig_w <= 0 || orig_h <= 0) {
        return false;
    }

    const DinoV2Config cfg = get_config();
    if (cfg.roi_extract_enabled && img.format == IMAGE_FORMAT_RGB888 && img.virt_addr != _input_buf) {
        std::vector<ExtractedRoi> rois;
        if (RoiExtractor::detect_foreground_rois(img, rois, cfg.roi_cfg) && !rois.empty()) {
            for (const auto& roi : rois) {
                if (!RoiExtractor::crop_and_deskew_rgb(
                        img, roi,
                        _app_ctx.model_width, _app_ctx.model_height,
                        static_cast<uint8_t*>(_input_buf),
                        cfg.roi_cfg.crop_padding,
                        cfg.roi_cfg.auto_deskew)) {
                    continue;
                }
                std::vector<float> embedding;
                if (!run_embedding(embedding)) {
                    continue;
                }
                match_embedding_box(embedding, result, roi.left, roi.top, roi.right, roi.bottom, orig_w, orig_h);
            }
            return true;
        }
    }

    std::vector<float> embedding;
    if (!extract_feature(img, embedding)) {
        return false;
    }
    return match_embedding_box(embedding, result, 0, 0, orig_w, orig_h, orig_w, orig_h);
}

int DinoV2Infer::add_template(const std::string& label, const std::vector<float>& embedding, float threshold) {
    if (label.empty() || embedding.empty()) {
        return -1;
    }

    std::vector<float> norm_vec = embedding;
    l2_normalize(norm_vec);

    std::lock_guard<std::mutex> lock(*_templates_mutex);
    int cls_id = -1;
    for (size_t i = 0; i < _labels->size(); ++i) {
        if ((*_labels)[i] == label) {
            cls_id = (int)i;
            break;
        }
    }
    if (cls_id < 0) {
        cls_id = (int)_labels->size();
        _labels->push_back(label);
    }

    DinoV2Template tpl;
    tpl.class_id = cls_id;
    tpl.label = label;
    tpl.threshold = threshold > 0.0f ? threshold : sim_threshold();
    tpl.embedding = std::move(norm_vec);
    _templates->push_back(std::move(tpl));
    return cls_id;
}

bool DinoV2Infer::remove_template(size_t index) {
    std::lock_guard<std::mutex> lock(*_templates_mutex);
    if (!_templates || index >= _templates->size()) {
        return false;
    }
    _templates->erase(_templates->begin() + (ptrdiff_t)index);
    rebuild_labels_locked();
    return true;
}

void DinoV2Infer::clear_templates() {
    std::lock_guard<std::mutex> lock(*_templates_mutex);
    _templates->clear();
    _labels->clear();
}

std::vector<DinoV2Template> DinoV2Infer::list_templates() const {
    if (!_templates_mutex || !_templates) {
        return {};
    }
    std::lock_guard<std::mutex> lock(*_templates_mutex);
    return *_templates;
}

void DinoV2Infer::set_config(const DinoV2Config& cfg) {
    if (!_config_mutex || !_config) {
        return;
    }
    std::lock_guard<std::mutex> lock(*_config_mutex);
    *_config = cfg;
    if (_config->sim_threshold <= 0.0f || _config->sim_threshold > 1.0f) {
        _config->sim_threshold = 0.70f;
    }
}

DinoV2Config DinoV2Infer::get_config() const {
    if (!_config_mutex || !_config) {
        return DinoV2Config();
    }
    std::lock_guard<std::mutex> lock(*_config_mutex);
    return *_config;
}

void DinoV2Infer::set_sim_threshold(float threshold) {
    if (threshold <= 0.0f || threshold > 1.0f || !_config_mutex || !_config) {
        return;
    }
    std::lock_guard<std::mutex> lock(*_config_mutex);
    _config->sim_threshold = threshold;
}

float DinoV2Infer::sim_threshold() const {
    if (!_config_mutex || !_config) {
        return 0.70f;
    }
    std::lock_guard<std::mutex> lock(*_config_mutex);
    return _config->sim_threshold;
}

bool DinoV2Infer::load_templates(const std::string& template_path) {
    std::string path = template_path.empty() ? _template_path : template_path;
    if (path.empty()) {
        return false;
    }
    std::ifstream ifs(path);
    if (!ifs.is_open()) {
        return false;
    }

    const float default_thresh = sim_threshold();
    std::vector<DinoV2Template> loaded;
    std::vector<std::string> label_list;
    std::string line;
    while (std::getline(ifs, line)) {
        if (line.empty() || line[0] == '#') {
            continue;
        }
        std::istringstream iss(line);
        std::string label;
        float thresh = default_thresh;
        if (!(iss >> label >> thresh)) {
            continue;
        }
        std::vector<float> vec;
        float v = 0.0f;
        while (iss >> v) {
            vec.push_back(v);
        }
        if (vec.empty()) {
            continue;
        }
        l2_normalize(vec);

        int cls_id = -1;
        for (size_t i = 0; i < label_list.size(); ++i) {
            if (label_list[i] == label) {
                cls_id = (int)i;
                break;
            }
        }
        if (cls_id < 0) {
            cls_id = (int)label_list.size();
            label_list.push_back(label);
        }

        DinoV2Template tpl;
        tpl.class_id = cls_id;
        tpl.label = label;
        tpl.threshold = thresh > 0.0f ? thresh : default_thresh;
        tpl.embedding = std::move(vec);
        loaded.push_back(std::move(tpl));
    }

    std::lock_guard<std::mutex> lock(*_templates_mutex);
    *_templates = std::move(loaded);
    *_labels = std::move(label_list);
    _template_path = path;
    printf("[%s] 已加载 %zu 条示教模板 (%zu 个类别): %s\n",
           _model_id.c_str(), _templates->size(), _labels->size(), path.c_str());
    return true;
}

bool DinoV2Infer::save_templates(const std::string& template_path) const {
    std::string path = template_path.empty() ? _template_path : template_path;
    if (path.empty()) {
        return false;
    }
    std::ofstream ofs(path);
    if (!ofs.is_open()) {
        return false;
    }

    std::lock_guard<std::mutex> lock(*_templates_mutex);
    for (const auto& tpl : *_templates) {
        ofs << tpl.label << ' ' << tpl.threshold;
        for (float v : tpl.embedding) {
            ofs << ' ' << v;
        }
        ofs << '\n';
    }
    return ofs.good();
}

void DinoV2Infer::release() {
    std::lock_guard<std::recursive_mutex> lock(_mutex);
    free_buffers();

    if (_app_ctx.input_attrs) {
        free(_app_ctx.input_attrs);
        _app_ctx.input_attrs = nullptr;
    }
    if (_app_ctx.output_attrs) {
        free(_app_ctx.output_attrs);
        _app_ctx.output_attrs = nullptr;
    }
    if (!_is_shared_ctx && _app_ctx.rknn_ctx != 0) {
        rknn_destroy(_app_ctx.rknn_ctx);
    }
    _ctx_mutex.reset();
    memset(&_app_ctx, 0, sizeof(rknn_app_context_t));
    _is_shared_ctx = false;

    if (_master_model) {
        _master_model.reset();
    }
    _is_initialized = false;
}

const std::vector<std::string>& DinoV2Infer::get_labels() const {
    if (!_templates_mutex) {
        return s_empty_dinov2_labels;
    }
    std::lock_guard<std::mutex> lock(*_templates_mutex);
    if (_labels) {
        return *_labels;
    }
    return s_empty_dinov2_labels;
}

const char* DinoV2Infer::get_label_name(int cls_id) {
    if (!_templates_mutex) {
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(*_templates_mutex);
    if (_labels && cls_id >= 0 && cls_id < (int)_labels->size()) {
        return (*_labels)[cls_id].c_str();
    }
    return nullptr;
}
