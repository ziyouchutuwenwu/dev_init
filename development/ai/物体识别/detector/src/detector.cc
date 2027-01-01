#include "detector.h"
#include "ipc_consts.h"
#include "engine/engine.h"
#include "channel/channel.h"
#include "channel/channel_manager.h"
#include "hardware/npu_infer.h"
#include "ai/infer/dinov2/dinov2_infer.h"
#include "ai/infer/fastsam/fastsam_infer.h"
#include "vision/roi_extractor.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <signal.h>
#include <endian.h>
#include <cstring>
#include <cstdio>
#include <cerrno>
#include <atomic>
#include <thread>
#include <vector>
#include <mutex>
#include <algorithm>
#include <string>
#include <sys/stat.h>

static std::atomic<bool> g_running{true};
static std::atomic<int> g_active_clients{0};
static std::mutex g_clients_mutex;
static std::vector<int> g_client_fds;

static void register_client(int fd) {
    std::lock_guard<std::mutex> lock(g_clients_mutex);
    g_client_fds.push_back(fd);
}

static void unregister_client(int fd) {
    std::lock_guard<std::mutex> lock(g_clients_mutex);
    auto it = std::find(g_client_fds.begin(), g_client_fds.end(), fd);
    if (it != g_client_fds.end()) {
        g_client_fds.erase(it);
    }
}

static void shutdown_all_clients() {
    std::lock_guard<std::mutex> lock(g_clients_mutex);
    for (int fd : g_client_fds) {
        shutdown(fd, SHUT_RDWR);
    }
}

static void sig_handler(int sig) {
    (void)sig;
    g_running = false;
}

static bool read_exact(int fd, void* buf, size_t n) {
    size_t total = 0;
    char* p = static_cast<char*>(buf);
    int retry_count = 0;
    while (total < n) {
        if (!g_running) {
            return false;
        }
        ssize_t ret = read(fd, p + total, n - total);
        if (ret <= 0) {
            if (ret < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                if (total > 0 && ++retry_count > 5) {
                    return false;
                }
                continue;
            }
            return false;
        }
        total += static_cast<size_t>(ret);
        retry_count = 0;
    }
    return true;
}

static bool write_exact(int fd, const void* buf, size_t n) {
    size_t total = 0;
    const char* p = static_cast<const char*>(buf);
    int retry_count = 0;
    while (total < n) {
        if (!g_running) {
            return false;
        }
        ssize_t ret = write(fd, p + total, n - total);
        if (ret <= 0) {
            if (ret < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                if (++retry_count > 5) {
                    return false;
                }
                usleep(1000);
                continue;
            }
            return false;
        }
        total += static_cast<size_t>(ret);
        retry_count = 0;
    }
    return true;
}

struct ClientSessionGuard {
    int fd;
    explicit ClientSessionGuard(int f) : fd(f) {
        g_active_clients++;
        register_client(fd);
    }
    ~ClientSessionGuard() {
        unregister_client(fd);
        close(fd);
        g_active_clients--;
    }
    ClientSessionGuard(const ClientSessionGuard&) = delete;
    ClientSessionGuard& operator=(const ClientSessionGuard&) = delete;
};

static std::shared_ptr<DinoV2Infer> get_teach_model() {
    auto manager = NpuInfer::shareInstance().get_infer_manager();
    if (!manager) {
        return nullptr;
    }
    auto group = manager->get_group("smart");
    if (!group) {
        return nullptr;
    }
    return std::dynamic_pointer_cast<DinoV2Infer>(group->step_at(0));
}

static std::string get_thumb_dir(const std::shared_ptr<DinoV2Infer>& dino) {
    if (!dino) return "model/smart_thumbs";
    std::string tp = dino->template_path();
    size_t slash = tp.find_last_of('/');
    std::string base = (slash != std::string::npos) ? tp.substr(0, slash) : ".";
    return base + "/smart_thumbs";
}

static std::vector<uint8_t> encode_rgb888_to_bmp(const uint8_t* rgb, int w, int h) {
    std::vector<uint8_t> bmp;
    if (!rgb || w <= 0 || h <= 0) return bmp;
    const int row_stride = ((w * 3) + 3) & ~3;
    const uint32_t img_size = (uint32_t)(row_stride * h);
    const uint32_t file_size = 54u + img_size;
    bmp.resize(file_size, 0);

    // BITMAPFILEHEADER (14 bytes)
    bmp[0] = 'B'; bmp[1] = 'M';
    memcpy(bmp.data() + 2, &file_size, 4);
    uint32_t off_bits = 54u;
    memcpy(bmp.data() + 10, &off_bits, 4);

    // BITMAPINFOHEADER (40 bytes), top-down via negative height
    uint32_t hdr_size = 40u;
    int32_t bw = w;
    int32_t bh = -h;
    uint16_t planes = 1u;
    uint16_t bpp = 24u;
    memcpy(bmp.data() + 14, &hdr_size, 4);
    memcpy(bmp.data() + 18, &bw, 4);
    memcpy(bmp.data() + 22, &bh, 4);
    memcpy(bmp.data() + 26, &planes, 2);
    memcpy(bmp.data() + 28, &bpp, 2);
    memcpy(bmp.data() + 34, &img_size, 4);

    uint8_t* dst = bmp.data() + 54;
    for (int y = 0; y < h; ++y) {
        const uint8_t* srow = rgb + (size_t)y * (size_t)w * 3;
        uint8_t* drow = dst + (size_t)y * (size_t)row_stride;
        for (int x = 0; x < w; ++x) {
            drow[x * 3 + 0] = srow[x * 3 + 2]; // B
            drow[x * 3 + 1] = srow[x * 3 + 1]; // G
            drow[x * 3 + 2] = srow[x * 3 + 0]; // R
        }
    }
    return bmp;
}

