#!/bin/sh
set -eu

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

BIN_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
APP_ROOT=$(dirname "$BIN_DIR")

"$APP_ROOT/native/systemd/install.sh"
"$APP_ROOT/service/systemd/install.sh"
