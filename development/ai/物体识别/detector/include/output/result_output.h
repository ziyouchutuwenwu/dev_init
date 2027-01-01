#ifndef OUTPUT_RESULT_OUTPUT_H
#define OUTPUT_RESULT_OUTPUT_H

#include <cstdint>
#include <string>
#include <vector>

struct DetectResult;
struct FrameBuffer;

namespace output {

enum class OutputMode {
    Json,
    BurnIn,
};

struct OutputFrameContext {
    std::string active_model;
    uint64_t frame_idx = 0;
    int64_t pts_ms = 0;
    int width = 0;
    int height = 0;
    const FrameBuffer* frame = nullptr;
};

struct OutputPacket {
    OutputMode mode = OutputMode::Json;
    uint64_t frame_idx = 0;
    int64_t pts_ms = 0;
    std::string json;
    std::vector<uint8_t> encoded_h264;
    bool is_keyframe = false;
};

class IResultOutput {
public:
    virtual ~IResultOutput() = default;
    virtual OutputMode mode() const = 0;
    virtual bool emit(const OutputFrameContext& ctx, const DetectResult& result, OutputPacket& out) = 0;
    virtual void reset() {}
};

}

#endif
