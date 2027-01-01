#ifndef FASTSAM_INFER_H
#define FASTSAM_INFER_H

#include "image_utils.h"
#include "rknn_api.h"
#include <atomic>
#include <chrono>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

struct FastSamObject {
    int left = 0;
    int top = 0;
    int right = 0;
    int bottom = 0;
    float score = 0.0f;
    int area = 0;
    // 归一化或 640x640 像素坐标的外轮廓点（本接口输出 640x640 坐标）
    std::vector<std::pair<float, float>> polygon;
};

class FastSamInfer {
public:
    static FastSamInfer& instance();

    // 默认空闲 5 分钟 (300 秒) 自动卸载；设为 0 或负数表示常驻不卸载
    void set_idle_timeout_sec(int sec) { _idle_timeout_sec = sec; }
    void set_model_path(const std::string& path);

    bool is_loaded() const { return _is_loaded.load(); }
    bool load(const std::string& user_path = "");
    void unload();

    // 输入必须为 640x640 RGB888；内部按需加载并刷新 5 分钟保活计时器
    bool segment(const image_buffer_t& rgb_640,
                 std::vector<FastSamObject>& out_objects,
                 float conf_thresh = 0.35f,
                 float nms_thresh = 0.50f,
                 int max_objects = 15);

    ~FastSamInfer();

private:
    FastSamInfer();
    FastSamInfer(const FastSamInfer&) = delete;
    FastSamInfer& operator=(const FastSamInfer&) = delete;

    std::string find_model_path(const std::string& user_path) const;
    bool load_locked(const std::string& user_path);
    void unload_locked();
    void start_idle_watcher_locked();
    void touch_locked();

    mutable std::mutex _mutex;
    rknn_context _ctx = 0;
    std::atomic<bool> _is_loaded{false};
    std::atomic<bool> _stop_watcher{false};
    std::thread _watcher_thread;
    std::chrono::steady_clock::time_point _last_used;
    int _idle_timeout_sec = 300; // 5 分钟

    std::string _model_path;
    int _model_w = 640;
    int _model_h = 640;
    int _model_c = 3;
    std::vector<rknn_tensor_attr> _input_attrs;
    std::vector<rknn_tensor_attr> _output_attrs;
};

#endif
