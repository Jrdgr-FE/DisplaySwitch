<div align="center">

# DisplaySwitch

**Use your Mac’s brightness keys on an external monitor. Plug back in at your desk to restore its layout.**

[Download for Apple Silicon](https://github.com/Jrdgr-FE/DisplaySwitch/releases/latest)　·　[简体中文](README.md)　·　[Report compatibility](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose)

<sub>macOS 13+　·　Swift and SwiftUI　·　MIT　·　Simplified Chinese interface</sub>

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

## What you can do

- **Adjust the display under the pointer.** Use the keyboard brightness keys or scroll over the menu bar icon. On supported monitors, DisplaySwitch changes the backlight over DDC/CI. Your Mac’s ambient light sensor can also guide each external display with a separate brightness offset.
- **Work with the lid open and the laptop screen off.** Select a target under 键盘与快捷键, then press `⌃⌥⌘D`. DisplaySwitch checks for another visible screen before disabling one and attempts to wake the built-in display when you unplug. This changes the macOS display configuration. It does not cut power to the monitor.
- **Move between desks.** Save a layout under 工位与预设. Reconnecting the same displays restores their arrangement, modes and color temperature while keeping the current brightness. Manual presets also store brightness.
- **Tune the picture.** Open 更多调节 for [color temperature and ICC profiles](docs/assets/picture.png), [contrast and speaker volume](docs/assets/hardware.png), input switching and signal options. Hardware support varies by display, dock and cable.

## Install

DisplaySwitch targets Apple Silicon and macOS 13 or later. The current app interface is in Simplified Chinese.

1. Download the `macos-arm64.zip` archive from [Releases](https://github.com/Jrdgr-FE/DisplaySwitch/releases/latest). Extract it, move `DisplaySwitch.app` to Applications and open it.
2. Click the display icon in the menu bar. Click the gear or press `⌘,` while the panel is open.
3. Accessibility access is optional for panel use. Grant it in System Settings → Privacy & Security → Accessibility for background media keys and window recovery.

The prebuilt app is ad-hoc signed and has not been notarized by Apple. macOS may block it on first launch. Check the SHA-256 on the release page and review [Apple’s guidance](https://support.apple.com/en-us/102445), or build from source. A new build may require granting Accessibility access again.

## Build locally

Install recent Xcode Command Line Tools and run the following in a native arm64 terminal.

```sh
git clone https://github.com/Jrdgr-FE/DisplaySwitch.git
cd DisplaySwitch
zsh build.sh
open dist
```

The script signs and verifies the bundle and runs offline tests. Move the app to Applications when ready. To create a ZIP and checksum, use `zsh build.sh --package`. The script verifies the signature again after extraction.

## CLI

Launch the app first, then try these commands. The CLI shares state with the menu bar app over a local Unix socket.

```sh
app=/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch
"$app" status
"$app" doctor --json
"$app" power --json
"$app" --help
```

Use 全部点亮 in the panel to wake all displays while preserving tuning. The `restore` command also resets the color tables.

## Compatibility and privacy

DisplaySwitch works with physical displays. Some features use private macOS interfaces and may break across system releases. Local checks used a MacBook and one external monitor. Routing for two identical external displays is covered by simulations. Please [share your setup](https://github.com/Jrdgr-FE/DisplaySwitch/issues/new/choose) if you test other combinations.

No account is required. Preferences and saved window layouts live in `~/.config/display-switch/`. Layouts may contain window titles. Keep that directory private and redact identifiers from diagnostics before sharing. To uninstall, disable login launch, wake all screens, quit and remove the app.

[Contributing](CONTRIBUTING.md) · [MIT license](LICENSE)
