export const CalibrateBox = {
  mounted() {
    this.pressing = false;
    this.moved = false;
    this.suppressClick = false;
    this.startX = 0;
    this.startY = 0;
    this.startClientX = 0;
    this.startClientY = 0;
    this.previewEl = null;

    this.getRelPoint = (e) => {
      const rect = this.el.getBoundingClientRect();
      const x = Math.max(0, Math.min(1, (e.clientX - rect.left) / Math.max(1, rect.width)));
      const y = Math.max(0, Math.min(1, (e.clientY - rect.top) / Math.max(1, rect.height)));
      return { x, y };
    };

    this.ensurePreview = () => {
      if (!this.previewEl) {
        const div = document.createElement("div");
        div.className =
          "absolute border-2 border-dashed border-sky-400 bg-sky-400/20 pointer-events-none rounded-xs z-20";
        this.el.appendChild(div);
        this.previewEl = div;
      }
      return this.previewEl;
    };

    this.clearPreview = () => {
      if (this.previewEl) {
        this.previewEl.remove();
        this.previewEl = null;
      }
    };

    this.onPointerDown = (e) => {
      if (e.button !== undefined && e.button !== 0) return;

      this.pressing = true;
      this.moved = false;
      this.startClientX = e.clientX;
      this.startClientY = e.clientY;
      const pt = this.getRelPoint(e);
      this.startX = pt.x;
      this.startY = pt.y;
    };

    this.onPointerMove = (e) => {
      if (!this.pressing) return;

      if (!this.moved) {
        const dist = Math.hypot(e.clientX - this.startClientX, e.clientY - this.startClientY);
        if (dist < 6) return;
        this.moved = true;
        if (this.el.setPointerCapture) {
          try {
            this.el.setPointerCapture(e.pointerId);
          } catch (_) {}
        }
      }

      e.preventDefault();
      const pt = this.getRelPoint(e);
      const x1 = Math.min(this.startX, pt.x);
      const y1 = Math.min(this.startY, pt.y);
      const x2 = Math.max(this.startX, pt.x);
      const y2 = Math.max(this.startY, pt.y);

      const preview = this.ensurePreview();
      preview.style.left = `${x1 * 100}%`;
      preview.style.top = `${y1 * 100}%`;
      preview.style.width = `${(x2 - x1) * 100}%`;
      preview.style.height = `${(y2 - y1) * 100}%`;
    };

    this.onPointerUp = (e) => {
      if (!this.pressing) return;
      const wasDrag = this.moved;
      this.pressing = false;
      this.moved = false;
      this.clearPreview();

      if (wasDrag) {
        // 阻止松手后触发底层自动框按钮的 click 事件覆盖手动框
        this.suppressClick = true;
        setTimeout(() => {
          this.suppressClick = false;
        }, 0);

        if (this.el.releasePointerCapture) {
          try {
            this.el.releasePointerCapture(e.pointerId);
          } catch (_) {}
        }

        const pt = this.getRelPoint(e);
        const x1 = Math.min(this.startX, pt.x);
        const y1 = Math.min(this.startY, pt.y);
        const x2 = Math.max(this.startX, pt.x);
        const y2 = Math.max(this.startY, pt.y);

        if (x2 - x1 >= 0.02 && y2 - y1 >= 0.02) {
          this.pushEvent("set_manual_box", {
            x1: Number(x1.toFixed(4)),
            y1: Number(y1.toFixed(4)),
            x2: Number(x2.toFixed(4)),
            y2: Number(y2.toFixed(4)),
          });
        }
      }
    };

    this.onClickCapture = (e) => {
      if (this.suppressClick) {
        e.preventDefault();
        e.stopPropagation();
        this.suppressClick = false;
      }
    };

    this.onPointerCancel = () => {
      this.pressing = false;
      this.moved = false;
      this.clearPreview();
    };

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("click", this.onClickCapture, true);
    window.addEventListener("pointermove", this.onPointerMove);
    window.addEventListener("pointerup", this.onPointerUp);
    window.addEventListener("pointercancel", this.onPointerCancel);
  },

  destroyed() {
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("click", this.onClickCapture, true);
    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
    window.removeEventListener("pointercancel", this.onPointerCancel);
    this.clearPreview();
  },
};
