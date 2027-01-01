import { drawDetections, renderDetectionList, clientToRelCoords, isDetectionInZone, isDetectionTargetMatched } from "./ui_render";

function showGlobalToast(msg, type = "info") {
  const toast = document.getElementById("global-feedback-toast") || document.getElementById("stream-config-feedback");
  if (!toast) return;

  const baseClasses =
    "fixed top-6 left-1/2 -translate-x-1/2 z-50 px-5 py-2.5 rounded-xl shadow-lg border text-xs font-semibold tracking-wide transition-all pointer-events-none ";
  const styleClasses =
    type === "success"
      ? "bg-white text-emerald-700 border-emerald-200 shadow-emerald-500/10"
      : type === "error"
      ? "bg-white text-red-700 border-red-200 shadow-red-500/10"
      : "bg-white text-blue-700 border-blue-200 shadow-blue-500/10";

  toast.className = baseClasses + styleClasses;
  toast.textContent = msg;
  toast.classList.remove("hidden");

  if (window._globalToastTimer) clearTimeout(window._globalToastTimer);
  window._globalToastTimer = setTimeout(() => {
    toast.classList.add("hidden");
  }, 2000);
}

window.switchOrOpenTab = function (url, targetName) {
  try {
    const existing = window.open("", targetName);
    if (existing && existing.location && existing.location.pathname && existing.location.pathname !== "blank") {
      existing.focus();
      return false;
    } else if (existing) {
      existing.location.href = url;
      existing.focus();
      return false;
    }
  } catch (e) {}
  return true;
};

const STORAGE_KEY_CONNECTED = "web_stream_connected_state_map";

export function getStreamConnectedState(streamId) {
  try {
    const raw = localStorage.getItem(STORAGE_KEY_CONNECTED);
    if (!raw) return false;
    const map = JSON.parse(raw);
    return !!map[streamId];
  } catch (e) {
    return false;
  }
}

export function setStreamConnectedState(streamId, isConnected) {
  try {
    const raw = localStorage.getItem(STORAGE_KEY_CONNECTED);
    const map = raw ? JSON.parse(raw) : {};
    if (isConnected) {
      map[streamId] = true;
    } else {
      delete map[streamId];
    }
    localStorage.setItem(STORAGE_KEY_CONNECTED, JSON.stringify(map));
  } catch (e) {}
}

export class Player {
  constructor({
    streamId,
    url,
    videoEl,
    canvasEl,
    connectBtnEl,
    statusEl,
    countEl,
    rateEl,
    zoneConfig = null,
    iceServers = [],
  }) {
    this.streamId = streamId;
    this.url = url || "";
    this.iceServers = iceServers || [];

    this.videoEl = null;
    this.canvasEl = null;
    this.listEl = null;
    this.statusEl = null;
    this.countEl = null;
    this.rateEl = null;
    this.connectBtnEl = null;

    this._enabled = true;
    if (typeof zoneConfig === "string") {
      try {
        this._zoneConfig = JSON.parse(zoneConfig);
      } catch (e) {
        this._zoneConfig = zoneConfig;
      }
    } else {
      this._zoneConfig = zoneConfig || null;
    }
    this.hasUnsavedChanges = false;
    this.drawingState = { active: false, mode: null, isDragging: false, p1: null, p2: null };

    this.pc = null;
    this.dc = null;
    this.msgCount = 0;
    this.currentFps = 0;
    this.detectionQueue = [];
    this.renderLoopRunning = false;
    this.isConnected = false;
    this.manualDisconnect = false;
    this.reconnectTimer = null;
    this.lastFrameIdx = null;
    this.lastDataChannelRecvTime = 0;

    this.mediaStream = null;
    this.rateInterval = null;

    this._cardEl = null;
    this._onGlobalMouseMove = null;
    this._onGlobalMouseUp = null;
    this._onGlobalKeyDown = null;
    this.onConnectionChange = null;

    this.bindElements({ videoEl, canvasEl, connectBtnEl, statusEl, countEl, rateEl });
    this.setStatus("未连接", false);
  }

  get enabled() {
    return this._enabled !== false;
  }

  set enabled(val) {
    const boolVal = !!val;
    const changed = this._enabled !== boolVal;
    this._enabled = boolVal;
    if (changed && !this.isDetectionActive) {
      this.clearDetections();
    }
  }

  get isDetectionActive() {
    return this.isConnected === true && this.enabled === true;
  }

