import Config

config :web, Web.Repo,
  database: Path.expand("../priv/repo/web_test.db", __DIR__),
  pool_size: 1,
  busy_timeout: 5000,
  pool: Ecto.Adapters.SQL.Sandbox

config :web, WebWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "NOwGNLJoLjwVcxA3Yo3fDoCbhuf/lEMqgjEqY1RxPCeZdH3CblCC2QT5z14kjPeY",
  server: false

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :phoenix,
  sort_verified_routes_query_params: true

config :web, :plc_auto_start, false
config :web, :alert_callback_url, "http://192.168.88.20:4000/api/alert"
config :web, :gateway_url, "http://192.168.88.100:8181"
