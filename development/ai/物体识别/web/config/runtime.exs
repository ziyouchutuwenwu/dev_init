import Config

......
if config_env() == :prod do
  ......
  host = System.get_env("PHX_HOST") || "localhost"
  url_cfg = [host: host, port: port, scheme: "http"]
  scheme = to_string(url_cfg[:scheme] || "http")

  alert_callback_base =
    if (scheme == "http" and port == 80) or (scheme == "https" and port == 443) do
      "#{scheme}://#{host}"
    else
      "#{scheme}://#{host}:#{port}"
    end

  config :web, :alert_callback_url, "#{alert_callback_base}/api/alert"

  config :web, WebWeb.Endpoint,
    check_origin: :conn,
    url: url_cfg,
    ......
end
