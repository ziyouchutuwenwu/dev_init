#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod net;

use eframe::egui::{self, Color32, FontData, FontDefinitions, FontFamily, Rounding, Stroke};
use net::DiscoveredDevice;
use protocol::{netmask_to_prefix, validate_host_ip, DEFAULT_PORT};
use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::Duration;

// Industrial light theme palette (crisp, readable on shop-floor laptops)
const COLOR_BG: Color32 = Color32::from_rgb(245, 247, 250);
const COLOR_PANEL: Color32 = Color32::from_rgb(255, 255, 255);
const COLOR_PRIMARY: Color32 = Color32::from_rgb(22, 119, 255);
const COLOR_PRIMARY_HOVER: Color32 = Color32::from_rgb(64, 150, 255);
const COLOR_TEXT: Color32 = Color32::from_rgb(30, 41, 59);
const COLOR_MUTED: Color32 = Color32::from_rgb(100, 116, 139);
const COLOR_BORDER: Color32 = Color32::from_rgb(217, 224, 232);
const COLOR_SUCCESS: Color32 = Color32::from_rgb(22, 163, 74);
const COLOR_WARNING: Color32 = Color32::from_rgb(217, 119, 6);
const COLOR_ERROR: Color32 = Color32::from_rgb(220, 38, 38);
const COLOR_SELECTED_BG: Color32 = Color32::from_rgb(230, 244, 255);
const COLOR_HOVER_BG: Color32 = Color32::from_rgb(241, 245, 249);
const COLOR_CARD_HEADER: Color32 = Color32::from_rgb(248, 250, 252);

enum WorkerMsg {
    ScanDone(Result<Vec<DiscoveredDevice>, String>),
    ApplyDone(Result<String, String>),
}

struct IpToolApp {
    devices: Vec<DiscoveredDevice>,
    selected_mac: Option<String>,
    ip_input: String,
    netmask_input: String,
    gateway_input: String,
    status: String,
    status_is_error: bool,
    pending_notice: Option<String>,
    busy: bool,
    rx: Option<Receiver<WorkerMsg>>,
}

impl Default for IpToolApp {
    fn default() -> Self {
        Self {
            devices: Vec::new(),
            selected_mac: None,
            ip_input: String::new(),
            netmask_input: "255.255.255.0".to_string(),
            gateway_input: String::new(),
            status: "就绪。点击“扫描局域网”查找设备。".to_string(),
            status_is_error: false,
            pending_notice: None,
            busy: false,
            rx: None,
        }
    }
}

/// Load a system CJK font so Chinese text renders sharply without bundling a huge font file.
fn setup_chinese_font(ctx: &egui::Context) {
    let candidates: &[&str] = if cfg!(target_os = "windows") {
        &[
            r"C:\Windows\Fonts\msyh.ttc",
            r"C:\Windows\Fonts\msyh.ttf",
            r"C:\Windows\Fonts\simhei.ttf",
            r"C:\Windows\Fonts\simsun.ttc",
        ]
    } else if cfg!(target_os = "macos") {
        &[
            "/System/Library/Fonts/PingFang.ttc",
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
            "/System/Library/Fonts/STHeiti Light.ttc",
        ]
    } else {
        &[
            "/usr/share/fonts/TTF/wqy-microhei.ttc",
            "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
            "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
        ]
    };

    for path in candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fonts = FontDefinitions::default();
            fonts
                .font_data
                .insert("cjk".to_owned(), FontData::from_owned(bytes));
            if let Some(list) = fonts.families.get_mut(&FontFamily::Proportional) {
                list.insert(0, "cjk".to_owned());
            }
            if let Some(list) = fonts.families.get_mut(&FontFamily::Monospace) {
                list.push("cjk".to_owned());
            }
            ctx.set_fonts(fonts);
            return;
        }
    }
}

