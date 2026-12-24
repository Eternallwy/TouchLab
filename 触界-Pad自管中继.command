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
echo '触界 · 自管中继与跨网直连测试'
echo '本轮会查询 Cloudflare STUN，优先直连，其次使用北京 UDP 中继，UDP 不通时自动转 TCP。仅在测试期间开放入口，最长 15 分钟。'
echo 'Pad 保持 USB 和横屏「匀速」。通过预检后在 Mac 点「发起连接」，扫码后在 Mac 选择屏幕和权限。'
if [[ "${1:-}" == --input-check ]]; then
  echo '本轮无运动条。仅勾选要测试的屏幕，选择「允许控制」，在 60 秒内点「允许本次」。'
  echo '授权后各屏会显示独立的临时窗口。仅用示例文字，结束后点菜单栏「停止」。'
  set -- --input-check
else
  set --
  echo '在 Pad 选择共享屏幕，等运动条结束后再操作。结束时点菜单栏「停止」，或在此窗口按 Ctrl+C。'
fi
exec python3 -u -B tools/mesh/pad_trial.py --auto --server "$server" --udp "$@"