  setConnectionState(connected, statusText = null) {
    const changed = this.isConnected !== connected;
    this.isConnected = connected;
    setStreamConnectedState(this.streamId, connected);
    if (statusText) {
      this.setStatus(statusText, connected);
    }
    if (changed) {
      if (!this.isDetectionActive) {
        this.clearDetections();
      }
      if (typeof this.onConnectionChange === "function") {
        this.onConnectionChange(connected);
      }
    }
  }

  get zoneConfig() {
    if (typeof this._zoneConfig === "string") {
      try {
        this._zoneConfig = JSON.parse(this._zoneConfig);
      } catch (e) {}
    }
    if (this._zoneConfig && typeof this._zoneConfig === "object" && this.enabled !== undefined) {
      this._zoneConfig.enabled = this.enabled;
    }
    return this._zoneConfig;
  }

  get targetClasses() {
    const cfg = this.zoneConfig;
    if (cfg && Array.isArray(cfg.target_classes)) {
      return cfg.target_classes;
    }
    if (this._cardEl && this._cardEl.dataset.selectedClasses) {
      try {
        const parsed = JSON.parse(this._cardEl.dataset.selectedClasses);
        if (Array.isArray(parsed)) return parsed;
      } catch (e) {}
    }
    const grid = document.getElementById("stream-cards-grid");
    if (grid && grid.dataset.selectedClasses) {
      try {
        const parsed = JSON.parse(grid.dataset.selectedClasses);
        if (Array.isArray(parsed)) return parsed;
      } catch (e) {}
    }
    return null;
  }

  set zoneConfig(cfg) {
    if (typeof cfg === "string") {
      try {
        this._zoneConfig = JSON.parse(cfg);
      } catch (e) {
        this._zoneConfig = cfg;
      }
    } else {
      this._zoneConfig = cfg;
    }
    if (!this.renderLoopRunning) {
      this.renderOverlay();
    }
  }

  bindElements({ videoEl, canvasEl, connectBtnEl, statusEl, countEl, rateEl }) {
    this.videoEl = videoEl;
    this.canvasEl = canvasEl;
    this.connectBtnEl = connectBtnEl;
    this.statusEl = statusEl;
    this.countEl = countEl;
    this.rateEl = rateEl;

    const cardEl = this.videoEl?.closest(".stream-card") || this.canvasEl?.closest(".stream-card");
    this._cardEl = cardEl;
    if (cardEl && cardEl.dataset.enabled !== undefined) {
      this.enabled = cardEl.dataset.enabled !== "false";
    }
    this.listEl = cardEl?.querySelector(`#det-list-${this.streamId}`) || null;

    if (this.videoEl) {
      this.videoEl.muted = true;
      this.videoEl.autoplay = true;
      this.videoEl.playsInline = true;
      this.videoEl.setAttribute("autoplay", "");
      this.videoEl.setAttribute("muted", "");
      this.videoEl.setAttribute("playsinline", "");
      if (this.mediaStream) {
        this.videoEl.srcObject = this.mediaStream;
        if (this.isConnected) {
          this.videoEl.play().catch(() => {});
        }
      }
    }

    this.setStatus(this.isConnected ? "已连接" : "未连接", this.isConnected);

    if (this.connectBtnEl) {
      this.connectBtnEl.onclick = () => {
        const inputVal = cardEl?.querySelector(`#url-input-${this.streamId}`)?.value?.trim();
        if (inputVal) {
          this.url = this.resolveUrl(inputVal);
        }
        this.toggleConnect();
      };
    }

    const fsBtn = cardEl?.querySelector(`#btn-fs-${this.streamId}`);
    const videoWrap = cardEl?.querySelector(`#video-wrap-${this.streamId}`);
    if (fsBtn && videoWrap) {
      fsBtn.onclick = () => {
        if (videoWrap.requestFullscreen) videoWrap.requestFullscreen();
      };
    }

    this.bindCalibrationEvents(cardEl);

    if (!this._zoneConfig && cardEl?.dataset.zoneConfig) {
      try {
        const localCfg = JSON.parse(cardEl.dataset.zoneConfig);
        if (localCfg) this._zoneConfig = localCfg;
      } catch (e) {}
    }

    if (!this._zoneConfig) {
      fetch(`/api/zone/${this.streamId}`)
        .then((res) => (res.ok ? res.json() : null))
        .then((data) => {
          if (data && data.config) {
            this.zoneConfig = data.config;
          }
        })
        .catch(() => {});
    }

    if (this.isConnected && this.mediaStream && this.videoEl) {
      if (this.videoEl.srcObject !== this.mediaStream) {
        this.videoEl.srcObject = this.mediaStream;
      }
      this.videoEl.muted = true;
      this.videoEl.autoplay = true;
      this.videoEl.playsInline = true;
      this.videoEl.play().catch(() => {});
      this.renderLoopRunning = false;
      this.startSyncRenderer();
    }
  }

