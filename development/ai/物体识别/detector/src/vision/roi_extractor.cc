#include "vision/roi_extractor.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <queue>
#include <vector>

namespace {

inline int clamp_int(int v, int lo, int hi) {
    return (v < lo) ? lo : (v > hi ? hi : v);
}

inline void estimate_border_bg_color(const uint8_t* rgb, int w, int h, int stride_bytes,
                                     float& bg_r, float& bg_g, float& bg_b) {
    double sum_r = 0.0, sum_g = 0.0, sum_b = 0.0;
    int count = 0;

    int step_x = std::max(1, w / 32);
    int step_y = std::max(1, h / 32);

    // 上下边缘
    for (int x = 0; x < w; x += step_x) {
        const uint8_t* top_px = rgb + x * 3;
        sum_r += top_px[0];
        sum_g += top_px[1];
        sum_b += top_px[2];
        ++count;

        const uint8_t* bot_px = rgb + (h - 1) * stride_bytes + x * 3;
        sum_r += bot_px[0];
        sum_g += bot_px[1];
        sum_b += bot_px[2];
        ++count;
    }

    // 左右边缘
    for (int y = 0; y < h; y += step_y) {
        const uint8_t* l_px = rgb + y * stride_bytes;
        sum_r += l_px[0];
        sum_g += l_px[1];
        sum_b += l_px[2];
        ++count;

        const uint8_t* r_px = rgb + y * stride_bytes + (w - 1) * 3;
        sum_r += r_px[0];
        sum_g += r_px[1];
        sum_b += r_px[2];
        ++count;
    }

    if (count > 0) {
        bg_r = (float)(sum_r / count);
        bg_g = (float)(sum_g / count);
        bg_b = (float)(sum_b / count);
    } else {
        bg_r = bg_g = bg_b = 0.0f;
    }
}

} // namespace

