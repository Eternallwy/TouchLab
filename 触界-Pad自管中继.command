#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
config=.build/mesh/relay-target
if [[ ! -f "$config" || -L "$config" ]]; then
  echo '未设置自管中继，请参阅 docs/本机组网.md。'
  exit 1
fi
IFS= read -r server < "$config"
echo '触界 · 自管中继与跨网直连测试'
echo '本轮会查询 Cloudflare STUN，优先直连，其次使用北京 UDP 中继，UDP 不通时自动转 TCP。仅在测试期间开放入口，最长 15 分钟。'
echo 'Pad 保持 USB 和横屏「匀速」。通过预检后，在 Mac 开始配对，扫码后留意 Mac 的「允许连接」。'
echo '共享内屏并开启实测，等运动条结束再滑动。结束点「停止联调」，或在此窗口按 Ctrl+C。'
exec python3 -u -B tools/mesh/pad_trial.py --auto --server "$server" --udp
