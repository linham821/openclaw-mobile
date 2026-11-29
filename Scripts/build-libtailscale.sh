#!/usr/bin/env bash
# 构建 libtailscale（iOS arm64 静态库），供「内嵌 Tailscale」使用。
#
# 前置：Xcode（含 iOS SDK）+ Go 1.22+
# 产物：vendor/libtailscale/libtailscale_ios.a
#
# 打开内嵌模式需要在编译时追加两项设置（CI 已自动化，见 .github/workflows/embedded.yml）：
#   OTHER_LDFLAGS="-ltailscale_ios -lresolv -Wl,-no_compact_unwind"
#   LIBRARY_SEARCH_PATHS="<本目录>/vendor/libtailscale"
#   SWIFT_ACTIVE_COMPILATION_CONDITIONS="OPENCLAW_EMBEDDED_TAILSCALE"
#
# 说明：libtailscale 以 userspace（tsnet + gVisor）方式接入 tailnet，
# 不需要 Network Extension 权限，也不会接管系统流量；应用内 URLSession 通过
# tailscale_loopback 提供的 SOCKS5 走出 tailnet。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/vendor/libtailscale"

if ! command -v go >/dev/null 2>&1; then
  echo "未检测到 Go，请先安装：brew install go（或从 go.dev 下载）" >&2
  exit 1
fi

if [ ! -d "$WORK/.git" ]; then
  mkdir -p "$ROOT/vendor"
  git clone --depth 1 https://github.com/tailscale/libtailscale.git "$WORK"
fi

cd "$WORK"
echo "==> 使用 $(go version | awk '{print $3}') 构建 iOS 静态库（make c-archive-ios）"
make c-archive-ios

echo "==> 产物："
ls -lh "$WORK/libtailscale_ios.a"
echo
echo "在 Xcode 里编译时把上面三项设置加到 Target 的 Build Settings 即可。"
echo "真机未签名包：.github/workflows/embedded.yml；TestFlight：.github/workflows/testflight.yml。"