  unbindElements() {
    this.renderLoopRunning = false;
    this.unbindCalibrationEvents();
    if (this.videoEl) {
      this.videoEl.srcObject = null;
      this.videoEl = null;
    }
    if (this.canvasEl) {
      const ctx = this.canvasEl.getContext("2d");
      if (ctx) ctx.clearRect(0, 0, this.canvasEl.width, this.canvasEl.height);
      this.canvasEl = null;
    }
    this.connectBtnEl = null;
    this.statusEl = null;
    this.countEl = null;
    this.rateEl = null;
    this.listEl = null;
    this._cardEl = null;
  }

  updateUrl(newUrl) {
    if (newUrl && this.url !== newUrl) {
      this.url = newUrl;
      if (this.isConnected) {
        this.connect();
      }
    }
  }

  resolveUrl(inputVal) {
    if (!inputVal) return this.url;
    if (inputVal.startsWith("http://") || inputVal.startsWith("https://")) {
      return inputVal;
    }
    let base = "";
    const grid = document.getElementById("stream-cards-grid");
    if (grid && grid.getAttribute("data-gateway-url")) {
      base = grid.getAttribute("data-gateway-url").trim().replace(/\/+$/, "");
    }
    if (!base && typeof window !== "undefined") {
      base = `http://${window.location.hostname}:8181`;
    }
    return base ? `${base}/api/webrtc/${inputVal}` : inputVal;
  }

  initRateTimer() {
    if (this.rateInterval) clearInterval(this.rateInterval);
    let lastFramesDecoded = 0;
    let lastTimestamp = 0;

    this.rateInterval = setInterval(async () => {
      let fps = 0;
      if (this.pc && this.isConnected) {
        try {
          const stats = await this.pc.getStats();
          for (const report of stats.values()) {
            if (report.type === "inbound-rtp" && report.kind === "video") {
              const currentFrames = report.framesDecoded || 0;
              const currentTime = report.timestamp || 0;
              if (lastTimestamp > 0 && currentTime > lastTimestamp) {
                const deltaFrames = currentFrames - lastFramesDecoded;
                const deltaTimeSec = (currentTime - lastTimestamp) / 1000;
                if (deltaTimeSec > 0 && deltaFrames >= 0) {
                  fps = Math.round(deltaFrames / deltaTimeSec);
                }
              }
              lastFramesDecoded = currentFrames;
              lastTimestamp = currentTime;
              break;
            }
          }
        } catch (e) {}
      } else {
        lastFramesDecoded = 0;
        lastTimestamp = 0;
      }

      this.currentFps = fps;
      if (this.rateEl) {
        this.rateEl.textContent = this.currentFps;
      }
      this.msgCount = 0;
    }, 1000);
  }

  setStatus(text, isOk) {
    if (this.statusEl) {
      this.statusEl.textContent = text;
      this.statusEl.className =
        "rounded-full px-2 py-0.5 font-medium transition-colors whitespace-nowrap " +
        (isOk ? "bg-green-100 text-green-700" : "bg-zinc-200 text-zinc-700");
    }

    if (this.connectBtnEl) {
      if (isOk) {
        this.connectBtnEl.textContent = "断开";
        this.connectBtnEl.className =
          "rounded bg-red-600 px-2.5 py-0.5 text-xs font-semibold text-white hover:bg-red-700 transition-colors cursor-pointer shadow-sm whitespace-nowrap";
      } else {
        this.connectBtnEl.textContent = "连接";
        this.connectBtnEl.className =
          "rounded bg-blue-600 px-2.5 py-0.5 text-xs font-semibold text-white hover:bg-blue-700 transition-colors cursor-pointer shadow-sm whitespace-nowrap";
      }
    }
  }

  waitIceComplete(conn) {
    return new Promise((resolve) => {
      if (conn.iceGatheringState === "complete") return resolve();
      const timer = setTimeout(resolve, 1200);
      conn.addEventListener("icegatheringstatechange", () => {
        if (conn.iceGatheringState === "complete") {
          clearTimeout(timer);
          resolve();
        }
      });
    });
  }

