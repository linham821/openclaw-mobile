#!/usr/bin/env bash
# 构建 libtailscale（C 静态库）并给出接入步骤。
#
# 前置：
#   - Xcode（含 iOS SDK）
#   - Go 1.22+（https://go.dev/dl/）
#
# 产物：lib/libtailscale.a + tailscale.h
# 接入（一次性）：
#   1. 把 libtailscale.a 与 tailscale.h 加入 Xcode 工程（Build Phases → Link Binary With Libraries）
#   2. Target → Build Settings → Other Swift Flags 追加 -D OPENCLAW_EMBEDDED_TAILSCALE
#   3. 链接系统库：-lresolv（Build Settings → Other Linker Flags）
#   4. 在设置里把「连接方式」切到「内嵌 Tailscale」，必要时填 tailnet auth key
#
# 说明：libtailscale 以 userspace 方式接入 tailnet，不需要 Network Extension 权限；
# 但 iOS 对后台进程有约束，回前台时会自动重新拉起（见 EmbeddedTailnetConnection）。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/vendor/libtailscale"
OUT="$ROOT/lib"

if ! command -v go >/dev/null 2>&1; then
  echo "未检测到 Go，请先安装：brew install go（或从 go.dev 下载）" >&2
  exit 1
fi

mkdir -p "$OUT"
if [ ! -d "$WORK/.git" ]; then
  git clone --depth 1 https://github.com/tailscale/libtailscale.git "$WORK"
fi

cd "$WORK"
echo "==> 使用 Go $(go version | awk '{print $3}') 构建 iOS 静态库"
# 目标：arm64 iOS 真机 + arm64 模拟器（Apple Silicon）
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 \
  go build -buildmode=c-archive -o "$OUT/libtailscale.a" .

echo "==> 产物："
ls -lh "$OUT/libtailscale.a" "$WORK/tailscale.h"
echo
echo "下一步：把 $OUT/libtailscale.a 和 $WORK/tailscale.h 拖进 Xcode，"
echo "并在 Other Swift Flags 加上 -D OPENCLAW_EMBEDDED_TAILSCALE。"