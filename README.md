# MatchSticks Driver Station

**English** | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

A free driver station for FRC teams that use a Mac. It talks to roboRIO 1.0 and 2.0 over the NI protocol, and experimentally to SystemCore (MRCCOMM V2). The interface follows Apple's design language and comes in Simplified Chinese and English.

[Download](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [Issues](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ Practice only. Third-party driver stations are not allowed at official competitions (R710 / R901).

## What it does

- Teleop, Autonomous and Test modes, Enable / Disable, E-Stop with the FMS foghorn, alliance station and match timer, remote reboot of the roboRIO or robot code.
- A Practice timeline that replays the 2022–2026 match schedules with phase audio, adjustable segments and A-Stop, so a driver can rehearse a full match without an FMS.
- Connection over mDNS, `10.T.E.2`, USB or a manual IP. The radio (OM5P, Cudy TR1200 and other third-party routers) is checked first. For the Cudy tutorial, leave Radio IP blank: the DS probes `10.T.E.1` and roboRIO uses `10.T.E.2` via IP/MAC binding. Works behind Clash Verge proxies and TUN without extra rules; see `docs/bench-checklist.md`.
- Any HID joystick or gamepad, with real controller artwork, live axes and buttons, slot ordering and slot locking.
- A Robot page with link quality, CPU, memory, disk, CAN health, power faults and history charts for battery, CPU and link quality.
- Robot console, error messages and DS events in one place. Every connection writes `.dslog` and `.wpilog` files that open in AdvantageScope.
- Enable is refused while disconnected, E-Stop latched, the watchdog tripped or the global stop listener unavailable. Enable and Practice require Input Monitoring. Losing permission or the listener, or entering Secure Event Input, disables outputs and stops Practice.
- A small always-on-top Mini Driver Station window, a local WebUI at `http://127.0.0.1:6768`, and the `[ + ] + \` Enable chord.
- While enabled or running Practice, Space E-Stops and Return or keypad Enter disables from any app, including while editing a field. Unfinished edits are not submitted.
- A built-in roboRIO simulator, so the whole flow works without a robot.

## Download

| Platform | Download |
| --- | --- |
| macOS 14+ (Apple Silicon and Intel) | `MatchSticks-DriverStaion-<version>.dmg`, universal, under Assets on each release |
| Windows | Not available. Windows is in the automated test matrix only. |
| Linux | Not available. Linux is in the automated test matrix only. |

Check the file against `SHA256SUMS` from the same release.

## Install

1. Open the `.dmg` and drag the app to Applications.
2. On macOS 15 or later, allow it once in System Settings → Privacy & Security → "Open Anyway". The app is free and not notarized.
3. Enter your team number, pick roboRIO or SystemCore, and allow Local Network access when asked. If the robot is not found, check that permission first.
4. Open Permissions & Help, allow Input Monitoring, then choose Check Again. Quit and reopen the app if the listener stays unavailable. Only automated loopback simulator probes are exempt; manual simulator connections also need this permission.

## Updates

The app checks GitHub on launch and downloads new versions in the background. While downloading, a small blue pill shows the percentage. A blue circle means the update is ready; click it once to restart and install. A lock appears while the robot is enabled, connected or the E-Stop is latched. Pick the stable or beta channel in Settings. If an update is ready when you quit, it installs on quit.

Versions up to v0.1.0-alpha.7 cannot verify the new update signature. Install v0.1.0-beta.20261128.1 or later by hand once; after that, in-app updates work again.

## Limits

- Not for official competitions.
- macOS only.
- Real-robot bring-up is still in progress; controller rumble and the SystemCore camera stream await bench verification.
- The stop keys and enable gates were verified by automated tests and the local simulator only. Real Input Monitoring prompts, real background key presses and real robot hardware have not been tested yet.
- In-app updates against the live GitHub feed have not been verified on a real client yet. If nothing shows up, download the `.dmg`.

## Privacy

Everything runs on your Mac. Robot connections, logs and captures stay there. Each enable run also saves a diagnostic log on your Mac, deleted after 14 days. The setting “Share diagnostic data” is off by default. If you turn it on, that log is uploaded to the developer after each enable run ends. It contains your team number and the robot's IP address, but no gamepad input or robot program output. The only other network traffic is the update check against GitHub.

## Languages

This README and the release notes come in English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) and עברית. The app itself is Simplified Chinese and English only.

## Developers

Build instructions, the branch model, the validation gate and the release rules are in [docs/development.md](docs/development.md) and [docs/release-kit.md](docs/release-kit.md).

## License

Apache-2.0. See [LICENSE](LICENSE). Protocol references: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md). Not affiliated with FIRST or Apple.
