#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
echo '触界 · Pad 6 Pro 公网实测'
echo '本次通过 Pinggy 443 临时转发加密测试流量，最长 15 分钟。'
echo 'Pad 保持 USB、横屏和匀速。只记录触界计数与呈现时间，不保存画面或配对码。'
echo '请用新码配对，在 Mac 勾选内建屏和本次权限。运动条消失后再操作。'
echo '点 Mac 菜单栏「停止」或按 Ctrl+C 可结束，报告保存在本机。'
exec python3 -u -B tools/mesh/pad_trial.py
