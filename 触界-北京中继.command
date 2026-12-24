#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
config=.build/mesh/relay-target
if [[ ! -f "$config" || -L "$config" ]]; then
  echo '未设置自管中继，请参阅 docs/公网连接与传输重构方案.md。'
  exit 1
fi
IFS= read -r server < "$config"
echo '触界 · 北京中继与跨网直连测试，无需连接 USB'
echo '本轮会查询 Cloudflare STUN，优先直连，其次使用北京 UDP 中继，UDP 不通时自动转 TCP。仅在测试期间开放入口。'
echo '打开后 5 分钟内在 Mac 点「发起连接」，2 分钟内扫码。收到请求后在 Mac 勾选共享屏幕和权限，60 秒内点「允许本次」。'
echo '退出本次触界或在这里按 Ctrl+C 可关闭入口，最长 15 分钟。'
exec python3 -u -B tools/mesh/tunnel.py --app --auto --server "$server" --udp
