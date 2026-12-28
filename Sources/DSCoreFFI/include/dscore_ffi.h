/* DSCoreFFI — C ABI over the DSCore Swift protocol core.
 * Hand-written reference header; the Rust side declares these externs directly.
 * All strings are UTF-8. Strings returned by the library are freed with ds_core_free_string.
 *
 * Return codes:  0 = applied / ok
 *               -1 = NULL core or internal failure
 *               -2 = argument could not be parsed (bad JSON, unknown enum value), or Practice cannot start
 *               -3 = refused by a backend safety lock (robot enabled or Practice in progress)
 */
#ifndef DSCORE_FFI_H
#define DSCORE_FFI_H
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ds_core ds_core; /* opaque CoreBridge */

const char *ds_core_version(void); /* "0.2.0-ffi.0", valid for the process lifetime */
ds_core  *ds_core_new(void);       /* NULL on failure */
void      ds_core_free(ds_core *core);

/* protocol_kind: 0 = NI (roboRIO 1.0/2.0), 1 = MRC (SystemCore). manual_ip may be NULL/empty.
 * Returns -3 while the robot is enabled or a Practice is running (runtime config lock). */
int32_t   ds_core_configure(ds_core *core, int32_t team, const char *manual_ip, int32_t protocol_kind);
int32_t   ds_core_start(ds_core *core);
/* Disables first (lifecycle boundary: abort Practice, neutral joysticks, final disable frames), then stops. */
int32_t   ds_core_stop(ds_core *core);
int32_t   ds_core_refresh(ds_core *core);

/* Control intent. estop=1 latches E-Stop (until ds_core_clear_estop); estop=0 does not clear it.
 * mode: 0 teleoperated, 1 test, 2 autonomous. alliance: 0..5 (red1..red3, blue1..blue3).
 * Enabling is refused while disconnected, E-Stop latched, watchdog tripped, the global stop listener is
 * not ready, or the robot reports E-Stop. See "enableRefusal" / "canEnable" in the poll JSON: the front
 * end must read those instead of recomputing the gate locally.
 * Changing the mode disables first; the same call never re-enables in the new mode.
 * Changing the alliance is refused while enabled or practicing; a refused mode / alliance change does not
 * count as a disable request, so it does not abort a Practice in its delay phase. */
int32_t   ds_core_set_control(ds_core *core, uint8_t enabled, uint8_t estop, int32_t mode, int32_t alliance);

/* Explicit E-Stop reset (separate control or the Esc+I chord): clears the latch, then sends the
 * restart-code pulse. Nothing else clears the latch — not a repeated E-Stop intent. */
int32_t   ds_core_clear_estop(ds_core *core);

/* Maintenance requests. Returns -3 while enabled / practicing or while disconnected. */
int32_t   ds_core_request(ds_core *core, uint8_t reboot_roborio, uint8_t restart_code);

/* Joystick snapshot as a JSON array: [{"axes":[..],"buttons":N,"buttonCount":N,"povs":[..],
 * "isXbox":b,"type":n,"name":"..","axisTypes":[..],"povCount":n}]. Returns -2 on bad JSON.
 * The wire format always carries 6 slots: unused slots are neutral data with a type = -1 descriptor,
 * sticks beyond slot 5 are dropped. "joystickCount" in the poll JSON is the real stick count. */
int32_t   ds_core_push_joysticks(ds_core *core, const char *json);

/* Front-end UI-thread liveness. Called by the webview's own timer through the shell's heartbeat command;
 * the shell's background threads must never call it. Silence > 200 ms trips the watchdog: the bridge
 * disables, aborts Practice and refuses enabling until the heartbeats return. */
int32_t   ds_core_heartbeat(ds_core *core);

/* --- Shell safety parity (ADR-0021) ------------------------------------------------------------- */

