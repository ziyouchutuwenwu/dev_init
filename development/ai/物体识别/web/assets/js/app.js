......
import { StreamCard } from "./stream_card_hook";
......

let hooks = { StreamCard }

const liveSocket = new LiveSocket("/live", Socket, {
  ......
  hooks: hooks
})

......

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

......