static std::string base64_encode(const uint8_t* data, size_t len) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve(((len + 2) / 3) * 4);
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = (uint32_t)data[i] << 16;
        if (i + 1 < len) v |= (uint32_t)data[i + 1] << 8;
        if (i + 2 < len) v |= (uint32_t)data[i + 2];
        out.push_back(tbl[(v >> 18) & 0x3F]);
        out.push_back(tbl[(v >> 12) & 0x3F]);
        out.push_back((i + 1 < len) ? tbl[(v >> 6) & 0x3F] : '=');
        out.push_back((i + 2 < len) ? tbl[v & 0x3F] : '=');
    }
    return out;
}

static bool save_rgb_bmp_file(const std::string& dir, const std::string& path, const uint8_t* rgb, int w, int h) {
    if (!rgb || w <= 0 || h <= 0) return false;
    // 自动裁掉四周 letterbox/deskew 填充的纯灰边 (114, 114, 114)
    auto is_pad_pixel = [&](int x, int y) {
        const uint8_t* p = rgb + ((size_t)y * (size_t)w + (size_t)x) * 3;
        return std::abs((int)p[0] - 114) <= 2 &&
               std::abs((int)p[1] - 114) <= 2 &&
               std::abs((int)p[2] - 114) <= 2;
    };
    int top = 0, bottom = h - 1, left = 0, right = w - 1;
    while (top < bottom) {
        bool all_pad = true;
        for (int x = 0; x < w; x += 2) { if (!is_pad_pixel(x, top)) { all_pad = false; break; } }
        if (!all_pad) break;
        ++top;
    }
    while (bottom > top) {
        bool all_pad = true;
        for (int x = 0; x < w; x += 2) { if (!is_pad_pixel(x, bottom)) { all_pad = false; break; } }
        if (!all_pad) break;
        --bottom;
    }
    while (left < right) {
        bool all_pad = true;
        for (int y = top; y <= bottom; y += 2) { if (!is_pad_pixel(left, y)) { all_pad = false; break; } }
        if (!all_pad) break;
        ++left;
    }
    while (right > left) {
        bool all_pad = true;
        for (int y = top; y <= bottom; y += 2) { if (!is_pad_pixel(right, y)) { all_pad = false; break; } }
        if (!all_pad) break;
        --right;
    }
    int cw = right - left + 1;
    int ch = bottom - top + 1;
    if (cw < 8 || ch < 8) { left = 0; top = 0; cw = w; ch = h; }

    std::vector<uint8_t> cropped((size_t)cw * (size_t)ch * 3);
    for (int y = 0; y < ch; ++y) {
        memcpy(cropped.data() + (size_t)y * (size_t)cw * 3,
               rgb + ((size_t)(top + y) * (size_t)w + (size_t)left) * 3,
               (size_t)cw * 3);
    }

    mkdir(dir.c_str(), 0755);
    auto bmp = encode_rgb888_to_bmp(cropped.data(), cw, ch);
    if (bmp.empty()) return false;
    FILE* fp = fopen(path.c_str(), "wb");
    if (!fp) return false;
    size_t written = fwrite(bmp.data(), 1, bmp.size(), fp);
    fclose(fp);
    return written == bmp.size();
}

static bool write_json_resp(int client_fd, std::vector<uint8_t>& resp_buf, int32_t status, const std::string& json) {
    uint32_t json_len = static_cast<uint32_t>(json.size());
    uint32_t resp_payload_len = 4 + 8 + 8 + 4 + json_len;
    size_t total_resp_len = 5 + resp_payload_len;
    if (resp_buf.size() < total_resp_len) {
        resp_buf.resize(total_resp_len);
    }
    uint32_t net_resp_len = htobe32(resp_payload_len);
    memcpy(resp_buf.data(), &net_resp_len, 4);
    resp_buf[4] = RESP_DETECT_RESULT;

    int32_t net_status = htobe32(status);
    uint64_t net_idx = htobe64(0);
    int64_t net_pts = htobe64(0);
    uint32_t net_json_len = htobe32(json_len);

    memcpy(resp_buf.data() + 5, &net_status, 4);
    memcpy(resp_buf.data() + 9, &net_idx, 8);
    memcpy(resp_buf.data() + 17, &net_pts, 8);
    memcpy(resp_buf.data() + 25, &net_json_len, 4);
    if (json_len > 0) {
        memcpy(resp_buf.data() + 29, json.data(), json_len);
    }
    return write_exact(client_fd, resp_buf.data(), total_resp_len);
}

