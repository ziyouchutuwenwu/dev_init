#include "output/json_output/json_output.h"
#include "ai/infer_manager/detect_result.h"
#include <cstdio>

namespace output {

std::string JsonOutput::escape_json_string(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (char c : input) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned char>(c));
                    out += buf;
                } else {
                    out += c;
                }
                break;
        }
    }
    return out;
}

std::string JsonOutput::format(
    const std::string& active_model,
    int orig_w,
    int orig_h,
    uint64_t frame_idx,
    int64_t pts_ms,
    const DetectResult& result) {
    std::string json;
    json.reserve(4096);

    std::string safe_active_model = escape_json_string(active_model);
    char head_buf[256];
    if (!safe_active_model.empty()) {
        snprintf(head_buf, sizeof(head_buf),
                 "{\"model_id\": \"%s\", \"frame_width\": %d, \"frame_height\": %d, \"frame_idx\": %llu, \"pts_ms\": %lld, \"detections\": [",
                 safe_active_model.c_str(), orig_w, orig_h,
                 static_cast<unsigned long long>(frame_idx),
                 static_cast<long long>(pts_ms));
    } else {
        snprintf(head_buf, sizeof(head_buf),
                 "{\"frame_width\": %d, \"frame_height\": %d, \"frame_idx\": %llu, \"pts_ms\": %lld, \"detections\": [",
                 orig_w, orig_h,
                 static_cast<unsigned long long>(frame_idx),
                 static_cast<long long>(pts_ms));
    }
    json.append(head_buf);

    for (size_t i = 0; i < result.objects.size(); i++) {
        const auto& obj = result.objects[i];
        if (i > 0) {
            json.append(", ");
        }
        json.append("{");
        if (!obj.model_id.empty()) {
            std::string safe_model_id = escape_json_string(obj.model_id);
            json.append("\"model_id\": \"");
            json.append(safe_model_id);
            json.append("\", ");
        }

        std::string safe_label = escape_json_string(obj.label);
        json.append("\"class_id\": ");
        json.append(std::to_string(obj.class_id));
        json.append(", \"label\": \"");
        json.append(safe_label);
        json.append("\"");

        if (!obj.text.empty()) {
            std::string safe_text = escape_json_string(obj.text);
            json.append(", \"text\": \"");
            json.append(safe_text);
            json.append("\"");
        }

        char num_buf[256];
        snprintf(num_buf, sizeof(num_buf),
                 ", \"confidence\": %.2f, \"rel_box\": [%.4f, %.4f, %.4f, %.4f], \"box\": [%d, %d, %d, %d]",
                 obj.score,
                 obj.rel_box[0], obj.rel_box[1], obj.rel_box[2], obj.rel_box[3],
                 obj.box[0], obj.box[1], obj.box[2], obj.box[3]);
        json.append(num_buf);

        if (!obj.keypoints.empty()) {
            json.append(", \"keypoints\": [");
            for (size_t k = 0; k < obj.keypoints.size(); ++k) {
                if (k > 0) json.append(", ");
                char kp_buf[32];
                snprintf(kp_buf, sizeof(kp_buf), "%.2f", obj.keypoints[k]);
                json.append(kp_buf);
            }
            json.append("]");
        }
        json.append("}");
    }
    json.append("]}");
    return json;
}

bool JsonOutput::emit(const OutputFrameContext& ctx, const DetectResult& result, OutputPacket& out) {
    if (ctx.width <= 0 || ctx.height <= 0) {
        return false;
    }
    out.mode = OutputMode::Json;
    out.frame_idx = ctx.frame_idx;
    out.pts_ms = ctx.pts_ms;
    out.encoded_h264.clear();
    out.is_keyframe = false;
    out.json = format(ctx.active_model, ctx.width, ctx.height, ctx.frame_idx, ctx.pts_ms, result);
    return true;
}

}
