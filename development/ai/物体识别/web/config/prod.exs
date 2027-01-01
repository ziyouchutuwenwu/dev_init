import Config

config :web, Web.Repo,
  database: System.get_env("DATABASE_PATH") || Path.expand("../priv/repo/web_prod.db", __DIR__),
  pool_size: 5

config :web, WebWeb.Endpoint, cache_static_manifest: "priv/static/cache_manifest.json"

# config :web, WebWeb.Endpoint,
#   force_ssl: [
#     rewrite_on: [:x_forwarded_proto],
#     exclude: [
#       hosts: ["localhost", "127.0.0.1"]
#     ]
#   ]

config :logger, level: :info
