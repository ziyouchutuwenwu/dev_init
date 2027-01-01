#ifndef PPOCR_INFER_H
#define PPOCR_INFER_H

#include "ai/infer_manager/model_infer.h"
#include "ai/infer_manager/detect_result.h"
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// 第一阶段：PPOCR DBNet 文字区域检测
class PpocrDetInfer : public IModelInfer, public std::enable_shared_from_this<PpocrDetInfer> {
public:
    explicit PpocrDetInfer(const std::string& model_id = "ppocr_det",
                           const std::string& model_path = "",
                           float thresh = 0.30f);
    virtual ~PpocrDetInfer();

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

protected:
    bool run_and_decode(const letterbox_t& lb, int orig_w, int orig_h, DetectResult& result);
    bool allocate_buffers();
    void free_buffers();

    std::recursive_mutex _mutex;
    std::string _model_id;
    std::string _model_path;
    float _thresh;
    std::vector<std::string> _labels;

    rknn_app_context_t _app_ctx;
    bool _is_initialized = false;
    bool _is_shared_ctx = false;
    uint32_t _core_mask = 0;

    void* _input_buf = nullptr;
    size_t _input_buf_size = 0;

    std::shared_ptr<PpocrDetInfer> _master_model;
    std::shared_ptr<std::mutex> _ctx_mutex;
};

// 第二阶段：PPOCR CRNN 文字识别（CTC 解码），对前序 DetectResult 中的框逐个识别写入 obj.text / obj.label
class PpocrRecInfer : public IModelInfer, public std::enable_shared_from_this<PpocrRecInfer> {
public:
    explicit PpocrRecInfer(const std::string& model_id = "ppocr_rec",
                           const std::string& model_path = "",
                           const std::string& dict_path = "");
    virtual ~PpocrRecInfer();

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

protected:
    bool load_dict(const std::string& path);
    bool recognize_crop(const uint8_t* rgb, int w, int h, int stride_w, std::string& out_text, float& out_score);
    bool allocate_buffers();
    void free_buffers();

    std::recursive_mutex _mutex;
    std::string _model_id;
    std::string _model_path;
    std::string _dict_path;
    std::vector<std::string> _labels;
    std::shared_ptr<std::vector<std::string>> _dict;

    rknn_app_context_t _app_ctx;
    bool _is_initialized = false;
    bool _is_shared_ctx = false;
    uint32_t _core_mask = 0;

    void* _input_buf = nullptr;
    size_t _input_buf_size = 0;

    std::shared_ptr<PpocrRecInfer> _master_model;
    std::shared_ptr<std::mutex> _ctx_mutex;
};

#endif
