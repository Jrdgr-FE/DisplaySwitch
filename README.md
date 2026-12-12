<div align="center">

# DisplaySwitch · 屏幕管家

**用 Mac 的亮度键调外接屏。换个工位，接上线就恢复布局。**

Native macOS menu bar controls for external displays, keyboard brightness and desk layouts.

[下载最新版](https://github.com/Jrdgr-FE/DisplaySwitch/releases/latest)　·　[English](README.en.md)　·　[使用指南](docs/guide.md)　·　[反馈兼容性](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose)

<sub>Apple Silicon　·　macOS 13+　·　Swift / SwiftUI　·　MIT</sub>

</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/panel-dark.png">
    <img alt="DisplaySwitch menu bar controls" src="docs/assets/panel-light.png" width="39%">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/keyboard-dark.png">
    <img alt="Keyboard shortcuts and display targets" src="docs/assets/keyboard-light.png" width="58.1%">
  </picture>
</p>

## 一天里最常用的三个动作

**接上外屏，把 MacBook 内屏关掉。** 在「键盘与快捷键」选好目标屏幕后按 `⌃⌥⌘D`。屏幕管家会检查还有没有其他屏幕可用。拔掉外屏时，它会尝试重新点亮内屏。这里的关闭是让 macOS 停用这块屏幕，显示器仍然接着电源。

**指向哪块屏，就调哪块屏。** 把鼠标移到外屏，用键盘亮度键或在菜单栏图标上滚动。支持 DDC/CI 的屏幕可以直接调硬件背光。也能用 Mac 的光线传感器自动调节外屏，手动调过的偏好按屏幕分别记住。

**回到另一个工位，沿用上次的排列。** 在「工位与预设」保存布局。再接入同一组屏幕时，自动恢复排列、分辨率和色温，保留当前亮度。需要连同亮度一起切换时，可以保存手动预设。

[画面调节](docs/assets/picture.png) · [硬件控制](docs/assets/hardware.png) · [多屏识别与能耗策略](docs/guide.md#常驻能耗)

## 安装

适用于搭载 Apple 芯片的 Mac。部署目标为 macOS 13，当前界面为简体中文。

1. 从 [Releases](https://github.com/Jrdgr-FE/DisplaySwitch/releases/latest) 下载以 `macos-arm64.zip` 结尾的应用包。解压后将 `DisplaySwitch.app` 拖入「应用程序」。
2. 打开应用，点击菜单栏的显示器图标。齿轮打开设置，也可以在面板中按 `⌘,`。
3. 如果要在后台使用亮度键或移回屏幕外的窗口，在「系统设置 → 隐私与安全性 → 辅助功能」中授权。若只使用面板，可先跳过。

> 下载版采用临时签名，未经 Apple 公证。macOS 可能阻止首次打开。可按发布页说明核对 SHA-256、查阅 [Apple 的应用安全说明](https://support.apple.com/zh-cn/102445)，或直接从源码构建。重新构建后可能需要重新授予辅助功能权限。

### 从源码构建

在 Apple Silicon Mac 上安装近期的 Xcode Command Line Tools，然后运行以下命令。无需第三方包管理器。

```sh
git clone https://github.com/Jrdgr-FE/DisplaySwitch.git
cd DisplaySwitch
zsh build.sh
open dist
```

构建脚本会编译、签名、验签并运行离线测试。把生成的应用拖入「应用程序」即可使用。运行 `zsh build.sh --package` 还会生成 ZIP 和 SHA-256 文件，并检查解压后的签名。

## 命令行

安装后打开菜单栏应用，在终端中查看每块屏幕、硬件背光读数和后台唤醒计数。

```sh
app=/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch
"$app" status
"$app" doctor --json
"$app" power --json
"$app" --help
```

可选的命令行快捷方式、亮度控制和恢复步骤见[使用指南](docs/guide.md)。

## 兼容性与隐私

- 本项目只管理物理屏幕。HiDPI、HDR、旋转、输入源、音量与 DDC/CI 取决于显示器、连接方式和扩展坞。部分功能使用 macOS 私有接口，系统更新可能影响可用性。
- 通过 MacBook 内屏和一台外屏进行本地验证。同型号多外屏的路由有模拟测试，欢迎提交不同屏幕、线缆与扩展坞的[实测结果](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose)。
- 应用无需账号。配置和窗口布局保存在 `~/.config/display-switch/`。布局可能含窗口标题，反馈问题时请勿公开该目录。卸载前可先在设置中关闭登录启动、点亮所有屏幕，再退出并移除应用。

## 参与项目

[开发与测试](CONTRIBUTING.md) · [MIT 许可证](LICENSE) · [English README](README.en.md)