  getBestMatchingDetection(metadata = null) {
    if (!this.detectionQueue || this.detectionQueue.length === 0) return null;
    const now = performance.now();

    // 1. 通过相对时钟偏移量 (ptsOffsetMs) 将 msg.pts_ms 与浏览器 metadata.mediaTime 对齐
    if (metadata && typeof metadata.mediaTime === "number" && metadata.mediaTime > 0) {
      const targetPtsMs = metadata.mediaTime * 1000;
      const latestMsg = this.detectionQueue[this.detectionQueue.length - 1];
      if (latestMsg && latestMsg.pts_ms !== undefined && latestMsg.pts_ms !== null && latestMsg.pts_ms > 0) {
        if (this.ptsOffsetMs === null || this.ptsOffsetMs === undefined) {
          this.ptsOffsetMs = latestMsg.pts_ms - targetPtsMs;
        } else {
          const drift = Math.abs((latestMsg.pts_ms - targetPtsMs) - this.ptsOffsetMs);
          // 视频循环或流重连导致时间戳跳变时自动重新对齐基准
          if (drift > 2000) {
            this.ptsOffsetMs = latestMsg.pts_ms - targetPtsMs;
            this.detectionQueue = [latestMsg];
          }
        }

        const expectedPtsMs = targetPtsMs + this.ptsOffsetMs;
        let closestMsg = null;
        let minDiff = Infinity;

        for (let i = this.detectionQueue.length - 1; i >= 0; i--) {
          const msg = this.detectionQueue[i];
          if (msg.pts_ms !== undefined && msg.pts_ms !== null && msg.pts_ms > 0) {
            const diff = Math.abs(msg.pts_ms - expectedPtsMs);
            if (diff < minDiff) {
              minDiff = diff;
              closestMsg = msg;
            }
          }
        }
        if (closestMsg && minDiff < 220) {
          return closestMsg;
        }
      }
    }

    // 2. 回退：仅使用最近 350ms 内的新鲜检测结果，避免过期旧框滞后漂移
    for (let i = this.detectionQueue.length - 1; i >= 0; i--) {
      const msg = this.detectionQueue[i];
      if ((now - (msg.localRecvTime || 0)) <= 350) {
        return msg;
      }
    }

    return null;
  }

  renderOverlay(metadata = null) {
    if (!this.canvasEl) return;
    this.lastRenderTime = performance.now();
    try {
      if (this.isConnected && this.isDetectionActive && this.detectionQueue.length > 0) {
        const bestMsg = this.getBestMatchingDetection(metadata);
        if (bestMsg) {
          const detections = bestMsg.detections || [];
          drawDetections(
            this.canvasEl,
            this.videoEl,
            detections,
            bestMsg.frame_width || 1920,
            bestMsg.frame_height || 1080,
            this.zoneConfig,
            this.drawingState,
            this.isConnected,
            this.isDetectionActive
          );
          return;
        }
      }
      drawDetections(
        this.canvasEl,
        this.videoEl,
        [],
        1920,
        1080,
        this.zoneConfig,
        this.drawingState,
        this.isConnected,
        this.isDetectionActive
      );
    } catch (err) {}
  }

  startSyncRenderer() {
    if (!this.videoEl || this.renderLoopRunning) return;
    this.renderLoopRunning = true;

    const renderLoop = (now, metadata) => {
      if (!this.renderLoopRunning || !this.videoEl) {
        this.renderLoopRunning = false;
        return;
      }

      try {
        this.renderOverlay(metadata);
      } catch (err) {
      } finally {
        if (this.renderLoopRunning && this.videoEl) {
          if (this.videoEl.requestVideoFrameCallback) {
            this.videoEl.requestVideoFrameCallback(renderLoop);
          } else {
            requestAnimationFrame(renderLoop);
          }
        } else {
          this.renderLoopRunning = false;
        }
      }
    };

    if (this.videoEl.requestVideoFrameCallback) {
      this.videoEl.requestVideoFrameCallback(renderLoop);
    } else {
      requestAnimationFrame(renderLoop);
    }
  }

  wakeUp() {
    if (!this.isConnected) return;
    if (this.mediaStream && this.videoEl && this.videoEl.srcObject !== this.mediaStream) {
      this.videoEl.srcObject = this.mediaStream;
    }
    if (this.videoEl) {
      this.videoEl.muted = true;
      if (this.videoEl.paused) {
        this.videoEl.play().catch(() => {});
      }
    }
    try {
      this.renderOverlay();
    } catch (e) {}
    this.renderLoopRunning = false;
    this.startSyncRenderer();
    this.setStatus("已连接", true);
  }