/// Configure a clean light industrial theme instead of egui's default dark gray.
fn setup_light_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::light();
    visuals.window_fill = COLOR_PANEL;
    visuals.panel_fill = COLOR_BG;
    visuals.faint_bg_color = COLOR_CARD_HEADER;
    visuals.extreme_bg_color = COLOR_PANEL;
    visuals.override_text_color = Some(COLOR_TEXT);
    visuals.window_rounding = Rounding::same(8.0);
    visuals.menu_rounding = Rounding::same(6.0);

    visuals.selection.bg_fill = COLOR_SELECTED_BG;
    visuals.selection.stroke = Stroke::new(1.0_f32, COLOR_PRIMARY);

    visuals.widgets.noninteractive.bg_fill = COLOR_PANEL;
    visuals.widgets.noninteractive.bg_stroke = Stroke::new(1.0_f32, COLOR_BORDER);
    visuals.widgets.noninteractive.fg_stroke = Stroke::new(1.0_f32, COLOR_TEXT);
    visuals.widgets.noninteractive.rounding = Rounding::same(6.0);

    visuals.widgets.inactive.bg_fill = COLOR_HOVER_BG;
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, COLOR_BORDER);
    visuals.widgets.inactive.fg_stroke = Stroke::new(1.0_f32, COLOR_TEXT);
    visuals.widgets.inactive.rounding = Rounding::same(6.0);

    visuals.widgets.hovered.bg_fill = COLOR_SELECTED_BG;
    visuals.widgets.hovered.bg_stroke = Stroke::new(1.0_f32, COLOR_PRIMARY_HOVER);
    visuals.widgets.hovered.fg_stroke = Stroke::new(1.0_f32, COLOR_PRIMARY);
    visuals.widgets.hovered.rounding = Rounding::same(6.0);

    visuals.widgets.active.bg_fill = Color32::from_rgb(186, 224, 255);
    visuals.widgets.active.bg_stroke = Stroke::new(1.0_f32, COLOR_PRIMARY);
    visuals.widgets.active.fg_stroke = Stroke::new(1.0_f32, COLOR_TEXT);
    visuals.widgets.active.rounding = Rounding::same(6.0);

    ctx.set_visuals(visuals);

    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = egui::vec2(8.0, 6.0);
    style.spacing.button_padding = egui::vec2(12.0, 6.0);
    style.spacing.scroll = egui::style::ScrollStyle::floating();
    ctx.set_style(style);
}

fn primary_button(ui: &mut egui::Ui, enabled: bool, text: &str, min_size: egui::Vec2) -> bool {
    let fill = if enabled {
        COLOR_PRIMARY
    } else {
        Color32::from_rgb(191, 219, 254)
    };
    let btn = egui::Button::new(
        egui::RichText::new(text)
            .color(Color32::WHITE)
            .strong()
            .size(14.0),
    )
    .fill(fill)
    .stroke(Stroke::NONE)
    .rounding(Rounding::same(6.0))
    .min_size(min_size);
    ui.add_enabled(enabled, btn).clicked()
}

/// Group discovered interfaces by physical host (`hostname`).
fn group_by_host(devices: &[DiscoveredDevice]) -> Vec<(String, Vec<DiscoveredDevice>)> {
    let mut map: BTreeMap<String, Vec<DiscoveredDevice>> = BTreeMap::new();
    for dev in devices {
        map.entry(dev.hostname.clone())
            .or_default()
            .push(dev.clone());
    }
    map.into_iter().collect()
}

