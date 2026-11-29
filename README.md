# MatchSticks Driver Station

**English** | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station is a free, macOS-native **FRC driver station** for teams that want to drive their robot from a Mac. It talks to **roboRIO 1.0 and roboRIO 2.0** (the NI protocol) and, experimentally, to **SystemCore** (MRCCOMM V2), and it follows Apple's own design language — it feels like a Mac app, not a ported one.

[**Download the latest release**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**Star on GitHub**](https://github.com/LYT259/MatchSticks-DriverStaion) · [Report an issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **Practice Only.** Third-party driver stations are not allowed at official competitions (rules R710 / R901). MatchSticks Driver Station is a tool for practice, debugging and bench testing.

## Get started

1. **Download** the `.dmg` for macOS from the [Releases page](https://github.com/LYT259/MatchSticks-DriverStaion/releases) and drag **MatchSticks Driver Station** to **Applications**.
2. **Open it once.** On macOS 15 and later, confirm **System Settings → Privacy & Security → “Open Anyway”** (the app is distributed for free without notarization; this happens once per Mac).
3. **Connect to your robot.** Enter your team number, pick roboRIO or SystemCore, and allow **Local Network** access when macOS asks — if the robot cannot be reached, that permission is the first thing to check. No robot yet? Start the **built-in roboRIO simulator** from the Connection page and drive a virtual robot.

The interface is available in **Simplified Chinese and English**.

## What you can do

- **Drive** — Teleop / Autonomous / Test, Enable / Disable, **E-Stop** with the FMS foghorn sound, E-Stop reset, alliance station and match timer, remote **Reboot roboRIO** and **Restart Robot Code**.
- **Practise like a real match** — the Practice timeline replays the 2022–2026 match schedules with phase audio, adjustable segment lengths and A-Stop, so drivers can rehearse a full match without an FMS.
- **Connect anywhere** — roboRIO discovered over mDNS, static `10.T.E.2` or USB, or a manual IP; the radio (OM5P or third-party routers such as the Cudy TR1200) is probed before the robot; works behind Clash Verge system proxies and TUN mode without extra rules.
- **Use your own controller** — any HID joystick or gamepad (Attack3, Extreme 3D Pro, Xbox, PlayStation, Logitech, DireWolf 4 and more) with real controller artwork, live axes / buttons / POV, slot ordering and slot locking.
- **See what the robot sees** — a Robot page with link quality and packet loss, per-core CPU, memory, disk, CAN bus health, power faults and version info, plus history charts for battery voltage, CPU and link quality.
- **Read the robot** — the robot console, error messages and the DS event stream in one place.
- **Keep a record** — every connection writes `.dslog` and `.wpilog` files you can open directly in AdvantageScope; packet captures can be recorded and replayed against the simulator.
- **Stay safe** — Enable is refused while disconnected, E-Stop latched or the watchdog is tripped; the robot is disabled automatically if communication drops or the app freezes.
- **Mini Driver Station** — a small always-on-top window with status, Enable / Disable / E-Stop and battery, for a second screen.
- **Built-in WebUI** — `http://127.0.0.1:6768` on the Mac shows logs, settings and safety state from a browser.
- **Shortcuts** — `Space` E-Stop · `Enter` Disable · `[ + ] + \` Enable · `Esc + I` E-Stop reset · `F1` rescan controllers.

## Download

| Platform | Download |
| --- | --- |
| macOS 14+ (Apple Silicon and Intel) | `MatchSticks-DriverStaion-<version>.dmg` — universal, in the **Assets** section of each release |
| Windows | **Not available** — Windows is part of the automated test matrix only; there is no installable app |
| Linux | **Not available** — Linux is part of the automated test matrix only; there is no installable app |

Verify the download with the `SHA256SUMS` file from the same release (`shasum -a 256 -c SHA256SUMS`).

## How to update

- The app checks for updates on launch and **downloads new versions in the background**. A round download button appears in the toolbar; click it to see the progress from 0 % to 100 %, then click again to **restart and install**.
- Choose the **stable** or **beta** channel in Settings. Both channels read the same release feed; beta builds are only offered to beta-channel users.
- Restarting for an update is blocked while the robot is **enabled**, **connected** or the **E-Stop is latched** — the button explains why. There are no forced updates and no full-screen dialogs.
- If GitHub is unreachable (for example right after joining the robot's radio network), the app keeps retrying in the background and never gets in the way.
- **Coming from v0.1.0-alpha.7 or earlier?** The update signing key was rotated in November 2026, so those versions cannot verify new updates — install v0.1.0-beta.20261128.1 or later **manually once**; after that, in-app updates work again.

## Known issues & limitations

- **Practice only** — not for official competitions.
- **macOS only.** Windows and Linux are validated at the protocol-core level but have no installable app.
- **Real-robot bring-up is still in progress** — items such as physical controller rumble and the SystemCore camera stream are implemented on the protocol side and await bench verification (see the bench checklist in the repository).
- **In-app updates against the live GitHub feed have not yet been verified on a real client**; the Cloudflare mirror is not deployed yet. If an update does not appear, download the `.dmg` from the Releases page.

## Privacy

- The app runs entirely on your Mac. Robot connections, logs and captures stay on this computer.
- The only network traffic besides your robot is the **update check**, which downloads the release feed from GitHub. Nothing about your robot or team is uploaded.

## Documentation languages

The README and release notes are available in **English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) and עברית**. The app itself speaks **Simplified Chinese and English**.

## Feedback and support

- Found a bug or have an idea? Open an [issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues).
- If MatchSticks Driver Station helps your team, please [give it a Star](https://github.com/LYT259/MatchSticks-DriverStaion).

## For developers

Build instructions, the repository layout, the branch model, the three-platform validation gate and the release rules live in [docs/development.md](docs/development.md) and [docs/release-kit.md](docs/release-kit.md); architecture decisions are in [docs/decisions/](docs/decisions/).

## License & attribution

- License: **Apache-2.0** (see [LICENSE](LICENSE)).
- Protocol facts: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) and [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/).
- MatchSticks Driver Station is an independent project and is not affiliated with FIRST or Apple.
