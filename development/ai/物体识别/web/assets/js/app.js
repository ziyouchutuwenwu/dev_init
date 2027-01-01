import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../vendor/topbar"

import { StreamCard } from "./stream_card_hook";
import { CalibrateBox } from "./calibrate_box_hook";

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

const AutoDismissFlash = {
  mounted() {
    this.schedule();
  },
  updated() {
    this.schedule();
  },
  destroyed() {
    if (this.timer) clearTimeout(this.timer);
  },
  schedule() {
    if (this.timer) clearTimeout(this.timer);
    const kind = this.el.dataset.kind;
    this.timer = setTimeout(() => {
      this.pushEvent("lv:clear-flash", { key: kind });
    }, 3000);
  },
};

let hooks = { StreamCard, CalibrateBox, AutoDismissFlash }

const liveSocket = new LiveSocket("/live", Socket, {
  params: {_csrf_token: csrfToken},
  hooks: hooks
})

topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

document.addEventListener("click", (e) => {
  if (e.target.closest("#btn-connect-all")) {
    window._players?.forEach((p) => {
      p.connect();
    });
  } else if (e.target.closest("#btn-disconnect-all")) {
    window._players?.forEach((p) => {
      p.disconnect(true);
    });
  }
})

liveSocket.connect()