static void handle_client(int client_fd) {
    ClientSessionGuard guard(client_fd);

    struct timeval tv;
    tv.tv_sec = 1;
    tv.tv_usec = 0;
    setsockopt(client_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct timeval snd_tv;
    snd_tv.tv_sec = 3;
    snd_tv.tv_usec = 0;
    setsockopt(client_fd, SOL_SOCKET, SO_SNDTIMEO, &snd_tv, sizeof(snd_tv));

    try {
        std::vector<uint8_t> payload_buf;
        std::vector<char> detect_out_buf(1024 * 1024);
        std::vector<uint8_t> resp_buf;

        while (g_running) {
            uint8_t hdr[IPC_HEADER_LEN];
            if (!read_exact(client_fd, hdr, IPC_HEADER_LEN)) {
                break;
            }

            uint32_t payload_len = 0;
            memcpy(&payload_len, hdr, 4);
            payload_len = be32toh(payload_len);
            uint8_t cmd = hdr[4];

            if (payload_len > IPC_MAX_PAYLOAD_LEN) {
                fprintf(stderr, "接收到超长异常报文: %u 字节，断开连接\n", payload_len);
                break;
            }

            if (payload_buf.size() < payload_len) {
                payload_buf.resize(payload_len);
            }

            if (payload_len > 0) {
                if (!read_exact(client_fd, payload_buf.data(), payload_len)) {
                    break;
                }
            }

            switch (cmd) {
                case CMD_PING: {
                    uint8_t resp[5];
                    uint32_t resp_len = htobe32(0);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_PONG;
                    if (!write_exact(client_fd, resp, 5)) goto exit_loop;
                    break;
                }

                case CMD_CREATE_CHANNEL: {
                    if (payload_len <= 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);

                    std::string raw_cfg(reinterpret_cast<char*>(payload_buf.data() + 4), payload_len - 4);
                    std::string codec_name = raw_cfg;
                    std::string model_id = "";
                    size_t colon_pos = raw_cfg.find(':');
                    if (colon_pos != std::string::npos) {
                        codec_name = raw_cfg.substr(0, colon_pos);
                        model_id = raw_cfg.substr(colon_pos + 1);
                    }

                    std::string lower_codec = codec_name;
                    std::transform(lower_codec.begin(), lower_codec.end(), lower_codec.begin(), ::tolower);

                    int codec_type = -1;
                    if (lower_codec.find("264") != std::string::npos || lower_codec.find("avc") != std::string::npos) {
                        codec_type = 0;
                    } else if (lower_codec.find("265") != std::string::npos || lower_codec.find("hevc") != std::string::npos) {
                        codec_type = 1;
                    } else {
                        fprintf(stderr, "[detector] 错误: 通道 %u 请求了不支持的编码格式: %s (仅支持 h264/h265)\n", ch, codec_name.c_str());
                    }

                    int ret = -1;
                    if (codec_type >= 0) {
                        printf("[detector] 收到创建通道指令: 通道=%u, 编码格式=%s, 绑定模型=%s\n", ch, codec_name.c_str(), model_id.c_str());
                        auto channel = ChannelManager::instance().create_one(static_cast<int>(ch), codec_type, model_id);
                        ret = channel ? 0 : -1;
                    }

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_RELEASE_CHANNEL: {
                    if (payload_len < 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);
                    int ret = ChannelManager::instance().release_one(static_cast<int>(ch));

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_FLUSH_CHANNEL: {
                    if (payload_len < 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);
                    int ret = ChannelManager::instance().flush_one(static_cast<int>(ch));

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_FEED_PACKET: {
                    if (payload_len < 20) goto err_resp;
                    uint32_t ch = 0;
                    uint64_t frame_idx = 0;
                    int64_t pts_ms = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    memcpy(&frame_idx, payload_buf.data() + 4, 8);
                    memcpy(&pts_ms, payload_buf.data() + 12, 8);
                    ch = be32toh(ch);
                    frame_idx = be64toh(frame_idx);
                    pts_ms = be64toh(pts_ms);
                    const unsigned char* packet_data = payload_buf.data() + 20;
                    int packet_size = static_cast<int>(payload_len - 20);

                    auto channel = ChannelManager::instance().get(static_cast<int>(ch));
                    int ret = channel ? channel->bin_to_img_stream(packet_data, packet_size, frame_idx, pts_ms) : -1;

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_DETECT_LATEST: {
                    if (payload_len < 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);

                    unsigned long long out_frame_idx = 0;
                    long long out_pts_ms = 0;
                    auto channel = ChannelManager::instance().get(static_cast<int>(ch));
                    int ret = channel ? channel->detect_img_bin(
                        detect_out_buf.data(),
                        static_cast<int>(detect_out_buf.size()),
                        &out_frame_idx,
                        &out_pts_ms
                    ) : -1;

                    uint32_t json_len = (ret > 0) ? static_cast<uint32_t>(ret) : 0;
                    if (json_len > detect_out_buf.size()) {
                        json_len = static_cast<uint32_t>(detect_out_buf.size());
                    }
                    uint32_t resp_payload_len = 4 + 8 + 8 + 4 + json_len;
                    size_t total_resp_len = 5 + resp_payload_len;

                    if (resp_buf.size() < total_resp_len) {
                        resp_buf.resize(total_resp_len);
                    }
                    uint32_t net_resp_len = htobe32(resp_payload_len);
                    memcpy(resp_buf.data(), &net_resp_len, 4);
                    resp_buf[4] = RESP_DETECT_RESULT;

                    int32_t status = (ret >= 0) ? 0 : ret;
                    int32_t net_status = htobe32(status);
                    uint64_t net_idx = htobe64(out_frame_idx);
                    int64_t net_pts = htobe64(out_pts_ms);
                    uint32_t net_json_len = htobe32(json_len);

                    memcpy(resp_buf.data() + 5, &net_status, 4);
                    memcpy(resp_buf.data() + 9, &net_idx, 8);
                    memcpy(resp_buf.data() + 17, &net_pts, 8);
                    memcpy(resp_buf.data() + 25, &net_json_len, 4);

                    if (json_len > 0) {
                        memcpy(resp_buf.data() + 29, detect_out_buf.data(), json_len);
                    }

                    if (!write_exact(client_fd, resp_buf.data(), total_resp_len)) goto exit_loop;
                    break;
                }

                case CMD_RELEASE_ALL: {
                    int ret = ChannelManager::instance().release_all();
                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_SET_CHANNEL_MODEL: {
                    if (payload_len <= 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);
                    std::string model_id(reinterpret_cast<char*>(payload_buf.data() + 4), payload_len - 4);
                    int ret = ChannelManager::instance().set_channel_model(static_cast<int>(ch), model_id);

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_LIST_MODELS: {
                    auto manager = NpuInfer::shareInstance().get_infer_manager();
                    std::string json = "[";
                    if (manager) {
                        auto groups = manager->get_loaded_groups_info();
                        for (size_t i = 0; i < groups.size(); ++i) {
                            if (i > 0) json += ", ";
                            json += "{\"id\": \"" + groups[i].id + "\", \"name\": \"" + groups[i].name + "\", \"classes\": [";
                            for (size_t c = 0; c < groups[i].classes.size(); ++c) {
                                if (c > 0) json += ", ";
                                json += "\"" + groups[i].classes[c] + "\"";
                            }
                            json += "]}";
                        }
                    }
                    json += "]";

                    uint32_t json_len = static_cast<uint32_t>(json.size());
                    uint32_t resp_payload_len = 4 + 8 + 8 + 4 + json_len;
                    size_t total_resp_len = 5 + resp_payload_len;
                    if (resp_buf.size() < total_resp_len) {
                        resp_buf.resize(total_resp_len);
                    }
                    uint32_t net_resp_len = htobe32(resp_payload_len);
                    memcpy(resp_buf.data(), &net_resp_len, 4);
                    resp_buf[4] = RESP_DETECT_RESULT;

                    int32_t net_status = htobe32(0);
                    uint64_t net_idx = htobe64(0);
                    int64_t net_pts = htobe64(0);
                    uint32_t net_json_len = htobe32(json_len);

                    memcpy(resp_buf.data() + 5, &net_status, 4);
                    memcpy(resp_buf.data() + 9, &net_idx, 8);
                    memcpy(resp_buf.data() + 17, &net_pts, 8);
                    memcpy(resp_buf.data() + 25, &net_json_len, 4);
                    if (json_len > 0) {
                        memcpy(resp_buf.data() + 29, json.data(), json_len);
                    }
                    if (!write_exact(client_fd, resp_buf.data(), total_resp_len)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_LIST: {
                    auto dino = get_teach_model();
                    if (!dino) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "[]")) goto exit_loop;
                        break;
                    }
                    auto list = dino->list_templates();
                    std::string json = "[";
                    char tmp[512];
                    for (size_t i = 0; i < list.size(); ++i) {
                        if (i > 0) json += ", ";
                        snprintf(tmp, sizeof(tmp),
                                 "{\"index\": %zu, \"class_id\": %d, \"label\": \"%s\", \"threshold\": %.3f, \"dim\": %zu}",
                                 i, list[i].class_id, list[i].label.c_str(),
                                 list[i].threshold, list[i].embedding.size());
                        json += tmp;
                    }
                    json += "]";
                    if (!write_json_resp(client_fd, resp_buf, 0, json)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_ADD: {
                    // Payload: ch(u32 BE) + left(i32 BE) + top(i32 BE) + right(i32 BE) + bottom(i32 BE) + thresh_x1000(u32 BE) + label(utf8)
                    if (payload_len <= 24) goto err_resp;
                    uint32_t ch = 0, raw_thresh = 0;
                    int32_t left = 0, top = 0, right = 0, bottom = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    memcpy(&left, payload_buf.data() + 4, 4);
                    memcpy(&top, payload_buf.data() + 8, 4);
                    memcpy(&right, payload_buf.data() + 12, 4);
                    memcpy(&bottom, payload_buf.data() + 16, 4);
                    memcpy(&raw_thresh, payload_buf.data() + 20, 4);
                    ch = be32toh(ch);
                    left = (int32_t)be32toh((uint32_t)left);
                    top = (int32_t)be32toh((uint32_t)top);
                    right = (int32_t)be32toh((uint32_t)right);
                    bottom = (int32_t)be32toh((uint32_t)bottom);
                    raw_thresh = be32toh(raw_thresh);
                    std::string label(reinterpret_cast<char*>(payload_buf.data() + 24), payload_len - 24);
                    float thresh = raw_thresh > 0 ? ((float)raw_thresh / 1000.0f) : -1.0f;

                    int ret = -1;
                    auto dino = get_teach_model();
                    auto channel = ChannelManager::instance().get(static_cast<int>(ch));
                    if (dino && dino->is_initialized() && channel && channel->decoder()) {
                        auto frame = channel->decoder()->get_latest_frame_snapshot();
                        if (frame && (frame->dma_fd >= 0 || !frame->data.empty())) {
                            const int work_w = 640;
                            const int work_h = 640;
                            std::vector<uint8_t> work_rgb((size_t)work_w * (size_t)work_h * 3);
                            image_buffer_t work_img;
                            memset(&work_img, 0, sizeof(work_img));
                            work_img.width = work_w;
                            work_img.height = work_h;
                            work_img.width_stride = work_w;
                            work_img.height_stride = work_h;
                            work_img.format = IMAGE_FORMAT_RGB888;
                            work_img.virt_addr = work_rgb.data();
                            work_img.size = (int)work_rgb.size();
                            work_img.fd = -1;

                            letterbox_t lb;
                            memset(&lb, 0, sizeof(lb));
                            int orig_w = 0, orig_h = 0;
                            if (VpuDecoder::letterbox_frame(frame, &work_img, &lb, &orig_w, &orig_h)) {
                                std::vector<float> emb;
                                bool ok = false;
                                if (right > left && bottom > top) {
                                    int wl = (int)((float)left * lb.scale + (float)lb.x_pad);
                                    int wt = (int)((float)top * lb.scale + (float)lb.y_pad);
                                    int wr = (int)((float)right * lb.scale + (float)lb.x_pad);
                                    int wb = (int)((float)bottom * lb.scale + (float)lb.y_pad);
                                    ok = dino->extract_feature_roi(work_img, wl, wt, wr, wb, emb, false);
                                } else {
                                    DinoV2Config cfg = dino->get_config();
                                    std::vector<ExtractedRoi> rois;
                                    if (RoiExtractor::detect_foreground_rois(work_img, rois, cfg.roi_cfg) && !rois.empty()) {
                                        const auto& r = rois[0];
                                        std::vector<uint8_t> crop((size_t)dino->model_width() * (size_t)dino->model_height() * 3);
                                        if (RoiExtractor::crop_and_deskew_rgb(work_img, r, dino->model_width(), dino->model_height(), crop.data(), cfg.roi_cfg.crop_padding, cfg.roi_cfg.auto_deskew)) {
                                            image_buffer_t crop_img;
                                            memset(&crop_img, 0, sizeof(crop_img));
                                            crop_img.width = dino->model_width();
                                            crop_img.height = dino->model_height();
                                            crop_img.width_stride = dino->model_width();
                                            crop_img.height_stride = dino->model_height();
                                            crop_img.format = IMAGE_FORMAT_RGB888;
                                            crop_img.virt_addr = crop.data();
                                            crop_img.size = (int)crop.size();
                                            crop_img.fd = -1;
                                            ok = dino->extract_feature(crop_img, emb);
                                        }
                                    } else {
                                        ok = dino->extract_feature(work_img, emb);
                                    }
                                }

                                if (ok && !emb.empty()) {
                                    int cls_id = dino->add_template(label, emb, thresh);
                                    if (cls_id >= 0) {
                                        dino->save_templates();
                                        auto all_tpls = dino->list_templates();
                                        if (!all_tpls.empty()) {
                                            size_t new_idx = all_tpls.size() - 1;
                                            std::string tdir = get_thumb_dir(dino);
                                            std::string tpath = tdir + "/" + std::to_string(new_idx) + ".bmp";
                                            // 保存真正喂给模型的 224x224 裁剪缩略图
                                            if (dino->input_buf() && dino->model_width() > 0 && dino->model_height() > 0) {
                                                save_rgb_bmp_file(tdir, tpath, static_cast<const uint8_t*>(dino->input_buf()),
                                                                  dino->model_width(), dino->model_height());
                                            }
                                        }
                                        ret = cls_id;
                                    }
                                }
                            }
                        }
                    }

                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_DELETE: {
                    if (payload_len < 4) goto err_resp;
                    uint32_t idx = 0;
                    memcpy(&idx, payload_buf.data(), 4);
                    idx = be32toh(idx);
                    int ret = -1;
                    auto dino = get_teach_model();
                    if (dino && dino->remove_template(static_cast<size_t>(idx))) {
                        dino->save_templates();
                        std::string tdir = get_thumb_dir(dino);
                        std::string del_path = tdir + "/" + std::to_string(idx) + ".bmp";
                        unlink(del_path.c_str());
                        // 重命名后续缩略图保持索引对齐
                        auto remaining = dino->list_templates();
                        for (size_t i = idx; i < remaining.size(); ++i) {
                            std::string old_p = tdir + "/" + std::to_string(i + 1) + ".bmp";
                            std::string new_p = tdir + "/" + std::to_string(i) + ".bmp";
                            rename(old_p.c_str(), new_p.c_str());
                        }
                        ret = 0;
                    }
                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_CLEAR: {
                    int ret = -1;
                    auto dino = get_teach_model();
                    if (dino) {
                        auto old_tpls = dino->list_templates();
                        std::string tdir = get_thumb_dir(dino);
                        for (size_t i = 0; i < old_tpls.size(); ++i) {
                            unlink((tdir + "/" + std::to_string(i) + ".bmp").c_str());
                        }
                        dino->clear_templates();
                        dino->save_templates();
                        ret = 0;
                    }
                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_SET_CONFIG: {
                    // Payload: roi_enabled(u8) + auto_deskew(u8) + bg_diff_thresh(u16 BE) + min_area(u32 BE) + sim_thresh_x1000(u32 BE)
                    if (payload_len < 12) goto err_resp;
                    uint8_t roi_enabled = payload_buf[0];
                    uint8_t auto_deskew = payload_buf[1];
                    uint16_t bg_diff = 0;
                    uint32_t min_area = 0, sim_x1000 = 0;
                    memcpy(&bg_diff, payload_buf.data() + 2, 2);
                    memcpy(&min_area, payload_buf.data() + 4, 4);
                    memcpy(&sim_x1000, payload_buf.data() + 8, 4);
                    bg_diff = be16toh(bg_diff);
                    min_area = be32toh(min_area);
                    sim_x1000 = be32toh(sim_x1000);

                    int ret = -1;
                    auto dino = get_teach_model();
                    if (dino) {
                        DinoV2Config cfg = dino->get_config();
                        cfg.roi_extract_enabled = (roi_enabled != 0);
                        cfg.roi_cfg.auto_deskew = (auto_deskew != 0);
                        if (bg_diff > 0) cfg.roi_cfg.bg_diff_thresh = (int)bg_diff;
                        if (min_area > 0) cfg.roi_cfg.min_area = (int)min_area;
                        if (sim_x1000 > 0 && sim_x1000 <= 1000) cfg.sim_threshold = (float)sim_x1000 / 1000.0f;
                        dino->set_config(cfg);
                        ret = 0;
                    }
                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_RELOAD: {
                    int ret = -1;
                    auto dino = get_teach_model();
                    if (dino && dino->load_templates()) {
                        ret = 0;
                    }
                    uint8_t resp[9];
                    uint32_t resp_len = htobe32(4);
                    int32_t status_val = htobe32(ret);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_STATUS;
                    memcpy(resp + 5, &status_val, 4);
                    if (!write_exact(client_fd, resp, 9)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_SNAPSHOT: {
                    // Payload: ch(u32 BE) -> returns JSON with width, height, rois[], image_b64 (BMP 480x480 letterbox cropped to valid area or 480x270)
                    if (payload_len < 4) goto err_resp;
                    uint32_t ch = 0;
                    memcpy(&ch, payload_buf.data(), 4);
                    ch = be32toh(ch);

                    auto dino = get_teach_model();
                    auto channel = ChannelManager::instance().get(static_cast<int>(ch));
                    if (!channel || !channel->decoder()) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "{\"error\":\"channel_not_found\"}")) goto exit_loop;
                        break;
                    }
                    auto frame = channel->decoder()->get_latest_frame_snapshot();
                    if (!frame || (frame->dma_fd < 0 && frame->data.empty())) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "{\"error\":\"no_frame\"}")) goto exit_loop;
                        break;
                    }

                    const int work_w = 640;
                    const int work_h = 640;
                    std::vector<uint8_t> work_rgb((size_t)work_w * (size_t)work_h * 3);
                    image_buffer_t work_img;
                    memset(&work_img, 0, sizeof(work_img));
                    work_img.width = work_w;
                    work_img.height = work_h;
                    work_img.width_stride = work_w;
                    work_img.height_stride = work_h;
                    work_img.format = IMAGE_FORMAT_RGB888;
                    work_img.virt_addr = work_rgb.data();
                    work_img.size = (int)work_rgb.size();
                    work_img.fd = -1;

                    letterbox_t lb;
                    memset(&lb, 0, sizeof(lb));
                    int orig_w = 0, orig_h = 0;
                    if (!VpuDecoder::letterbox_frame(frame, &work_img, &lb, &orig_w, &orig_h) || orig_w <= 0 || orig_h <= 0) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "{\"error\":\"decode_failed\"}")) goto exit_loop;
                        break;
                    }

                    std::vector<FastSamObject> fs_objs;
                    bool used_fastsam = FastSamInfer::instance().segment(work_img, fs_objs, 0.35f, 0.50f, 15) && !fs_objs.empty();

                    RoiExtractConfig rcfg;
                    if (dino) {
                        rcfg = dino->get_config().roi_cfg;
                    }
                    std::vector<ExtractedRoi> rois;
                    if (!used_fastsam) {
                        RoiExtractor::detect_foreground_rois(work_img, rois, rcfg);
                    }

                    // 按原图宽高比输出 480px 宽预览 BMP（无黑边，坐标与 orig_w/orig_h 一一对应）
                    const int disp_w = 480;
                    const int disp_h = std::max(1, (int)((float)disp_w * (float)orig_h / (float)orig_w));
                    std::vector<uint8_t> disp_rgb((size_t)disp_w * (size_t)disp_h * 3);
                    for (int dy = 0; dy < disp_h; ++dy) {
                        float sy = ((float)dy / (float)disp_h) * (float)orig_h * lb.scale + (float)lb.y_pad;
                        int iy = std::max(0, std::min(work_h - 1, (int)sy));
                        const uint8_t* srow = work_rgb.data() + (size_t)iy * (size_t)work_w * 3;
                        uint8_t* drow = disp_rgb.data() + (size_t)dy * (size_t)disp_w * 3;
                        for (int dx = 0; dx < disp_w; ++dx) {
                            float sx = ((float)dx / (float)disp_w) * (float)orig_w * lb.scale + (float)lb.x_pad;
                            int ix = std::max(0, std::min(work_w - 1, (int)sx));
                            drow[dx * 3 + 0] = srow[ix * 3 + 0];
                            drow[dx * 3 + 1] = srow[ix * 3 + 1];
                            drow[dx * 3 + 2] = srow[ix * 3 + 2];
                        }
                    }

                    auto bmp = encode_rgb888_to_bmp(disp_rgb.data(), disp_w, disp_h);
                    std::string b64 = base64_encode(bmp.data(), bmp.size());

                    const float inv_scale = (lb.scale > 1e-6f) ? (1.0f / lb.scale) : 1.0f;
                    std::string json;
                    json.reserve(b64.size() + 8192);
                    char tmp[256];
                    snprintf(tmp, sizeof(tmp), "{\"width\": %d, \"height\": %d, \"source\": \"%s\", \"rois\": [",
                             orig_w, orig_h, used_fastsam ? "fastsam" : "bgdiff");
                    json += tmp;
                    if (used_fastsam) {
                        for (size_t i = 0; i < fs_objs.size(); ++i) {
                            const auto& r = fs_objs[i];
                            int ol = std::max(0, std::min(orig_w, (int)(((float)r.left - (float)lb.x_pad) * inv_scale)));
                            int ot = std::max(0, std::min(orig_h, (int)(((float)r.top - (float)lb.y_pad) * inv_scale)));
                            int orr = std::max(0, std::min(orig_w, (int)(((float)r.right - (float)lb.x_pad) * inv_scale)));
                            int ob = std::max(0, std::min(orig_h, (int)(((float)r.bottom - (float)lb.y_pad) * inv_scale)));
                            if (i > 0) json += ", ";
                            snprintf(tmp, sizeof(tmp),
                                     "{\"box\": [%d, %d, %d, %d], \"rel_box\": [%.4f, %.4f, %.4f, %.4f], \"area\": %d, \"score\": %.3f, \"polygon\": [",
                                     ol, ot, orr, ob,
                                     (float)ol / (float)orig_w, (float)ot / (float)orig_h,
                                     (float)orr / (float)orig_w, (float)ob / (float)orig_h,
                                     r.area, r.score);
                            json += tmp;
                            for (size_t p = 0; p < r.polygon.size(); ++p) {
                                float px = std::max(0.0f, std::min(1.0f, ((r.polygon[p].first - (float)lb.x_pad) * inv_scale) / (float)orig_w));
                                float py = std::max(0.0f, std::min(1.0f, ((r.polygon[p].second - (float)lb.y_pad) * inv_scale) / (float)orig_h));
                                if (p > 0) json += ", ";
                                snprintf(tmp, sizeof(tmp), "[%.4f, %.4f]", px, py);
                                json += tmp;
                            }
                            json += "]}";
                        }
                    } else {
                        for (size_t i = 0; i < rois.size(); ++i) {
                            const auto& r = rois[i];
                            int ol = std::max(0, std::min(orig_w, (int)(((float)r.left - (float)lb.x_pad) * inv_scale)));
                            int ot = std::max(0, std::min(orig_h, (int)(((float)r.top - (float)lb.y_pad) * inv_scale)));
                            int orr = std::max(0, std::min(orig_w, (int)(((float)r.right - (float)lb.x_pad) * inv_scale)));
                            int ob = std::max(0, std::min(orig_h, (int)(((float)r.bottom - (float)lb.y_pad) * inv_scale)));
                            if (i > 0) json += ", ";
                            snprintf(tmp, sizeof(tmp),
                                     "{\"box\": [%d, %d, %d, %d], \"rel_box\": [%.4f, %.4f, %.4f, %.4f], \"area\": %d}",
                                     ol, ot, orr, ob,
                                     (float)ol / (float)orig_w, (float)ot / (float)orig_h,
                                     (float)orr / (float)orig_w, (float)ob / (float)orig_h,
                                     r.area);
                            json += tmp;
                        }
                    }
                    json += "], \"image_b64\": \"";
                    json += b64;
                    json += "\"}";
                    if (!write_json_resp(client_fd, resp_buf, 0, json)) goto exit_loop;
                    break;
                }

                case CMD_TEACH_GET_THUMB: {
                    if (payload_len < 4) goto err_resp;
                    uint32_t idx = 0;
                    memcpy(&idx, payload_buf.data(), 4);
                    idx = be32toh(idx);
                    auto dino = get_teach_model();
                    std::string tpath = get_thumb_dir(dino) + "/" + std::to_string(idx) + ".bmp";
                    FILE* fp = fopen(tpath.c_str(), "rb");
                    if (!fp) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "")) goto exit_loop;
                        break;
                    }
                    fseek(fp, 0, SEEK_END);
                    long sz = ftell(fp);
                    fseek(fp, 0, SEEK_SET);
                    if (sz <= 0 || sz > 2 * 1024 * 1024) {
                        fclose(fp);
                        if (!write_json_resp(client_fd, resp_buf, -1, "")) goto exit_loop;
                        break;
                    }
                    std::vector<uint8_t> raw((size_t)sz);
                    size_t nread = fread(raw.data(), 1, (size_t)sz, fp);
                    fclose(fp);
                    if (nread != (size_t)sz) {
                        if (!write_json_resp(client_fd, resp_buf, -1, "")) goto exit_loop;
                        break;
                    }
                    std::string b64 = base64_encode(raw.data(), raw.size());
                    if (!write_json_resp(client_fd, resp_buf, 0, b64)) goto exit_loop;
                    break;
                }

                default:
                err_resp: {
                    uint8_t resp[5];
                    uint32_t resp_len = htobe32(0);
                    memcpy(resp, &resp_len, 4);
                    resp[4] = RESP_ERROR;
                    if (!write_exact(client_fd, resp, 5)) goto exit_loop;
                    break;
                }
            }
        }

    exit_loop:
        ;
    } catch (const std::exception& e) {
        fprintf(stderr, "客户端处理异常: %s\n", e.what());
    } catch (...) {
        fprintf(stderr, "客户端处理未知异常\n");
    }
}

int run_detector(const char* socket_name) {
    if (!socket_name || socket_name[0] == '\0') {
        socket_name = DEFAULT_SOCKET_NAME;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = sig_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGINT, &sa, nullptr);
    sigaction(SIGTERM, &sa, nullptr);
    signal(SIGPIPE, SIG_IGN);

    Engine::instance().init();

    int server_fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (server_fd < 0) {
        perror("socket 创建失败");
        Engine::instance().deinit();
        return 1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    addr.sun_path[0] = '\0';
    size_t name_len = strlen(socket_name);
    if (name_len > sizeof(addr.sun_path) - 2) {
        name_len = sizeof(addr.sun_path) - 2;
    }
    memcpy(addr.sun_path + 1, socket_name, name_len);

    socklen_t addr_len = offsetof(struct sockaddr_un, sun_path) + 1 + name_len;

    if (bind(server_fd, reinterpret_cast<struct sockaddr*>(&addr), addr_len) < 0) {
        perror("bind 抽象命名空间失败");
        close(server_fd);
        Engine::instance().deinit();
        return 1;
    }

    if (listen(server_fd, 256) < 0) {
        perror("listen 失败");
        close(server_fd);
        Engine::instance().deinit();
        return 1;
    }

    while (g_running) {
        int client_fd = accept(server_fd, nullptr, nullptr);
        if (client_fd < 0) {
            if (!g_running || errno == EINTR) break;
            continue;
        }
        try {
            std::thread(handle_client, client_fd).detach();
        } catch (const std::exception& e) {
            fprintf(stderr, "创建客户端工作线程失败: %s\n", e.what());
            close(client_fd);
        } catch (...) {
            fprintf(stderr, "创建客户端工作线程发生未知错误\n");
            close(client_fd);
        }
    }

    printf("\n正在退出，释放硬件资源...\n");
    shutdown(server_fd, SHUT_RDWR);
    close(server_fd);
    shutdown_all_clients();
    int wait_count = 0;
    while (g_active_clients.load() > 0 && wait_count++ < 100) {
        usleep(50000);
    }
    Engine::instance().deinit();
    printf("退出完成。\n");
    return 0;
}
