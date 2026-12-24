# TouchLab
触界是面向 Apple 芯片 Mac 和 Android 平板的有人值守远程桌面试用版。目前联调组合为 Mac 0.2.4 和 Pad 0.2.3，支持按屏授权、选屏后首帧确认和 Pad 本地输入法。请使用随各端打包的网络助手。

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
4. 从 Pad 右侧把手打开工具条，点当前屏幕名切换显示器。三指横滑用于在所选显示器上切换桌面。新画面就绪后即可操作。多屏竖滑暂不开放。
5. 点按支持的普通文本框，使用 Pad 输入法选择候选词。密码、只读和无法确认可编辑性的区域不接收输入。送达不明时先在 Mac 上核对，避免重发。
6. 出现「控制已暂停」时先抬手。同屏画面仍有效时可以继续观看。提示消失后再落指，输入文字前重新点按输入框。若提示上次操作未确认，请先核对 Mac 上的结果。
7. 在 Mac 菜单栏点「停止」立即撤销共享。再次连接需重新扫码授权。

配对凭据、签名材料、现场记录和中继配置仅保留在本机。旧实验入口通过 Mac 启动参数 `--lab` 与 Android 的连接帮助进入。请勿混用两套二维码。

### 多屏三指切换

Mac 开启「显示器具有单独的空间」且本次授权控制全部显示器后，在 Pad 上选屏即可三指横滑。无需单独开启、先移动鼠标或再点按目标屏。Mac 在后台核对桌面变化。若其他屏幕也发生切换，Mac 会暂停该屏的三指手势，保留点按、滚动和文字输入。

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
