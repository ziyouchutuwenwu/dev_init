#ifndef YOLOV8_POSE_INFER_H
#define YOLOV8_POSE_INFER_H

#include "ai/infer_manager/model_infer.h"
#include "ai/infer_manager/detect_result.h"
#include <memory>
#include <mutex>
#include <string>
#include <vector>

class Yolov8PoseInfer : public IModelInfer, public std::enable_shared_from_this<Yolov8PoseInfer> {
public:
    explicit Yolov8PoseInfer(const std::string& model_id = "pose",
                             const std::string& model_path = "",
                             float conf_thresh = 0.45f,
                             float nms_thresh = 0.45f);
    virtual ~Yolov8PoseInfer();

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
    float _conf_thresh;
    float _nms_thresh;
    std::vector<std::string> _labels;

    rknn_app_context_t _app_ctx;
    bool _is_initialized = false;
    bool _is_shared_ctx = false;
    uint32_t _core_mask = 0;

    void* _input_buf = nullptr;
    size_t _input_buf_size = 0;
    std::vector<uint8_t> _work_rgb_buf;

    std::shared_ptr<Yolov8PoseInfer> _master_model;
    std::shared_ptr<std::mutex> _ctx_mutex;
};

#endif
