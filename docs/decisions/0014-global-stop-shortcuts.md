# ADR 0014 · macOS global stop keys

The driver station needs a stop key while the operator is editing a field or looking at another application. Install a passive session key-down tap on the main run loop in common modes. Keep the AppKit local monitors for text editing and foreground commands. Only the permission button requests Input Monitoring.

| Key | Enabled or running Practice | Disabled, outside Practice |
| --- | --- | --- |
| Space | Latch E-Stop and cancel Practice | Local shortcut outside an editor |
| Return or keypad Enter | Disable and cancel Practice, including a countdown | Normal editing and submission in text fields |
| Backspace | A-Stop during enabled Autonomous | Normal editing |
| Enable chord, reset chord, F1 | Local shortcuts outside an editor | Local shortcuts outside an editor |

An idle station ignores stop keys from other apps. While driving, all delivered stop keys work with Shift, Caps Lock, Command, Control or Option. The passive tap leaves other apps' events intact. The local monitor consumes a stop and dismisses the field editor. Both paths share the native event timestamp and key code so one press causes one transition and one alarm, even when the global event arrives first.

The enable gate checks latched E-Stop, connection, heartbeat, then global stop readiness. Repeated enable requests are harmless while those conditions hold. The portable gate defaults to ready for existing callers. On macOS, readiness requires both Input Monitoring permission and an enabled event tap. On timeout or user-input deactivation, immediately re-enable the existing port and check the result. Failed recovery clears the outgoing enable bit, cancels Practice, logs the loss and blocks subsequent enables. Returning to the app or pressing Check Again can rebuild the tap. Recovery leaves a stopped robot disabled. macOS can suppress keyboard events while Secure Event Input is active even when a tap still appears enabled. Each active control snapshot checks the system flag and disarms before publishing. See [Apple TN2150](https://developer.apple.com/library/archive/technotes/tn2150/_index.html).

An AUTO_SIM session may enable without permission only when both the configured destination and the connected peer are loopback (127/8, ::1, localhost). A pending probe checks the destination again when it fires. Manual simulator sessions use the production gate. The permission badge always reports the actual state.

Automated tests use an injected tap and an unstarted network client. Installed-app TCC, real background delivery and inert hardware checks are tracked in the [bench checklist](../bench-checklist.md).
