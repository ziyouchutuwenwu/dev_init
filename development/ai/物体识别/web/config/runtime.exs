import Config

if System.get_env("PHX_SERVER") do
  config :web, WebWeb.Endpoint, server: true
end

port = String.to_integer(System.get_env("PORT", "4000"))
# config :web, WebWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "localhost"
  url_cfg = [host: host, port: port, scheme: "http"]
  scheme = to_string(url_cfg[:scheme] || "http")

  alert_callback_base =
    if (scheme == "http" and port == 80) or (scheme == "https" and port == 443) do
      "#{scheme}://#{host}"
    else
      "#{scheme}://#{host}:#{port}"
    end

  config :web, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")
  config :web, :alert_callback_url, "#{alert_callback_base}/api/alert"
  config :web, :gateway_url, System.get_env("GATEWAY_URL") || "http://127.0.0.1:8181"

  database_path = System.get_env("DATABASE_PATH") || "/opt/app/data/web_prod.db"

  config :web, Web.Repo, database: database_path

  config :web, WebWeb.Endpoint,
    check_origin: :conn,
    url: url_cfg,
    # url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base
end
