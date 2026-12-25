#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

DIST_DIR="dist"
mkdir -p "${DIST_DIR}/aarch64" "${DIST_DIR}/pc/linux" "${DIST_DIR}/pc/windows"

if ! command -v cargo-zigbuild >/dev/null 2>&1; then
    echo "Error: cargo-zigbuild not found. Install it with: cargo install cargo-zigbuild" >&2
    exit 1
fi

ensure_target() {
    local target="$1"
    if ! rustup target list --installed | grep -q "^${target}$"; then
        rustup target add "${target}"
    fi
}

copy_atomic() {
    local src="$1"
    local dst="$2"
    cp -f "${src}" "${dst}.tmp"
    mv -f "${dst}.tmp" "${dst}"
}

build_linux_x64() {
    echo "==> Building iptool for Linux x86_64 (release)..."
    ensure_target x86_64-unknown-linux-gnu
    cargo zigbuild --release -p iptool --target x86_64-unknown-linux-gnu
    copy_atomic "target/x86_64-unknown-linux-gnu/release/iptool" "${DIST_DIR}/pc/linux/iptool"
}

build_aarch64() {
    echo "==> Building gateway for Linux aarch64-musl static (release)..."
    ensure_target aarch64-unknown-linux-musl
    cargo zigbuild --release -p gateway --target aarch64-unknown-linux-musl
    copy_atomic "target/aarch64-unknown-linux-musl/release/gateway" "${DIST_DIR}/aarch64/gateway"
}

build_win_x64() {
    echo "==> Building iptool.exe for Windows x86_64 (release)..."
    ensure_target x86_64-pc-windows-gnu
    cargo zigbuild --release -p iptool --target x86_64-pc-windows-gnu
    copy_atomic "target/x86_64-pc-windows-gnu/release/iptool.exe" "${DIST_DIR}/pc/windows/iptool.exe"
}

TARGET="${1:-all}"
case "${TARGET}" in
    linux)
        build_linux_x64
        ;;
    aarch64)
        build_aarch64
        ;;
    win|windows)
        build_win_x64
        ;;
    all)
        build_linux_x64
        build_aarch64
        build_win_x64
        ;;
    *)
        echo "Usage: $0 [all|linux|aarch64|win]" >&2
        exit 1
        ;;
esac

echo "==> Done! Outputs in ${DIST_DIR}/:"
find "${DIST_DIR}" -maxdepth 3 -type f | sort
