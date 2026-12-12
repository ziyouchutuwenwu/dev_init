import { StreamCard } from "./stream_card_hook";

// 在 LiveSocket 配置中注册：
let hooks = { StreamCard }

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