bool RoiExtractor::detect_foreground_rois(const image_buffer_t& src_rgb,
                                          std::vector<ExtractedRoi>& out_rois,
                                          const RoiExtractConfig& cfg) {
    out_rois.clear();
    if (!src_rgb.virt_addr || src_rgb.width <= 0 || src_rgb.height <= 0) {
        return false;
    }
    if (src_rgb.format != IMAGE_FORMAT_RGB888) {
        return false;
    }

    const int w = src_rgb.width;
    const int h = src_rgb.height;
    const int stride_w = src_rgb.width_stride > 0 ? src_rgb.width_stride : w;
    const int stride_bytes = stride_w * 3;
    const uint8_t* src = src_rgb.virt_addr;

    float bg_r = 0.0f, bg_g = 0.0f, bg_b = 0.0f;
    estimate_border_bg_color(src, w, h, stride_bytes, bg_r, bg_g, bg_b);

    const int step = cfg.sample_step_2 ? 2 : 1;
    const int sw = (w + step - 1) / step;
    const int sh = (h + step - 1) / step;
    const int area_scale = step * step;
    const int min_sub_area = std::max(4, cfg.min_area / area_scale);

    // 生成前景二值图
    std::vector<uint8_t> mask((size_t)sw * (size_t)sh, 0);
    const int diff_sq_thresh = cfg.bg_diff_thresh * cfg.bg_diff_thresh * 3;

    for (int sy = 0; sy < sh; ++sy) {
        const int y = std::min(h - 1, sy * step);
        const uint8_t* row = src + y * stride_bytes;
        uint8_t* mrow = mask.data() + (size_t)sy * (size_t)sw;
        for (int sx = 0; sx < sw; ++sx) {
            const int x = std::min(w - 1, sx * step);
            const uint8_t* px = row + x * 3;
            int dr = (int)px[0] - (int)bg_r;
            int dg = (int)px[1] - (int)bg_g;
            int db = (int)px[2] - (int)bg_b;
            if (dr * dr + dg * dg + db * db >= diff_sq_thresh) {
                mrow[sx] = 1;
            }
        }
    }

    // BFS 连通域分析 + 中心矩计算主轴方向
    std::vector<uint8_t> visited((size_t)sw * (size_t)sh, 0);
    std::queue<int> q;

    const int dx[4] = {1, -1, 0, 0};
    const int dy[4] = {0, 0, 1, -1};

    for (int sy = 0; sy < sh; ++sy) {
        for (int sx = 0; sx < sw; ++sx) {
            const int idx0 = sy * sw + sx;
            if (!mask[idx0] || visited[idx0]) {
                continue;
            }

            visited[idx0] = 1;
            q.push(idx0);

            int cnt = 0;
            int min_sx = sx, max_sx = sx;
            int min_sy = sy, max_sy = sy;
            double sum_x = 0.0, sum_y = 0.0;
            double sum_xx = 0.0, sum_yy = 0.0, sum_xy = 0.0;
            double sum_r = 0.0, sum_g = 0.0, sum_b = 0.0;

            while (!q.empty()) {
                int cur = q.front();
                q.pop();
                int cy = cur / sw;
                int cx = cur % sw;

                ++cnt;
                if (cx < min_sx) min_sx = cx;
                if (cx > max_sx) max_sx = cx;
                if (cy < min_sy) min_sy = cy;
                if (cy > max_sy) max_sy = cy;

                double fx = (double)(cx * step);
                double fy = (double)(cy * step);
                sum_x += fx;
                sum_y += fy;
                sum_xx += fx * fx;
                sum_yy += fy * fy;
                sum_xy += fx * fy;

                const uint8_t* px = src + std::min(h - 1, cy * step) * stride_bytes + std::min(w - 1, cx * step) * 3;
                sum_r += px[0];
                sum_g += px[1];
                sum_b += px[2];

                for (int d = 0; d < 4; ++d) {
                    int nx = cx + dx[d];
                    int ny = cy + dy[d];
                    if (nx >= 0 && nx < sw && ny >= 0 && ny < sh) {
                        int nidx = ny * sw + nx;
                        if (mask[nidx] && !visited[nidx]) {
                            visited[nidx] = 1;
                            q.push(nidx);
                        }
                    }
                }
            }

            if (cnt < min_sub_area) {
                continue;
            }

            // 忽略几乎占满整个画面的前景区域（避免光照突变误检）
            if (cnt > (int)((double)sw * (double)sh * 0.85)) {
                continue;
            }

            double mean_x = sum_x / cnt;
            double mean_y = sum_y / cnt;
            double mu20 = sum_xx / cnt - mean_x * mean_x;
            double mu02 = sum_yy / cnt - mean_y * mean_y;
            double mu11 = sum_xy / cnt - mean_x * mean_y;

            // 主轴方向角（radians）
            double angle = 0.5 * std::atan2(2.0 * mu11, mu20 - mu02);

            // 协方差特征值估算等效椭圆长短轴长度（~4*sqrt(lambda)）
            double common = 0.5 * (mu20 + mu02);
            double diff = std::sqrt(std::max(0.0, 0.25 * (mu20 - mu02) * (mu20 - mu02) + mu11 * mu11));
            double lam1 = std::max(1.0, common + diff);
            double lam2 = std::max(1.0, common - diff);
            float major_len = (float)(4.0 * std::sqrt(lam1));
            float minor_len = (float)(4.0 * std::sqrt(lam2));

            ExtractedRoi roi;
            roi.left = clamp_int(min_sx * step, 0, w - 1);
            roi.top = clamp_int(min_sy * step, 0, h - 1);
            roi.right = clamp_int((max_sx + 1) * step, 0, w - 1);
            roi.bottom = clamp_int((max_sy + 1) * step, 0, h - 1);
            roi.cx = (float)mean_x;
            roi.cy = (float)mean_y;
            roi.angle_rad = (float)angle;
            roi.area = cnt * area_scale;
            roi.major_len = major_len;
            roi.minor_len = minor_len;
            roi.aspect_ratio = (minor_len > 1e-3f) ? (major_len / minor_len) : 1.0f;
            roi.mean_r = (float)(sum_r / cnt);
            roi.mean_g = (float)(sum_g / cnt);
            roi.mean_b = (float)(sum_b / cnt);

            out_rois.push_back(roi);
        }
    }

    // 按面积从大到小排序，保留前 max_rois 个
    std::sort(out_rois.begin(), out_rois.end(),
              [](const ExtractedRoi& a, const ExtractedRoi& b) { return a.area > b.area; });
    if (cfg.max_rois > 0 && (int)out_rois.size() > cfg.max_rois) {
        out_rois.resize((size_t)cfg.max_rois);
    }

    return true;
}