/// Draw a full-row clickable interface row inside a host card.
fn draw_interface_row(ui: &mut egui::Ui, dev: &DiscoveredDevice, is_selected: bool) -> bool {
    let row_height = 40.0;
    let width = ui.available_width();
    let (rect, response) =
        ui.allocate_exact_size(egui::vec2(width, row_height), egui::Sense::click());
    let hovered = response.hovered();

    if ui.is_rect_visible(rect) {
        let bg = if is_selected {
            COLOR_SELECTED_BG
        } else if hovered {
            COLOR_HOVER_BG
        } else {
            COLOR_PANEL
        };
        let stroke = if is_selected {
            Stroke::new(1.0_f32, COLOR_PRIMARY)
        } else {
            Stroke::NONE
        };
        ui.painter()
            .rect(rect, Rounding::same(6.0), bg, stroke);

        // Fixed proportional column layout so content never overflows or needs horizontal scroll.
        let x0 = rect.left() + 10.0;
        let w = (rect.width() - 16.0).max(100.0);
        let cols: [(f32, &str, Color32, bool); 7] = [
            (0.00, &dev.iface_name, COLOR_TEXT, true),
            (
                0.11,
                if dev.is_wireless { "无线" } else { "有线" },
                if dev.is_wireless {
                    COLOR_WARNING
                } else {
                    COLOR_PRIMARY
                },
                false,
            ),
            (0.18, &dev.mac, COLOR_TEXT, true),
            (
                0.40,
                "", // IP drawn below
                COLOR_TEXT,
                true,
            ),
            (
                0.57,
                "", // Netmask drawn below
                COLOR_MUTED,
                true,
            ),
            (
                0.75,
                "", // Gateway drawn below
                COLOR_MUTED,
                true,
            ),
            (
                0.92,
                if dev.carrier { "已连接" } else { "未连接" },
                if dev.carrier {
                    COLOR_SUCCESS
                } else {
                    COLOR_MUTED
                },
                false,
            ),
        ];

        let mac_upper = dev.mac.to_ascii_uppercase();
        let ip_str = dev
            .ip
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string());
        let mask_str = dev
            .netmask
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string());
        let gw_str = dev
            .gateway
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string());

        let y_mid = rect.center().y;
        for (idx, (ratio, literal, color, mono)) in cols.iter().enumerate() {
            let text = match idx {
                2 => mac_upper.as_str(),
                3 => ip_str.as_str(),
                4 => mask_str.as_str(),
                5 => gw_str.as_str(),
                _ => literal,
            };
            let font_id = if *mono {
                egui::FontId::monospace(12.5)
            } else {
                egui::FontId::proportional(13.0)
            };
            ui.painter().text(
                egui::pos2(x0 + w * ratio, y_mid),
                egui::Align2::LEFT_CENTER,
                text,
                font_id,
                *color,
            );
        }
    }

    if response.hovered() {
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }

    response.clicked()
}

fn draw_table_header(ui: &mut egui::Ui) {
    let height = 22.0;
    let width = ui.available_width();
    let (rect, _) = ui.allocate_exact_size(egui::vec2(width, height), egui::Sense::hover());
    if !ui.is_rect_visible(rect) {
        return;
    }
    let x0 = rect.left() + 10.0;
    let w = (rect.width() - 16.0).max(100.0);
    let headers: [(f32, &str); 7] = [
        (0.00, "网口"),
        (0.11, "类型"),
        (0.18, "MAC 地址"),
        (0.40, "当前 IP"),
        (0.57, "子网掩码"),
        (0.75, "默认网关"),
        (0.92, "状态"),
    ];
    let y_mid = rect.center().y;
    for (ratio, label) in headers {
        ui.painter().text(
            egui::pos2(x0 + w * ratio, y_mid),
            egui::Align2::LEFT_CENTER,
            label,
            egui::FontId::proportional(12.0),
            COLOR_MUTED,
        );
    }
}

impl IpToolApp {
    fn start_scan(&mut self, ctx: &egui::Context) {
        self.pending_notice = None;
        self.set_status("正在通过 UDP 广播扫描局域网设备...");
        self.spawn_scan(ctx);
    }

    fn start_scan_after_apply(&mut self, ctx: &egui::Context, notice: String) {
        self.set_status(format!("{notice}，正在刷新列表..."));
        self.pending_notice = Some(notice);
        self.spawn_scan(ctx);
    }

    fn spawn_scan(&mut self, ctx: &egui::Context) {
        let (tx, rx) = mpsc::channel();
        let ctx_clone = ctx.clone();
        self.busy = true;
        self.rx = Some(rx);

        thread::spawn(move || {
            let res = net::discover_devices(DEFAULT_PORT, Duration::from_millis(1200));
            let _ = tx.send(WorkerMsg::ScanDone(res));
            ctx_clone.request_repaint();
        });
    }

