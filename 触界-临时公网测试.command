#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
echo '本次会打开 Pinggy 临时 443 TLS 隧道，转发触界加密通信。请先退出普通版触界。'
echo '配对需在启动后 5 分钟内发起，二维码有效 2 分钟。退出触界或按 Ctrl+C 关闭隧道。'
echo '最多运行 15 分钟，届时将关闭此次触界和临时服务。请及时保存测试记录。'
exec python3 -B tools/mesh/tunnel.py --app
