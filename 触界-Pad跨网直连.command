#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
echo '触界 · Pad 跨网直连测试'
echo '本轮使用 Cloudflare STUN 查询公网 UDP 映射。优先直连，不通时通过 Pinggy 443 转发加密数据，限时 15 分钟。'
echo 'Pad 保持 USB 和横屏，选择「匀速」。记录统计和图层时间，不保存屏幕内容或配对码。'
echo '请在 Mac 核对设备、选择屏幕和本次权限。运动条消失后再操作。点菜单栏「停止」或按 Ctrl+C 结束。'
exec python3 -u -B tools/mesh/pad_trial.py --auto