    fn start_apply(&mut self, ctx: &egui::Context) {
        let target_mac = match self.selected_mac.clone() {
            Some(m) => m,
            None => {
                self.set_error("请先在左侧列表中点击选择一台设备的网口。");
                return;
            }
        };
        let ip: Ipv4Addr = match self.ip_input.trim().parse() {
            Ok(v) => v,
            Err(_) => {
                self.set_error("IP 地址格式不正确。");
                return;
            }
        };
        if let Err(msg) = validate_host_ip(ip) {
            self.set_error(format!("IP 地址不可用：{msg}"));
            return;
        }
        let netmask: Ipv4Addr = match self.netmask_input.trim().parse() {
            Ok(v) => v,
            Err(_) => {
                self.set_error("子网掩码格式不正确。");
                return;
            }
        };
        if netmask_to_prefix(netmask).is_none() {
            self.set_error("子网掩码必须是连续的 IPv4 掩码（如 255.255.255.0）。");
            return;
        }
        let gw_trimmed = self.gateway_input.trim();
        let gateway: Option<Ipv4Addr> = if gw_trimmed.is_empty() {
            None
        } else {
            match gw_trimmed.parse::<Ipv4Addr>() {
                Ok(v) => {
                    if let Err(msg) = validate_host_ip(v) {
                        self.set_error(format!("默认网关不可用：{msg}"));
                        return;
                    }
                    Some(v)
                }
                Err(_) => {
                    self.set_error("默认网关格式不正确。");
                    return;
                }
            }
        };

        let (tx, rx) = mpsc::channel();
        let ctx_clone = ctx.clone();
        self.busy = true;
        self.rx = Some(rx);
        self.set_status(format!(
            "正在下发配置：{} -> {ip} ...",
            target_mac.to_ascii_uppercase()
        ));

        thread::spawn(move || {
            let res = net::send_set_ip(
                DEFAULT_PORT,
                &target_mac,
                ip,
                netmask,
                gateway,
                Duration::from_millis(5000),
            );
            let _ = tx.send(WorkerMsg::ApplyDone(res));
            ctx_clone.request_repaint();
        });
    }

    fn select_device(&mut self, dev: &DiscoveredDevice) {
        self.selected_mac = Some(dev.mac.clone());
        self.ip_input = dev.ip.map(|v| v.to_string()).unwrap_or_default();
        self.netmask_input = dev
            .netmask
            .map(|v| v.to_string())
            .unwrap_or_else(|| "255.255.255.0".to_string());
        self.gateway_input = dev.gateway.map(|v| v.to_string()).unwrap_or_default();
    }

    fn set_status(&mut self, msg: impl Into<String>) {
        self.status = msg.into();
        self.status_is_error = false;
    }

    fn set_error(&mut self, msg: impl Into<String>) {
        self.status = msg.into();
        self.status_is_error = true;
    }

    fn poll_worker(&mut self, ctx: &egui::Context) {
        let msg = if let Some(ref rx) = self.rx {
            rx.try_recv().ok()
        } else {
            None
        };

        if let Some(m) = msg {
            self.busy = false;
            self.rx = None;
            match m {
                WorkerMsg::ScanDone(Ok(list)) => {
                    let iface_count = list.len();
                    let host_count = group_by_host(&list).len();
                    self.devices = list;
                    if let Some(ref mac) = self.selected_mac {
                        if !self.devices.iter().any(|d| d.mac == *mac) {
                            self.selected_mac = None;
                        }
                    }
                    if self.selected_mac.is_none() {
                        if let Some(first) = self.devices.first().cloned() {
                            self.select_device(&first);
                        }
                    }
                    if let Some(notice) = self.pending_notice.take() {
                        self.set_status(notice);
                    } else {
                        self.set_status(format!(
                            "扫描完成，共发现 {host_count} 台设备（{iface_count} 个网口）。"
                        ));
                    }
                }
                WorkerMsg::ScanDone(Err(err)) => {
                    self.pending_notice = None;
                    self.set_error(format!("扫描失败：{err}"));
                }
                WorkerMsg::ApplyDone(Ok(msg)) => {
                    self.start_scan_after_apply(ctx, format!("设置成功：{msg}"));
                }
                WorkerMsg::ApplyDone(Err(err)) => {
                    self.pending_notice = None;
                    self.set_error(format!("配置失败：{err}"));
                }
            }
        }
    }
}

