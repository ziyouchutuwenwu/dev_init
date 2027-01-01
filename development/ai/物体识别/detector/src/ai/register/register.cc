#include "ai/register/register.h"
#include "ai/infer_manager/infer_manager.h"
#include "ai/infer/yolo11/yolo11_infer.h"
#include "ai/infer/plate_det/plate_det_infer.h"
#include "ai/infer/lprnet/lprnet_infer.h"
#include "ai/infer/dinov2/dinov2_infer.h"
#include "ai/infer/fastsam/fastsam_infer.h"
#include "ai/infer/yolov8_pose/yolov8_pose_infer.h"
#include "ai/infer/ppocr/ppocr_infer.h"

void bind_model_files(InferManager& manager) {
    // yolo11 / yolov8
    manager.bind_model_id("wanwu", "model/wanwu.rknn");
    manager.bind_model_id("industry", "model/industry.rknn");
    manager.bind_model_id("chache", "model/chache.rknn");

//     // 车牌识别
//     manager.bind_model_id("license_plate", "model/license_plate.rknn");
//     manager.bind_model_id("lprnet", "model/lprnet.rknn");

    // 自己标定，不需要训练
    manager.bind_model_id("dinov2", "model/smart.rknn");
    // 标定时勾勒轮廓
    FastSamInfer::instance().set_model_path("model/koutu.rknn");
    FastSamInfer::instance().set_idle_timeout_sec(0);
    FastSamInfer::instance().load();

    // 人员姿态
    manager.bind_model_id("pose", "model/pose.rknn");

    // ocr
    manager.bind_model_id("ocr_det", "model/ocr_det.rknn");
    manager.bind_model_id("ocr_rec", "model/ocr_rec.rknn");
}

void register_groups(InferManager& manager) {
    manager.register_group("smart", "标定识别")
           .step(std::make_shared<DinoV2Infer>("dinov2"));

    manager.register_group("wanwu", "万物检测")
           .step(std::make_shared<Yolo11Infer>("wanwu"));

    manager.register_group("industry", "工业安全")
           .step(std::make_shared<Yolo11Infer>("industry"));

    manager.register_group("chache", "叉车防撞")
        .step(std::make_shared<Yolo11Infer>("chache"));

    manager.register_group("pose", "人体姿态")
           .step(std::make_shared<Yolov8PoseInfer>("pose"));

    manager.register_group("ocr", "文字识别")
           .step(std::make_shared<PpocrDetInfer>("ocr_det"))
           .step(std::make_shared<PpocrRecInfer>("ocr_rec"));

//     manager.register_group("chepai", "车牌")
//            .step(std::make_shared<PlateDetInfer>("license_plate"))
//            .step(std::make_shared<LprNetInfer>("lprnet"));
}

void register_models(InferManager& manager) {
    bind_model_files(manager);
    register_groups(manager);
}
