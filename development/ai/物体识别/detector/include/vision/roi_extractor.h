#ifndef VISION_ROI_EXTRACTOR_H
#define VISION_ROI_EXTRACTOR_H

#include "image_utils.h"
#include <cstdint>
#include <vector>

struct ExtractedRoi {
    // 原始图像上的轴对齐包围框
    int left = 0;
    int top = 0;
    int right = 0;
    int bottom = 0;

    // 质心与主轴旋转信息（弧度，可用于转正）
    float cx = 0.0f;
    float cy = 0.0f;
    float angle_rad = 0.0f;

    // 几何与颜色特征（可用于配合 DINOv2 做多维筛选/分类）
    int area = 0;
    float major_len = 0.0f;
    float minor_len = 0.0f;
    float aspect_ratio = 1.0f;
    float mean_r = 0.0f;
    float mean_g = 0.0f;
    float mean_b = 0.0f;
};

struct RoiExtractConfig {
    int bg_diff_thresh = 28;       // 与边缘背景中位色/均色的最小差异阈值
    int min_area = 400;            // 最小连通域面积（过滤噪点）
    int max_rois = 16;             // 单帧最多提取目标数
    float crop_padding = 0.15f;    // 转正裁剪时的四周留白比例
    bool auto_deskew = true;       // 是否按主轴自动转正
    bool sample_step_2 = true;     // 是否 2x 下采样加速连通域扫描
};

class RoiExtractor {
public:
    // 从 RGB888 图像中检测前景目标轮廓并返回包围框与几何特征（类似 OpenCV threshold + findContours + minAreaRect）
    static bool detect_foreground_rois(const image_buffer_t& src_rgb,
                                       std::vector<ExtractedRoi>& out_rois,
                                       const RoiExtractConfig& cfg = RoiExtractConfig());

    // 按 ExtractedRoi 的质心与主轴角度做旋转拉正并裁剪缩放为 RGB888（类似 OpenCV warpAffine）
    static bool crop_and_deskew_rgb(const image_buffer_t& src_rgb,
                                    const ExtractedRoi& roi,
                                    int dst_w,
                                    int dst_h,
                                    uint8_t* dst_rgb,
                                    float padding_ratio = 0.15f,
                                    bool deskew = true);
};

#endif
