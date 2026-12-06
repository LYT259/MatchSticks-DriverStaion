/* DSCoreFFI — C ABI over the DSCore Swift protocol core.
 * Hand-written reference header; the Rust side declares these externs directly.
 * All strings are UTF-8. Strings returned by the library are freed with ds_core_free_string.
 */
#ifndef DSCORE_FFI_H
#define DSCORE_FFI_H
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ds_core ds_core; /* opaque CoreBridge */

const char *ds_core_version(void); /* "0.1.0-ffi.0", valid for the process lifetime */
ds_core  *ds_core_new(void);       /* NULL on failure */
void      ds_core_free(ds_core *core);

/* protocol_kind: 0 = NI (roboRIO 1.0/2.0), 1 = MRC (SystemCore). manual_ip may be NULL/empty. */
int32_t   ds_core_configure(ds_core *core, int32_t team, const char *manual_ip, int32_t protocol_kind);
int32_t   ds_core_start(ds_core *core);
int32_t   ds_core_stop(ds_core *core);
int32_t   ds_core_refresh(ds_core *core);

/* Control intent. estop=1 latches E-Stop (until ds_core_clear_estop); estop=0 does not clear it.
 * mode: 0 teleop, 1 autonomous, 2 test. alliance: 0..5 (red1..red3, blue1..blue3).
 * Enable is refused while disconnected, E-Stop latched or watchdog tripped (see "enableRefused" in poll JSON). */
int32_t   ds_core_set_control(ds_core *core, uint8_t enabled, uint8_t estop, int32_t mode, int32_t alliance);
int32_t   ds_core_clear_estop(ds_core *core);                                  /* clears latch + sends restart-code pulse */
int32_t   ds_core_request(ds_core *core, uint8_t reboot_roborio, uint8_t restart_code);

/* Joystick snapshot as a JSON array: [{"axes":[..],"buttons":N,"buttonCount":N,"povs":[..],
 * "isXbox":b,"type":n,"name":"..","axisTypes":[..],"povCount":n}]. Returns -2 on bad JSON. */
int32_t   ds_core_push_joysticks(ds_core *core, const char *json);

/* UI liveness. Call every ~100 ms while the window is alive; silence > heartbeat limit trips the watchdog. */
int32_t   ds_core_heartbeat(ds_core *core);

/* Status since the last call as a JSON object (comm, control, robot, stats, watchdog, logs). Free with ds_core_free_string. */
char     *ds_core_poll_json(ds_core *core);
void      ds_core_free_string(char *s);

#ifdef __cplusplus
}
#endif
#endif
