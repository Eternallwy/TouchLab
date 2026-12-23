# TouchLab
A remote desktop app designed for a native macOS experience.


触界是从 Android 平板控制 Mac 的远程桌面实验项目。单指点按、移动指针和长按拖动，双指滚动或缩放应用内容，三指切换桌面、查看调度中心与当前应用窗口。

## 构建

当前脚本面向 Apple 芯片 Mac，使用 Xcode 命令行工具、Python 3 和 Go。请在项目根目录先准备依赖，再构建两端。

```bash
bash tools/mesh/test.sh --prepare
bash mac/build.sh
bash tools/android/build.sh
```

Mac 安装包和 Android APK 生成在 `dist/`。需要固定开发签名时，在 Mac 构建前运行 `bash mac/signing.sh --configure`，选择本机已有的 Apple Development 证书。

## 局域网联调

1. Mac 打开「平板联调」，点「开始配对」。
2. Android 打开「实时手势」，扫码后请求连接。
3. Mac 核对设备并允许连接，选屏后确认共享。先在预演里检查手势，再由 Mac 本地开启实测。

配对码仅供本次联调使用。签名材料、现场记录和公网中继配置均保存在本机。

## 回归测试

```bash
bash mac/test.sh
bash tools/android/build.sh --test
bash tools/mesh/test.sh unit
bash tools/android/live-test.sh --recovery
python3 -B -m unittest discover -s tools/mesh -p 'test_*.py'
```

`--recovery` 跨端回环预演会模拟三指松手回执丢失和终点迟到，检查恢复后能否区分完成与中止，并阻止重复执行。
