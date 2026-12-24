# TouchLab
触界是面向 Apple 芯片 Mac 和 Android 平板的有人值守远程桌面试用版。目前联调组合为 Mac 0.2.10 和 Pad 0.2.9，支持按屏授权、选屏后首帧确认和 Pad 本地输入法。请使用随各端打包的网络助手。

[变更记录与版本管理](CHANGELOG.md) · [联调记录](docs/触界0.2.0联调记录.md) · [技术方案](docs/触界正式版技术方案.md) · [会话协议](docs/产品会话协议.md)

## 构建

当前脚本面向 Apple 芯片 Mac，使用 Xcode 命令行工具、Python 3 和 Go。请在项目根目录先准备依赖，再构建两端。

```bash
bash tools/mesh/test.sh --prepare
bash mac/build.sh
bash tools/android/build.sh
```

Mac 安装包和 Android APK 生成在 `dist/`。需要固定开发签名时，在 Mac 构建前运行 `bash mac/signing.sh --configure`，选择本机已有的 Apple Development 证书。

## 建立一次连接

1. 在 Mac 打开「触界 → 检查权限」。共享画面需要录屏权限。控制和编辑文字还需允许辅助功能。
2. 点「发起连接」，用 Pad 的「扫码连接」扫描本次二维码并请求连接。默认走局域网。自建公网配对见[服务端试点说明](tools/mesh/PAIRING.md)。
3. 60 秒内在 Mac 勾选要共享的屏幕并选择「仅查看」或「允许控制」，然后点「允许本次」。需要所有屏幕可点「全选」。若窗口被挡住，从菜单栏「触界 → 查看连接请求」重新打开。Pad 选择其中一屏，等新画面显示后再操作。
4. 从 Pad 右侧把手打开工具条，点当前屏幕名切换显示器。新画面就绪后即可操作。三指横滑切桌面，上滑打开调度中心，下滑查看当前应用窗口。
5. 用 Pad 在地址栏或输入框内点出光标，展开右侧把手，点「键盘」。Pad 本地选词后输入到 Mac。点按只定位，不自动弹键盘。收起后再次打开会重新核对目标窗口。在键盘上方横滑可选方向键、Tab、Esc、⌘L 等快捷键。复制和粘贴使用 Mac 本机剪贴板。勿在密码框、终端隐藏提示或非编辑区域输入。已知安全输入会被拦截，自绘控件可能不报告密码或只读状态。
6. 空闲时的短暂波动会自动恢复。正在操作或尝试落指时若出现「控制已暂停」，请先抬手，恢复后重新落指，键盘只在原窗口和焦点复核通过后自动重新打开。若上次操作未确认，请先核对 Mac 上的结果。
7. 从把手点「画质」，可查看图像尺寸、每秒送显帧数和公网最近收包路径。静止时帧数可降到零。送显统计按解码器提交量计算，无法反映屏幕逐帧显示的结果。
8. 在 Mac 菜单栏点「停止」立即撤销共享。再次连接需重新扫码授权。

配对凭据、签名材料、现场记录和中继配置仅保留在本机。旧实验入口通过 Mac 启动参数 `--lab` 与 Android 的连接帮助进入。请勿混用两套二维码。

### 多屏三指切换

Mac 开启「显示器具有单独的空间」且本次授权控制全部显示器后，Pad 选屏即可直接用三指手势，无需移动鼠标或单独开启。横滑时若其他屏幕也切换桌面，Mac 会暂停该屏的三指手势，保留点按、滚动和文字输入。上滑打开的调度中心是系统总览，可能同时出现在多块屏幕上。

[设计评审](output/design/触界-设计评审记录.md) · [技术方案](docs/触界正式版技术方案.md) · [会话协议](docs/产品会话协议.md)

## 回归测试

```bash
bash mac/test.sh
bash tools/android/build.sh --test
bash tools/mesh/test.sh unit
bash tools/android/live-test.sh --recovery
bash tools/android/live-test.sh --pointer
bash tools/android/product-test.sh
bash tools/mesh/pairing-check.sh
python3 -B -m unittest discover -s tools/mesh -p 'test_*.py'
```

`--recovery` 跨端回环预演会模拟三指松手回执丢失和终点迟到，检查恢复后能否区分完成与中止，并阻止重复执行。`product-test.sh` 还会模拟 762 毫秒控制丢包，验证同一画面恢复后的首次点按，以及重复恢复请求的处理。

### 输入兼容检查

打开 Chrome [本地测试页](mac/Tests/EditorCheck.html)。用 Pad 先点地址栏再点「键盘」，试输入「北京」和退格，不按回车。收起后点网页普通输入框，从工具条重开键盘。用微信文件传输助手草稿和 iTerm2 空白命令行做对照，避免发送消息或执行命令。

在 Pad 的「画质」面板查看最近收包路径。在 Mac 共享窗口分别看视频发送选路和最近收包。连接时出现「尝试 P2P」仅代表正在探测。详见[ToDesk 连接与输入对照](docs/ToDesk连接与输入对照.md)和[远控输入调研](docs/远控输入调研与通用键盘方案.md)。

本机可运行独立检查。手动确认后 90 秒内，仅检查在微信、iTerm2、Chrome 或 Safari 点按的控件，最多 24 次。输出控件类别与能力标记，不共享画面，不读取文字。不要提交本地输出。

```bash
check_dir="$(mktemp -d)"
open -n -W --stdout "$check_dir/result" ~/Applications/TouchLab.app --args --editor-check
cat "$check_dir/result"
```

### 公网线路对照

已配置自管入口且测试 Pad 通过 USB 连接时，可用随机数据测试控制和视频两条通道。每轮发包约 36 秒，无需共享桌面。在仓库根目录运行以下命令。

```bash
IFS= read -r server < .build/mesh/relay-target
TOUCHLAB_PAD_BURST=1 python3 -B tools/mesh/tunnel.py --pad-check --auto --server "$server" --udp
```

去掉 `--udp` 测试不启用 UDP 中继的路径。两端 `direct=0` 时才是纯中继对照。把 `1` 换成 `6mbps` 可模拟约 6 Mbps 的突发下行，每轮约用 30 MB 流量。对照 `BURST control` 的收包数和 `fresh_gap_ms`，后者统计符合 330 毫秒时限且序号递增的回包之间的最长空档。时间包含 USB 测试开销。