/* Global stop listener state reported by the shell (values: CoreBridge.GlobalStopState).
 * 0 ready, 1 permissionRequired, 2 listenerUnavailable, 3 secureInput, 4 notSupported, 5 notReported.
 * Unless ready, enabling is refused. The only exemption is an explicit loopback probe session whose
 * manual IP and connected peer are both loopback addresses. Losing readiness while driving disables. */
int32_t   ds_core_set_global_stop_state(ds_core *core, int32_t state);

/* Loopback probe session switch. Shell smoke driver only; never exposed to the front end as a command. */
int32_t   ds_core_set_probe_session(ds_core *core, uint8_t enabled);

/* Lifecycle boundary reported by the shell (values: CoreBridge.LifecycleReason).
 * 0 appQuit, 1 systemSleep, 2 screenLocked, 3 userSwitch, 4 displaySleep, 5 windowClosed.
 * Unconditionally disables, aborts Practice, neutralises the joysticks and sends final disable frames. */
int32_t   ds_core_lifecycle_disable(ds_core *core, int32_t reason);

/* Shell lifecycle monitor state for diagnostics (0 active, 1 unavailable). */
int32_t   ds_core_set_lifecycle_monitor(ds_core *core, int32_t state);

/* Stop keys observed by the shell. key: 1 Space (E-Stop), 2 Enter (disable), 3 Backspace (Autonomous Stop).
 * source: 0 = the focused webview, 1 = the global read-only listener.
 * Returns 1 if handled, 0 if ignored by the current state (global keys while idle; foreground keys in a
 * text field or with Cmd/Ctrl/Option while idle), -2 on an unknown key or source.
 * The action is applied in the bridge directly; it does not depend on the front-end thread. */
int32_t   ds_core_trigger_estop(ds_core *core);
int32_t   ds_core_trigger_disable(ds_core *core);
int32_t   ds_core_trigger_autonomous_stop(ds_core *core);
int32_t   ds_core_stop_key(ds_core *core, int32_t key, int32_t source, uint8_t text_focused, uint8_t command_modified);

/* --- Multi-player practice room (ADR-0024) ------------------------------------------------------ */

/* One entry point for every room command (hosting, discovery, joining, stations, edit grants, durations,
 * Ready, start / abort / return / close, status). `operation` is one of MatchRoomBridge.Operation;
 * `arguments_json` is a UTF-8 JSON object. The result is a UTF-8 JSON object {ok, code, detail, room, ...}
 * that the caller frees with ds_core_free_string; it is NULL only when `core` is NULL.
 * A missing operation or a body that is not a JSON object yields {ok:false, code:...}, never NULL.
 * Room commands never enable a robot: enabling happens only in CoreBridge when the local SafetyGate allows it
 * at the unified start instant, and only while the operator's Ready consent stands. */
char     *ds_core_room_call(ds_core *core, const char *operation, const char *arguments_json);

/* Read-only ADR-0031 P5 room status contract JSON (schemaVersion = 2; matches room.view in poll JSON).
 * Returns owned UTF-8 JSON freed by ds_core_free_string, or NULL when `core` is NULL. */
char     *ds_core_room_view_json(ds_core *core);

/* Trusted desktop operator only (ADR-0025). Never forward requests from the CLI.
 * Returns owned UTF-8 JSON {ok,data|error}, NULL for a null handle. */
char     *ds_core_ai_call(ds_core *core, const char *operation, const char *arguments_json);

/* Practice sequencer. Starting is refused (-2, reason in "practiceRefusal") unless idle, not enabled and
 * the enable gate currently allows enabling. */
int32_t   ds_core_practice_start(ds_core *core, const char *json);   /* -2 bad json / refused */
int32_t   ds_core_practice_stop(ds_core *core);                      /* A-Stop */
const char *ds_core_practice_presets_json(void);                     /* valid for the process lifetime */

/* Status since the last call as a JSON object (comm, control, robot, stats, watchdog, safety gate, logs).
 * Free with ds_core_free_string. */
char     *ds_core_poll_json(ds_core *core);
void      ds_core_free_string(char *s);

#ifdef __cplusplus
}
#endif
#endif
