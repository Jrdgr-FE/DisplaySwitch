# Contributing to DisplaySwitch

## Hardware reports

Include your Mac model, macOS build, monitor model, the port or dock in the signal path and whether DDC/CI is enabled on the monitor. Mention what you expected, what happened and whether the issue survives reconnecting. Reports in English and Chinese are welcome.

Please remove usernames, serial numbers, window titles, paths and workspace names from screenshots or diagnostics. Do not attach your configuration folder, complete display registry, or logs containing personal information. If a bug involves losing the last visible screen, describe the existing incident without repeating it.

## Build and test

Use a recent Apple Silicon Mac with Xcode Command Line Tools. The repository has no third-party Swift dependencies.

```sh
zsh build.sh --package
dist/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --unit-test
```

The build verifies the bundle, exercises the offline suite, checks the CLI symlink and verifies the unpacked ZIP. The default signing identity is ad hoc. An explicit `CODESIGN_IDENTITY` is optional for local builds. Keep signing files out of Git.

Run `dist/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --self-test-all` from a logged-in desktop session to check the current hardware and mounted SwiftUI views. This is separate from CI. For the optional `python3 Tests/verify-installed.py` check, first install the app, start it, and create the CLI link described in the [guide](docs/guide.md). These tools may print device names. Keep the output local or redact it.

## Where to make a change

| Area | Files |
| --- | --- |
| Menu bar, settings and HUD | `PopoverView.swift`, `Preferences.swift`, `OSDHUD.swift` |
| Display state, presets and safety checks | `DisplayManager.swift`, `DisplayPolicies.swift`, `TopologyCoordinator.swift` |
| Monitor identity, DDC and system interfaces | `DisplayIdentity.swift`, `HardwareServices.swift`, `DisplayPrivateBridge.h` |
| Power, window recovery and diagnostics | `PowerSchedule.swift`, `WindowServices.swift`, `RuntimeDiagnostics.swift` |
| CLI, hotkeys and local IPC | `MainAndCLI.swift`, `TopologyCommands.swift` |

Keep hardware writes off the main queue. Reject ambiguous DDC matches and recheck the visible display set before disconnecting a screen. Add offline coverage under `Tests/` for changed behavior. For a UI change, include a redacted screenshot. In the pull request, note which cases used simulation and which used physical hardware.
