#!/bin/sh
set -eu

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
APP_ROOT=$(dirname "$(dirname "$SCRIPT_DIR")")
if [ -z "${APP_NAME:-}" ]; then
  REL_VSN=""
  read -r _ REL_VSN _ < "$APP_ROOT/releases/start_erl.data" || true
  for f in "$APP_ROOT/releases/$REL_VSN"/*.rel; do
    [ -f "$f" ] && APP_NAME=$(basename "$f" .rel) && break
  done
fi
TEMPLATE="$SCRIPT_DIR/template"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"

if [ ! -f "$TEMPLATE" ]; then
  echo "Template not found: $TEMPLATE" >&2
  exit 1
fi

if [ ! -x "$APP_ROOT/bin/server_daemon" ] || [ ! -x "$APP_ROOT/bin/$APP_NAME" ]; then
  echo "Missing executable release scripts under $APP_ROOT/bin/ (APP_NAME=$APP_NAME)." >&2
  exit 1
fi

sed \
  -e "s|<app_name>|${APP_NAME}|g" \
  -e "s|<deploy_dir>|${APP_ROOT}|g" \
  "$TEMPLATE" > "$SERVICE_FILE"

chmod 644 "$SERVICE_FILE"

systemctl daemon-reload
systemctl enable --now "${APP_NAME}.service"

echo "Installed and started ${SERVICE_FILE}"
