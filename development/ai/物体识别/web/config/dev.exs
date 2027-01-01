import Config

config :web, Web.Repo,
  database: Path.expand("../priv/repo/web_dev.db", __DIR__),
  pool_size: 5,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true

config :web, WebWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: 4000],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "Zyf83rLL74/U/Jesu/NURALavRCBoktEPqpKgkrMpfyriKK2Ia5XAlA/777IT3af",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:web, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:web, ~w(--watch)]}
  ]

config :web, WebWeb.Endpoint,
  live_reload: [
    web_console_logger: true,
    patterns: [
      ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
      ~r"priv/gettext/.*\.po$"E,
      ~r"lib/web_web/router\.ex$"E,
      ~r"lib/web_web/(controllers|live|components)/.*\.(ex|heex)$"E
    ]
  ]

config :web, dev_routes: true
config :web, :alert_callback_url, "http://192.168.88.20:4000/api/alert"
config :web, :gateway_url, "http://192.168.88.100:8181"

config :logger, :default_formatter, format: "[$level] $message\n"

config :phoenix, :stacktrace_depth, 20

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: true,
  enable_expensive_runtime_checks: true
