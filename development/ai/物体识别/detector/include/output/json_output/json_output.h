#ifndef OUTPUT_JSON_OUTPUT_H
#define OUTPUT_JSON_OUTPUT_H

#include "output/result_output.h"
#include <string>

namespace output {

class JsonOutput : public IResultOutput {
public:
    OutputMode mode() const override { return OutputMode::Json; }

    bool emit(const OutputFrameContext& ctx, const DetectResult& result, OutputPacket& out) override;

    static std::string format(
        const std::string& active_model,
        int orig_w,
        int orig_h,
        uint64_t frame_idx,
        int64_t pts_ms,
        const DetectResult& result);

    static std::string escape_json_string(const std::string& input);
};

}

#endif