bool RoiExtractor::crop_and_deskew_rgb(const image_buffer_t& src_rgb,
                                       const ExtractedRoi& roi,
                                       int dst_w,
                                       int dst_h,
                                       uint8_t* dst_rgb,
                                       float padding_ratio,
                                       bool deskew) {
    if (!src_rgb.virt_addr || !dst_rgb || src_rgb.width <= 0 || src_rgb.height <= 0 || dst_w <= 0 || dst_h <= 0) {
        return false;
    }
    if (src_rgb.format != IMAGE_FORMAT_RGB888) {
        return false;
    }

    const int w = src_rgb.width;
    const int h = src_rgb.height;
    const int stride_w = src_rgb.width_stride > 0 ? src_rgb.width_stride : w;
    const int stride_bytes = stride_w * 3;
    const uint8_t* src = src_rgb.virt_addr;

    // 使用等效边长构造正方形裁剪视窗，保持目标纵横比不畸变
    float box_w = (float)std::max(1, roi.right - roi.left);
    float box_h = (float)std::max(1, roi.bottom - roi.top);
    float base_side = deskew ? std::max(roi.major_len, roi.minor_len) : std::max(box_w, box_h);
    if (base_side < 8.0f) {
        base_side = std::max(box_w, box_h);
    }
    float side = base_side * (1.0f + std::max(0.0f, padding_ratio) * 2.0f);

    float cos_a = deskew ? std::cos(roi.angle_rad) : 1.0f;
    float sin_a = deskew ? std::sin(roi.angle_rad) : 0.0f;

    float scale_x = side / (float)dst_w;
    float scale_y = side / (float)dst_h;
    float half_w = 0.5f * (float)dst_w;
    float half_h = 0.5f * (float)dst_h;

    for (int dy = 0; dy < dst_h; ++dy) {
        float ly = ((float)dy + 0.5f - half_h) * scale_y;
        uint8_t* out_row = dst_rgb + (size_t)dy * (size_t)dst_w * 3;
        for (int dx = 0; dx < dst_w; ++dx) {
            float lx = ((float)dx + 0.5f - half_w) * scale_x;
            // 反向映射回原图坐标（将目标主轴拉平到水平方向）
            float sx = roi.cx + lx * cos_a - ly * sin_a;
            float sy = roi.cy + lx * sin_a + ly * cos_a;

            if (sx < 0.0f || sy < 0.0f || sx >= (float)(w - 1) || sy >= (float)(h - 1)) {
                out_row[dx * 3 + 0] = 114;
                out_row[dx * 3 + 1] = 114;
                out_row[dx * 3 + 2] = 114;
                continue;
            }

            int x0 = (int)sx;
            int y0 = (int)sy;
            float fx = sx - (float)x0;
            float fy = sy - (float)y0;
            float w00 = (1.0f - fx) * (1.0f - fy);
            float w10 = fx * (1.0f - fy);
            float w01 = (1.0f - fx) * fy;
            float w11 = fx * fy;

            const uint8_t* p00 = src + y0 * stride_bytes + x0 * 3;
            const uint8_t* p10 = p00 + 3;
            const uint8_t* p01 = p00 + stride_bytes;
            const uint8_t* p11 = p01 + 3;

            for (int c = 0; c < 3; ++c) {
                float val = w00 * p00[c] + w10 * p10[c] + w01 * p01[c] + w11 * p11[c];
                out_row[dx * 3 + c] = (uint8_t)clamp_int((int)(val + 0.5f), 0, 255);
            }
        }
    }

    return true;
}
