pub const model_label_map = .{
    .{ "industry", @embedFile("../../resources/industry.txt") },
    .{ "wanwu", @embedFile("../../resources/wanwu.txt") },
    .{ "chache", @embedFile("../../resources/chache.txt") },
    // .{ "license_plate", @embedFile("../../resources/chepai/license_plate.txt") },
    // .{ "lprnet", @embedFile("../../resources/chepai/lprnet.txt") },
    .{ "pose", @embedFile("../../resources/pose.txt") },
    .{ "ocr_det", @embedFile("../../resources/ocr/ocr_det.txt") },
    .{ "ocr_rec", @embedFile("../../resources/ocr/ocr_rec.txt") },
};
