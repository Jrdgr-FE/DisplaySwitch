<div align="center">

# DisplaySwitch · 屏幕管家

**用 MacBook 亮度键调外接显示器。想只用大屏，开着盖也能关掉内屏。**

Control external monitor brightness with MacBook keys, turn off the built-in display with the lid open and restore multi-monitor layouts. Native macOS menu bar app and DDC/CI CLI.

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

## 适合哪种桌面？

屏幕管家用 Swift 和 SwiftUI 编写，直接管理物理显示器。适合在家和办公室切换工位、希望用一套键盘控制多块屏幕的人。Intel Mac 和创建虚拟屏幕不在当前支持范围内。

**外接显示器时，如何不合盖关闭 MacBook 内屏？** 在「键盘与快捷键」选好目标屏幕后按 `⌃⌥⌘D`。屏幕管家会检查还有没有其他屏幕可用。拔掉外屏时，它会尝试重新点亮内屏。这里的关闭是让 macOS 停用这块屏幕，显示器仍然接着电源。

**双屏时，亮度键调哪一块？** 把鼠标移到外屏，用键盘亮度键或在菜单栏图标上滚动。支持 DDC/CI 的屏幕可以直接调硬件背光。也能用 Mac 的光线传感器自动调节外屏，手动调过的偏好按屏幕分别记住。

**每次插上扩展坞，都要重新排屏吗？** 在「工位与预设」保存布局。再接入同一组屏幕时，自动恢复排列、分辨率和色温，保留当前亮度。需要连同亮度一起切换时，可以保存手动预设。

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

## 给脚本和 Agent 的只读诊断

**按了亮度键，显示器的背光真的变了吗？** 安装并打开菜单栏应用后，运行下面的命令。它读取显示器状态和硬件背光，保留当前设置。

```sh
app=/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch
"$app" doctor --json
"$app" power --json
```

| 想确认什么 | 看哪个字段 |
| --- | --- |
| 快捷键能否在后台工作 | `mediaKeys` 与 `accessibility` |
| 哪台屏幕正在用哪个通道 | `screens[].id`、`active`、`binding` 与 `pipe` |
| 硬件是否跟上亮度目标 | `backlights[].targetPercent` 和 `measuredPercent`。混合调光时滑块百分比可能不同 |
| 空闲时多久检查一次 | `power` 的 `sensorInterval` 与 `watchdogInterval`，单位为秒。计数不能换算成整机续航 |

例如，可以把下面的任务交给能在本机运行命令的助手。

> 只运行 `/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch doctor --json`。告诉我后台亮度键是否可用，把每台外屏的背光目标、硬件回读和状态列成表。若结果是 `unavailable`，标成未读到。若是 `software`，说明当前用软件调光。保持现有屏幕和亮度设置。

[查看诊断字段定义](Sources/RuntimeDiagnostics.swift) · [显示器匹配方式](Sources/DisplayIdentity.swift) · [命令行快捷方式和恢复步骤](docs/guide.md)

## 兼容性与隐私

- 本项目只管理物理屏幕。HiDPI、HDR、旋转、输入源、音量与 DDC/CI 取决于显示器、连接方式和扩展坞。部分功能使用 macOS 私有接口，系统更新可能影响可用性。
- 通过 MacBook 内屏和一台外屏进行本地验证。同型号多外屏的路由有模拟测试，欢迎提交不同屏幕、线缆与扩展坞的[实测结果](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose)。
- 应用无需账号。配置和窗口布局保存在 `~/.config/display-switch/`。布局可能含窗口标题，反馈问题时请勿公开该目录。卸载前可先在设置中关闭登录启动、点亮所有屏幕，再退出并移除应用。

## 参与项目

如果省下了你每天切屏的几次操作，欢迎点个 Star。也欢迎[分享能正常调光的显示器与扩展坞组合](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose)，方便下一位用户判断兼容性。

[开发与测试](CONTRIBUTING.md) · [MIT 许可证](LICENSE) · [English README](README.en.md)
