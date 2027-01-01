#ifndef DINOV2_INFER_H
#define DINOV2_INFER_H

#include "ai/infer_manager/model_infer.h"
#include "ai/infer_manager/detect_result.h"
#include "vision/roi_extractor.h"
#include <string>
#include <vector>
#include <memory>
#include <mutex>

struct DinoV2Template {
    int class_id = 0;
    std::string label;
    float threshold = 0.70f;
    std::vector<float> embedding;
};

struct DinoV2Config {
    bool roi_extract_enabled = true;
    float sim_threshold = 0.70f;
    RoiExtractConfig roi_cfg;
};

class DinoV2Infer : public IModelInfer, public std::enable_shared_from_this<DinoV2Infer> {
public:
    explicit DinoV2Infer(const std::string& model_id = "dinov2",
                         const std::string& model_path = "",
                         float sim_thresh = 0.70f);
    virtual ~DinoV2Infer();

    const std::string& model_id() const override { return _model_id; }

    bool init(const std::string& model_path = "", const std::string& label_path = "") override;
    void release() override;
    bool is_initialized() const override { return _is_initialized; }

    int model_width() const override { return _app_ctx.model_width; }
    int model_height() const override { return _app_ctx.model_height; }
    int model_channel() const override { return _app_ctx.model_channel; }
    const char* get_label_name(int cls_id) override;
    const std::vector<std::string>& get_labels() const override;

    void* input_buf() override { return _input_buf; }
    bool infer(image_buffer_t& img, DetectResult& result) override;
    bool infer_frame(const std::shared_ptr<VpuDecoder::FrameBuffer>& frame, DetectResult& result) override;

    std::shared_ptr<IModelInfer> clone(uint32_t core_mask = 0) override;

    // 供示教建库使用：提取单张图像（或 ROI 裁剪图）的 L2 归一化特征向量
    bool extract_feature(image_buffer_t& img, std::vector<float>& out_embedding);
    // 从原图指定 ROI 框（像素坐标）提取特征；如果 box 无效则自动走整图
    bool extract_feature_roi(const image_buffer_t& src_rgb, int left, int top, int right, int bottom,
                             std::vector<float>& out_embedding, bool deskew = false);

    // 模板管理（无训练示教：增删改查/保存/加载向量模板，多通道共享）
    bool load_templates(const std::string& template_path = "");
    bool save_templates(const std::string& template_path = "") const;
    int add_template(const std::string& label, const std::vector<float>& embedding, float threshold = -1.0f);
    bool remove_template(size_t index);
    void clear_templates();
    std::vector<DinoV2Template> list_templates() const;
    const std::string& template_path() const { return _template_path; }

    // 运行期配置（阈值 & 前景抠图参数，多通道共享）
    void set_config(const DinoV2Config& cfg);
    DinoV2Config get_config() const;
    void set_sim_threshold(float threshold);
    float sim_threshold() const;
    int feature_dim() const { return _feature_dim; }

protected:
    bool run_embedding(std::vector<float>& out_embedding);
    bool match_embedding_box(const std::vector<float>& embedding,
                             DetectResult& result,
                             int left, int top, int right, int bottom,
                             int orig_w, int orig_h);
    std::string find_model_path(const std::string& user_path);
    bool allocate_buffers();
    void free_buffers();
    void rebuild_labels_locked();

    static void l2_normalize(std::vector<float>& vec);
    static float cosine_dot(const std::vector<float>& a, const std::vector<float>& b);

    std::recursive_mutex _mutex;
    std::string _model_id;
    std::string _model_path;
    std::string _template_path;
    int _feature_dim;

    std::shared_ptr<DinoV2Config> _config;
    std::shared_ptr<std::mutex> _config_mutex;
    std::shared_ptr<std::vector<std::string>> _labels;
    std::shared_ptr<std::vector<DinoV2Template>> _templates;
    std::shared_ptr<std::mutex> _templates_mutex;

    rknn_app_context_t _app_ctx;
    bool _is_initialized;
    bool _is_shared_ctx;
    uint32_t _core_mask;

    void* _input_buf;
    size_t _input_buf_size;
    std::vector<uint8_t> _work_rgb_buf;

    std::shared_ptr<DinoV2Infer> _master_model;
    std::shared_ptr<std::mutex> _ctx_mutex;
};

#endif