  handleDataChannelMessage(ev) {
    this.msgCount++;
    const now = performance.now();
    const timeSinceLastRecv = now - (this.lastDataChannelRecvTime || 0);
    this.lastDataChannelRecvTime = now;
    try {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.streamId && msg.id !== this.streamId) {
        return;
      }
      if (msg.type === "heartbeat" || msg.type === "ping") {
        return;
      }

      if (msg.zone_config && !this.drawingState.active && !this.hasUnsavedChanges) {
        this.zoneConfig = msg.zone_config;
      }

      if (!this.isDetectionActive) {
        this.detectionQueue = [];
        if (this.countEl && this.countEl.textContent !== "0") {
          this.countEl.textContent = "0";
        }
        if (this.listEl) {
          renderDetectionList(this.listEl, []);
        }
        return;
      }

      if (!Array.isArray(msg.detections)) {
        return;
      }

      if (msg.frame_idx !== undefined && msg.frame_idx !== null) {
        if (this.lastFrameIdx !== null && msg.frame_idx < this.lastFrameIdx) {
          if (this.lastFrameIdx - msg.frame_idx > 10 || timeSinceLastRecv > 500) {
            this.lastFrameIdx = msg.frame_idx;
          } else {
            return;
          }
        } else {
          this.lastFrameIdx = msg.frame_idx;
        }
      }

      msg.localRecvTime = performance.now();
      this.detectionQueue.push(msg);
      if (this.detectionQueue.length > 30) {
        this.detectionQueue.shift();
      }

      const activeZone = this.zoneConfig;
      let currentTriggerBox = null;
      if (this.drawingState.active && this.drawingState.isDragging && this.drawingState.p1 && this.drawingState.p2) {
        const p1 = this.drawingState.p1;
        const p2 = this.drawingState.p2;
        currentTriggerBox = [
          Math.min(p1[0], p2[0]),
          Math.min(p1[1], p2[1]),
          Math.max(p1[0], p2[0]),
          Math.max(p1[1], p2[1]),
        ];
      }
      const frameW = msg.frame_width || (this.videoEl && this.videoEl.videoWidth) || 1920;
      const frameH = msg.frame_height || (this.videoEl && this.videoEl.videoHeight) || 1080;
      const targetClasses = this.targetClasses;
      const validDetections = msg.detections.filter((d) => {
        let rx1 = null, ry1 = null, rx2 = null, ry2 = null;
        if (d.rel_box && Array.isArray(d.rel_box) && d.rel_box.length >= 4) {
          [rx1, ry1, rx2, ry2] = d.rel_box;
        } else if (d.box && Array.isArray(d.box) && d.box.length >= 4) {
          const [x1, y1, x2, y2] = d.box;
          if (x1 <= 1.0 && y1 <= 1.0 && x2 <= 1.0 && y2 <= 1.0 && (x2 > 0 || y2 > 0)) {
            rx1 = x1;
            ry1 = y1;
            rx2 = x2;
            ry2 = y2;
          } else {
            rx1 = frameW > 0 ? x1 / frameW : 0;
            ry1 = frameH > 0 ? y1 / frameH : 0;
            rx2 = frameW > 0 ? x2 / frameW : 0;
            ry2 = frameH > 0 ? y2 / frameH : 0;
          }
        }
        return (
          isDetectionInZone(d, activeZone, currentTriggerBox, rx1, ry1, rx2, ry2) &&
          isDetectionTargetMatched(d, targetClasses)
        );
      });

      if (this.listEl) {
        renderDetectionList(this.listEl, validDetections);
      }
      if (this.countEl) {
        this.countEl.textContent = validDetections.length;
      }

      if (!this.renderLoopRunning || (now - (this.lastRenderTime || 0)) > 100) {
        this.renderOverlay();
      }
    } catch (e) {}
  }

  bindDataChannel(dc) {
    if (!dc) return;
    this.dc = dc;
    dc.onmessage = (ev) => this.handleDataChannelMessage(ev);
    dc.onerror = () => {};
    dc.onclose = () => {
      if (this.isConnected && !this.manualDisconnect) {
        setTimeout(() => this.connect(), 1000);
      }
    };
  }

  async connect() {
    setStreamConnectedState(this.streamId, true);
    let targetUrl = this.url ? this.url.trim() : "";
    if (!targetUrl || targetUrl.startsWith("/api/webrtc/")) {
      const streamPath = targetUrl.startsWith("/api/webrtc/") ? targetUrl : `/api/webrtc/${this.streamId}`;
      let base = "";
      const grid = document.getElementById("stream-cards-grid");
      if (grid && grid.getAttribute("data-gateway-url")) {
        base = grid.getAttribute("data-gateway-url").trim().replace(/\/+$/, "");
      }
      if (!base && typeof window !== "undefined") {
        base = `http://${window.location.hostname}:8181`;
      }
      targetUrl = `${base}${streamPath}`;
    } else if (!targetUrl.startsWith("http://") && !targetUrl.startsWith("https://")) {
      targetUrl = "http://" + targetUrl;
    }

    this.disconnect(false);
    this.manualDisconnect = false;
    this.setStatus("连接中…", false);
    this.lastDataChannelRecvTime = performance.now();
    this.lastFrameIdx = null;
    this.initRateTimer();

    try {
      this.pc = new RTCPeerConnection({
        iceServers: this.iceServers,
      });

      this.pc.addTransceiver("video", { direction: "recvonly" });

      this.pc.ontrack = (e) => {
        this.mediaStream = e.streams[0];
        if (this.videoEl) {
          if (this.videoEl.srcObject !== e.streams[0]) {
            this.videoEl.srcObject = e.streams[0];
          }
          this.videoEl.muted = true;
          this.videoEl.autoplay = true;
          this.videoEl.playsInline = true;
          this.videoEl.play().catch(() => {});
          this.startSyncRenderer();
        }
        this.setConnectionState(true, "已连接");
      };

      const dc = this.pc.createDataChannel("detection", {
        ordered: false,
      });
      this.bindDataChannel(dc);

      this.pc.ondatachannel = (e) => {
        this.bindDataChannel(e.channel);
      };

      this.pc.onconnectionstatechange = () => {
        const st = this.pc.connectionState;
        if (st === "connected") {
          this.setConnectionState(true, "已连接");
        } else if (st === "disconnected" || st === "failed") {
          this.setConnectionState(false, "连接断开");
          this.renderLoopRunning = false;
          if (!this.manualDisconnect && !this.reconnectTimer) {
            this.reconnectTimer = setTimeout(() => {
              this.reconnectTimer = null;
              if (!this.isConnected && !this.manualDisconnect) {
                this.connect();
              }
            }, 3000);
          }
        } else if (st === "closed") {
          this.setConnectionState(false, "已断开");
          this.renderLoopRunning = false;
        }
      };

      const offer = await this.pc.createOffer();
      await this.pc.setLocalDescription(offer);
      await this.waitIceComplete(this.pc);

      const controller = new AbortController();
      const timeoutId = setTimeout(() => controller.abort(), 4000);

      const res = await fetch(targetUrl, {
        method: "POST",
        body: this.pc.localDescription.sdp,
        signal: controller.signal,
      }).catch((err) => {
        if (err.name === "AbortError") {
          throw new Error("信令响应超时 (4s): " + targetUrl);
        }
        throw new Error("连接失败: " + err.message);
      });
      clearTimeout(timeoutId);

      if (!res.ok) {
        const errText = await res.text();
        throw new Error("信令拒绝 (" + res.status + "): " + errText);
      }

      const answerSdp = await res.text();
      await this.pc.setRemoteDescription({ type: "answer", sdp: answerSdp });
      this.setConnectionState(true, "已连接");
    } catch (err) {
      this.setConnectionState(false, "连接失败");
      console.error(`[player:${this.streamId}] 连接异常:`, err);
      if (!this.manualDisconnect && !this.reconnectTimer) {
        this.reconnectTimer = setTimeout(() => {
          this.reconnectTimer = null;
          if (!this.isConnected && !this.manualDisconnect) {
            this.connect();
          }
        }, 5000);
      }
    }
  }

  disconnect(isManual = true) {
    if (isManual) {
      this.manualDisconnect = true;
    }
    if (this.rateInterval) {
      clearInterval(this.rateInterval);
      this.rateInterval = null;
    }
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    this.renderLoopRunning = false;
    this.detectionQueue = [];
    this.lastFrameIdx = null;

    if (this.dc) {
      try {
        this.dc.close();
      } catch (e) {}
      this.dc = null;
    }
    if (this.pc) {
      try {
        this.pc.close();
      } catch (e) {}
      this.pc = null;
    }
    if (this.videoEl) {
      this.videoEl.srcObject = null;
    }
    if (this.canvasEl) {
      const ctx = this.canvasEl.getContext("2d");
      if (ctx) ctx.clearRect(0, 0, this.canvasEl.width, this.canvasEl.height);
    }
    if (this.listEl) {
      this.listEl.innerHTML = '<li class="text-zinc-400">未连接</li>';
    }
    if (this.countEl) {
      this.countEl.textContent = "0";
    }
    if (this.rateEl) {
      this.rateEl.textContent = "0";
    }
    this.mediaStream = null;
    this.currentFps = 0;
    this.setConnectionState(false, "未连接");
  }

  clearDetections() {
    this.detectionQueue = [];
    if (this.listEl) {
      this.listEl.innerHTML = '<li class="text-zinc-400">' + (this.isConnected ? '检测未启用' : '未连接') + '</li>';
    }
    if (this.countEl) {
      this.countEl.textContent = "0";
    }
    if (this.canvasEl) {
      this.renderOverlay();
    }
  }

  toggleConnect() {
    if (this.isConnected) {
      this.disconnect(true);
    } else {
      this.connect();
    }
  }

  destroy() {
    if (window._players) {
      window._players.delete(this.streamId);
    }
    if (this.rateInterval) {
      clearInterval(this.rateInterval);
      this.rateInterval = null;
    }
    this.unbindElements();
    this.disconnect();
  }

  bindCalibrationEvents(cardEl) {
    this.unbindCalibrationEvents();
    if (!cardEl) return;

    const btnDrawRoi = cardEl.querySelector(`#btn-draw-roi-${this.streamId}`);
    const btnResetZone = cardEl.querySelector(`#btn-reset-zone-${this.streamId}`);
    const btnSaveZone = cardEl.querySelector(`#btn-save-zone-${this.streamId}`);

    if (btnDrawRoi) {
      btnDrawRoi.onclick = () => {
        if (this.drawingState.active) {
          this.cancelDrawing();
        } else {
          this.startDrawing("roi");
        }
      };
    }

    if (btnResetZone) {
      btnResetZone.onclick = () => this.resetZoneToDefault();
    }

    if (btnSaveZone) {
      btnSaveZone.onclick = () => this.saveZoneConfig();
    }

    if (this.canvasEl) {
      this._onGlobalMouseMove = (e) => {
        if (!this.drawingState.active || !this.drawingState.isDragging || !this.videoEl || !this.canvasEl) return;
        e.preventDefault();
        const pt = clientToRelCoords(this.videoEl, this.canvasEl, e.clientX, e.clientY);
        this.drawingState.p2 = pt;
        this.renderOverlay();
      };

      this._onGlobalMouseUp = (e) => {
        if (!this.drawingState.active || !this.drawingState.isDragging || !this.videoEl || !this.canvasEl) return;
        this.drawingState.isDragging = false;
        const pt = clientToRelCoords(this.videoEl, this.canvasEl, e.clientX, e.clientY);
        this.drawingState.p2 = pt;

        const p1 = this.drawingState.p1;
        const p2 = this.drawingState.p2;

        if (p1 && p2) {
          const dx = Math.abs(p2[0] - p1[0]);
          const dy = Math.abs(p2[1] - p1[1]);

          if (dx >= 0.02 && dy >= 0.02) {
            const x1 = Math.min(p1[0], p2[0]);
            const y1 = Math.min(p1[1], p2[1]);
            const x2 = Math.max(p1[0], p2[0]);
            const y2 = Math.max(p1[1], p2[1]);
            const boxRect = [x1, y1, x2, y2];

            if (!this.zoneConfig) {
              this._zoneConfig = {
                enabled: true,
                target_classes: [],
              };
            }

            this.zoneConfig.trigger_box = boxRect;
            this.zoneConfig.roi = {
              type: "rect",
              coords: boxRect,
            };
            this.zoneConfig._hasUnsaved = true;
            this.hasUnsavedChanges = true;

            this.setSaveButtonAlert(true);
          }
        }

        this.cancelDrawing(true);
        this.renderOverlay();
      };

      this._onGlobalKeyDown = (e) => {
        if (e.key === "Escape" && this.drawingState.active) {
          this.cancelDrawing();
        }
      };

      this.canvasEl.onmousedown = (e) => {
        if (!this.drawingState.active || !this.videoEl || !this.canvasEl) return;
        e.preventDefault();
        const pt = clientToRelCoords(this.videoEl, this.canvasEl, e.clientX, e.clientY);
        this.drawingState.p1 = pt;
        this.drawingState.p2 = pt;
        this.drawingState.isDragging = true;
        this.renderOverlay();
      };

      window.addEventListener("mousemove", this._onGlobalMouseMove);
      window.addEventListener("mouseup", this._onGlobalMouseUp);
      window.addEventListener("keydown", this._onGlobalKeyDown);
    }
  }

  unbindCalibrationEvents() {
    if (this._onGlobalMouseMove) {
      window.removeEventListener("mousemove", this._onGlobalMouseMove);
      this._onGlobalMouseMove = null;
    }
    if (this._onGlobalMouseUp) {
      window.removeEventListener("mouseup", this._onGlobalMouseUp);
      this._onGlobalMouseUp = null;
    }
    if (this._onGlobalKeyDown) {
      window.removeEventListener("keydown", this._onGlobalKeyDown);
      this._onGlobalKeyDown = null;
    }
  }

  setCalibrationButtonActive(active) {
    const btn = (this._cardEl || document).querySelector(`#btn-draw-roi-${this.streamId}`);
    if (!btn) return;
    if (active) {
      btn.classList.remove("bg-amber-500", "hover:bg-amber-600");
      btn.classList.add("bg-amber-800", "hover:bg-amber-900", "shadow-inner", "ring-2", "ring-amber-400");
    } else {
      btn.classList.remove("bg-amber-800", "hover:bg-amber-900", "shadow-inner", "ring-2", "ring-amber-400");
      btn.classList.add("bg-amber-500", "hover:bg-amber-600");
    }
  }

  startDrawing(mode) {
    this.drawingState.active = true;
    this.drawingState.mode = mode || "trigger_box";
    this.drawingState.isDragging = false;
    this.drawingState.p1 = null;
    this.drawingState.p2 = null;

    if (this.canvasEl) {
      this.canvasEl.style.pointerEvents = "auto";
      this.canvasEl.style.cursor = "crosshair";
    }
    this.setCalibrationButtonActive(true);
    this.renderOverlay();
  }

  cancelDrawing(_keepUnsaved = false) {
    this.drawingState.active = false;
    this.drawingState.mode = null;
    this.drawingState.isDragging = false;
    this.drawingState.p1 = null;
    this.drawingState.p2 = null;

    if (this.canvasEl) {
      this.canvasEl.style.pointerEvents = "none";
      this.canvasEl.style.cursor = "default";
    }
    this.setCalibrationButtonActive(false);
    this.renderOverlay();
  }

  setSaveButtonAlert(isAlert) {
    const btn = this._cardEl?.querySelector(`#btn-save-zone-${this.streamId}`);
    if (!btn) return;
    if (isAlert) {
      btn.classList.add("ring-2", "ring-amber-400", "animate-pulse", "bg-amber-600");
      btn.classList.remove("bg-emerald-600");
      btn.textContent = "保存*";
    } else {
      btn.classList.remove("ring-2", "ring-amber-400", "animate-pulse", "bg-amber-600");
      btn.classList.add("bg-emerald-600");
      btn.textContent = "保存";
    }
  }

  resetZoneToDefault() {
    const existingClasses = (this.zoneConfig && Array.isArray(this.zoneConfig.target_classes)) ? this.zoneConfig.target_classes : (this.effectiveTargetClasses || []);
    this.zoneConfig = {
      enabled: true,
      trigger_box: [0.05, 0.05, 0.95, 0.95],
      roi: { type: "rect", coords: [0.05, 0.05, 0.95, 0.95] },
      target_classes: existingClasses,
      _hasUnsaved: true,
    };
    this.hasUnsavedChanges = true;
    this.setSaveButtonAlert(true);
    showGlobalToast("已重置", "info");
    this.renderOverlay();
  }

  async saveZoneConfig() {
    const cfg = this.zoneConfig || {
      enabled: true,
      trigger_box: [0.05, 0.05, 0.95, 0.95],
      roi: { type: "rect", coords: [0.05, 0.05, 0.95, 0.95] },
      target_classes: [],
    };
    if (this._cardEl && this._cardEl.dataset.enabled !== undefined) {
      cfg.enabled = this._cardEl.dataset.enabled !== "false";
    }
    if (this._cardEl && this._cardEl.dataset.model) {
      cfg.model = this._cardEl.dataset.model;
    }
    if (!cfg.trigger_box && cfg.roi && cfg.roi.coords) {
      cfg.trigger_box = cfg.roi.coords;
    }
    delete cfg._hasUnsaved;

    showGlobalToast("正在保存...", "info");
    try {
      const res = await fetch(`/api/zone/${this.streamId}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(cfg),
      });

      const data = await res.json().catch(() => null);

      if (res.ok && data && data.success) {
        this.hasUnsavedChanges = false;
        if (this.zoneConfig) this.zoneConfig._hasUnsaved = false;
        if (this._cardEl) this._cardEl.dataset.zoneConfig = JSON.stringify(cfg);
        this.setSaveButtonAlert(false);
        this.renderOverlay();

        showGlobalToast("保存成功", "success");
      } else {
        showGlobalToast("保存失败", "error");
      }
    } catch (err) {
      showGlobalToast("保存失败", "error");
    }
  }
}