impl eframe::App for IpToolApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.poll_worker(ctx);

        let top_frame = egui::Frame::none()
            .fill(COLOR_PANEL)
            .stroke(Stroke::new(1.0_f32, COLOR_BORDER))
            .inner_margin(egui::Margin::symmetric(14.0, 10.0));

        egui::TopBottomPanel::top("top_bar")
            .frame(top_frame)
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        egui::RichText::new("IP 配置工具")
                            .size(18.0)
                            .strong()
                            .color(COLOR_PRIMARY),
                    );
                });
            });

        let bottom_frame = egui::Frame::none()
            .fill(COLOR_PANEL)
            .stroke(Stroke::new(1.0_f32, COLOR_BORDER))
            .inner_margin(egui::Margin::symmetric(14.0, 6.0));

        egui::TopBottomPanel::bottom("status_bar")
            .frame(bottom_frame)
            .show(ctx, |ui| {
                let color = if self.status_is_error {
                    COLOR_ERROR
                } else {
                    COLOR_SUCCESS
                };
                ui.colored_label(color, &self.status);
            });

        let config_frame = egui::Frame::none()
            .fill(COLOR_BG)
            .inner_margin(egui::Margin {
                left: 12.0,
                right: 12.0,
                top: 4.0,
                bottom: 10.0,
            });

        egui::TopBottomPanel::bottom("config_panel")
            .frame(config_frame)
            .show(ctx, |ui| {
                egui::Frame::none()
                    .fill(COLOR_PANEL)
                    .stroke(Stroke::new(1.0_f32, COLOR_BORDER))
                    .rounding(Rounding::same(8.0))
                    .inner_margin(egui::Margin::symmetric(16.0, 12.0))
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new("配置静态 IP").size(15.0).strong());
                            ui.separator();
                            let selected_label = self
                                .selected_mac
                                .as_deref()
                                .map(|m| m.to_ascii_uppercase())
                                .unwrap_or_else(|| "（未选择设备）".to_string());
                            ui.label(egui::RichText::new("目标 MAC：").color(COLOR_MUTED));
                            ui.monospace(egui::RichText::new(&selected_label).strong());
                        });
                        ui.add_space(10.0);

                        ui.horizontal(|ui| {
                            ui.label("IP 地址：");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.ip_input)
                                    .desired_width(160.0)
                                    .margin(egui::vec2(8.0, 6.0))
                                    .vertical_align(egui::Align::Center)
                                    .hint_text("192.168.1.50"),
                            );
                            ui.add_space(12.0);

                            ui.label("子网掩码：");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.netmask_input)
                                    .desired_width(160.0)
                                    .margin(egui::vec2(8.0, 6.0))
                                    .vertical_align(egui::Align::Center)
                                    .hint_text("255.255.255.0"),
                            );
                            ui.add_space(12.0);

                            ui.label("默认网关：");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.gateway_input)
                                    .desired_width(160.0)
                                    .margin(egui::vec2(8.0, 6.0))
                                    .vertical_align(egui::Align::Center)
                                    .hint_text("192.168.1.1"),
                            );
                            ui.add_space(16.0);

                            let can_apply = !self.busy && self.selected_mac.is_some();
                            if primary_button(ui, can_apply, "设置", egui::vec2(104.0, 30.0)) {
                                self.start_apply(ctx);
                            }
                        });
                    });
            });

        let center_frame = egui::Frame::none()
            .fill(COLOR_BG)
            .inner_margin(egui::Margin {
                left: 12.0,
                right: 12.0,
                top: 12.0,
                bottom: 6.0,
            });

        egui::CentralPanel::default()
            .frame(center_frame)
            .show(ctx, |ui| {
                let groups = group_by_host(&self.devices);
                egui::Frame::none()
                    .fill(COLOR_PANEL)
                    .stroke(Stroke::new(1.0_f32, COLOR_BORDER))
                    .rounding(Rounding::same(8.0))
                    .inner_margin(egui::Margin::same(14.0))
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(
                                egui::RichText::new(format!("设备列表（{}）", groups.len()))
                                    .size(16.0)
                                    .strong(),
                            );
                            if !groups.is_empty() {
                                ui.label(
                                    egui::RichText::new("点击任意一行即可选中对应网口")
                                        .size(12.0)
                                        .color(COLOR_MUTED),
                                );
                            }
                            ui.with_layout(
                                egui::Layout::right_to_left(egui::Align::Center),
                                |ui| {
                                    if primary_button(
                                        ui,
                                        !self.busy,
                                        "扫描局域网",
                                        egui::vec2(104.0, 28.0),
                                    ) {
                                        self.start_scan(ctx);
                                    }
                                    if self.busy {
                                        ui.spinner();
                                    }
                                },
                            );
                        });
                        ui.separator();

                        if groups.is_empty() {
                            ui.add_space(24.0);
                            ui.label("暂未发现设备。");
                            ui.add_space(4.0);
                            ui.label(
                                egui::RichText::new(
                                    "请确认设备已上电、网线接入同一局域网",
                                )
                                .color(COLOR_MUTED),
                            );
                            return;
                        }

                        let mut newly_selected: Option<DiscoveredDevice> = None;

                        egui::ScrollArea::vertical()
                            .auto_shrink([false, true])
                            .show(ui, |ui| {
                                for (host, ifaces) in &groups {
                                    egui::Frame::none()
                                        .fill(COLOR_PANEL)
                                        .stroke(Stroke::new(1.0_f32, COLOR_BORDER))
                                        .rounding(Rounding::same(6.0))
                                        .inner_margin(egui::Margin::same(0.0))
                                        .show(ui, |ui| {
                                            // Host header strip
                                            egui::Frame::none()
                                                .fill(COLOR_CARD_HEADER)
                                                .rounding(Rounding {
                                                    nw: 6.0,
                                                    ne: 6.0,
                                                    sw: 0.0,
                                                    se: 0.0,
                                                })
                                                .inner_margin(egui::Margin::symmetric(12.0, 7.0))
                                                .show(ui, |ui| {
                                                    ui.horizontal(|ui| {
                                                        ui.label(
                                                            egui::RichText::new(host)
                                                                .strong()
                                                                .size(14.0),
                                                        );
                                                        ui.label(
                                                            egui::RichText::new(format!(
                                                                "{} 个网口",
                                                                ifaces.len()
                                                            ))
                                                            .size(12.0)
                                                            .color(COLOR_MUTED),
                                                        );
                                                    });
                                                });

                                            // Interface rows inside this physical device
                                            egui::Frame::none()
                                                .inner_margin(egui::Margin::symmetric(6.0, 4.0))
                                                .show(ui, |ui| {
                                                    draw_table_header(ui);
                                                    for dev in ifaces {
                                                        let is_selected =
                                                            self.selected_mac.as_deref()
                                                                == Some(dev.mac.as_str());
                                                        if draw_interface_row(ui, dev, is_selected)
                                                        {
                                                            newly_selected = Some(dev.clone());
                                                        }
                                                    }
                                                });
                                        });
                                    ui.add_space(8.0);
                                }
                            });

                        if let Some(dev) = newly_selected {
                            self.select_device(&dev);
                        }
                    });
            });
    }
}

fn main() -> eframe::Result<()> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([1040.0, 620.0])
            .with_min_inner_size([920.0, 480.0]),
        ..Default::default()
    };
    eframe::run_native(
        "IP 配置工具",
        options,
        Box::new(|cc| {
            setup_light_theme(&cc.egui_ctx);
            setup_chinese_font(&cc.egui_ctx);
            Ok(Box::<IpToolApp>::default())
        }),
    )
}
