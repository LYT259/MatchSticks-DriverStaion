/* MatchSticks Driver Station — Bluetooth Room Prototype C ABI (ADR-0030 Stage P1).
 *
 * Pure protocol/routing FFI over DSCore's Stage P0 Bluetooth engine (`BT-SAR`, UUIDv5, `RoomMeta`,
 * `MatchRoomBluetoothHostEngine`, `MatchRoomBluetoothClientEngine`).
 *
 * Safety boundary: ZERO robot-control, safety-gate, DSClient, or CoreBridge symbols.
 * Intended strictly for the standalone prototype crate (`crates/mds-ble`) and automated tests.
 */
#ifndef MDS_BLE_PROTO_FFI_H
#define MDS_BLE_PROTO_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    MDS_BLE_TOPOLOGY_HOST_PERIPHERAL = 0, /* Direction A: Host = Peripheral, Member = Central */
    MDS_BLE_TOPOLOGY_HOST_CENTRAL    = 1, /* Direction B: Host = Central, Member = Peripheral */
};

enum {
    MDS_BLE_ADAPTER_POWERED_ON   = 0,
    MDS_BLE_ADAPTER_POWERED_OFF  = 1,
    MDS_BLE_ADAPTER_UNAUTHORIZED = 2,
    MDS_BLE_ADAPTER_UNSUPPORTED  = 3,
};

enum {
    MDS_BLE_WRITE_ACCEPTED      = 0,
    MDS_BLE_WRITE_BACKPRESSURED = 1,
    MDS_BLE_WRITE_UNAVAILABLE   = 2,
};

enum {
    MDS_BLE_CHAR_ROOM_META      = 0,
    MDS_BLE_CHAR_CLIENT_TO_HOST = 1,
    MDS_BLE_CHAR_HOST_TO_CLIENT = 2,
};

/* Reason codes for mds_ble_*_on_scan_stopped: adapter is still PoweredOn, but scanning stopped. */
enum {
    MDS_BLE_SCAN_STOP_RESTART_BUDGET_EXHAUSTED = 0,
    MDS_BLE_SCAN_STOP_ABNORMAL                 = 1,
};

/* Reason codes for mds_ble_*_on_advertising_failed: start_advertising returned 1, then async build/start failed. */
enum {
    MDS_BLE_ADV_FAIL_GATT_SETUP           = 0,
    MDS_BLE_ADV_FAIL_START_ADVERTISING    = 1,
};

typedef struct mds_ble_host mds_ble_host_t;
typedef struct mds_ble_client mds_ble_client_t;

/* Callback types supplied by the platform Rust BLE I/O driver (`crates/mds-ble`). */
typedef uint8_t (*mds_ble_start_advertising_fn)(void *ctx, const char *service_uuid, const uint8_t *meta_bytes, size_t meta_len);
typedef void    (*mds_ble_stop_fn)(void *ctx);
typedef uint8_t (*mds_ble_start_scanning_fn)(void *ctx, const char *service_uuid);
typedef uint8_t (*mds_ble_peer_bool_fn)(void *ctx, uint64_t peer_id);
typedef void    (*mds_ble_peer_void_fn)(void *ctx, uint64_t peer_id);
typedef int32_t (*mds_ble_write_fragment_fn)(void *ctx, uint64_t peer_id, const uint8_t *bytes, size_t len);
typedef int32_t (*mds_ble_negotiated_mtu_fn)(void *ctx, uint64_t peer_id);
typedef void    (*mds_ble_json_callback_fn)(void *ctx, const char *json_utf8);

/* --- Discovery & RoomMeta pure helpers -------------------------------------------------------- */

int32_t mds_ble_service_uuid(const char *room_code, uint8_t topology, char *out_uuid, size_t out_cap);
int32_t mds_ble_characteristic_uuid(uint8_t kind, char *out_uuid, size_t out_cap);
int32_t mds_ble_encode_room_meta(uint8_t topology, const char *display_name, uint8_t *out_buf, size_t out_cap);
int32_t mds_ble_decode_room_meta(const uint8_t *data, size_t len, uint8_t *out_topology, char *out_name, size_t out_name_cap);

/* --- Host prototype engine -------------------------------------------------------------------- */

mds_ble_host_t *mds_ble_host_new(void *ctx, uint8_t topology, uint8_t can_active_disconnect, uint64_t seed,
                                 mds_ble_start_advertising_fn start_advertising,
                                 mds_ble_stop_fn stop_advertising,
                                 mds_ble_start_scanning_fn start_scanning,
                                 mds_ble_stop_fn stop_scanning,
                                 mds_ble_peer_bool_fn open_link,
                                 mds_ble_peer_void_fn close_link,
                                 mds_ble_write_fragment_fn write_fragment,
                                 mds_ble_negotiated_mtu_fn negotiated_mtu,
                                 mds_ble_json_callback_fn on_output_json,
                                 mds_ble_json_callback_fn on_event_json);
void            mds_ble_host_free(mds_ble_host_t *handle);
int32_t         mds_ble_host_create_room(mds_ble_host_t *handle, const char *name, char *out_code, size_t out_code_cap);
int32_t         mds_ble_host_set_ready(mds_ble_host_t *handle, uint8_t ready);
int32_t         mds_ble_host_set_duration(mds_ble_host_t *handle, uint8_t phase, int32_t seconds);
int32_t         mds_ble_host_start_match(mds_ble_host_t *handle);
int32_t         mds_ble_host_abort_match(mds_ble_host_t *handle);
int32_t         mds_ble_host_return_to_lobby(mds_ble_host_t *handle);
int32_t         mds_ble_host_close_room(mds_ble_host_t *handle);
int32_t         mds_ble_host_step(mds_ble_host_t *handle);

int32_t mds_ble_host_on_discover(mds_ble_host_t *handle, uint64_t peer_id, const uint8_t *meta_bytes, size_t meta_len);
int32_t mds_ble_host_on_connect(mds_ble_host_t *handle, uint64_t peer_id);
int32_t mds_ble_host_on_disconnect(mds_ble_host_t *handle, uint64_t peer_id);
int32_t mds_ble_host_on_fragment(mds_ble_host_t *handle, uint64_t peer_id, const uint8_t *bytes, size_t len);
int32_t mds_ble_host_on_ready_to_write(mds_ble_host_t *handle, uint64_t peer_id);
int32_t mds_ble_host_on_adapter_state(mds_ble_host_t *handle, uint8_t state);
int32_t mds_ble_host_on_scan_stopped(mds_ble_host_t *handle, uint8_t reason_code);
int32_t mds_ble_host_on_advertising_failed(mds_ble_host_t *handle, uint8_t reason_code);
char   *mds_ble_host_status_json(mds_ble_host_t *handle);

/* --- Client prototype engine ------------------------------------------------------------------ */

mds_ble_client_t *mds_ble_client_new(void *ctx, uint8_t topology, uint64_t seed,
                                     mds_ble_start_advertising_fn start_advertising,
                                     mds_ble_stop_fn stop_advertising,
                                     mds_ble_start_scanning_fn start_scanning,
                                     mds_ble_stop_fn stop_scanning,
                                     mds_ble_peer_bool_fn open_link,
                                     mds_ble_peer_void_fn close_link,
                                     mds_ble_write_fragment_fn write_fragment,
                                     mds_ble_negotiated_mtu_fn negotiated_mtu,
                                     mds_ble_json_callback_fn on_output_json,
                                     mds_ble_json_callback_fn on_event_json);
void              mds_ble_client_free(mds_ble_client_t *handle);
int32_t           mds_ble_client_start_discovery(mds_ble_client_t *handle, const char *room_code, const char *display_name);
int32_t           mds_ble_client_stop_discovery(mds_ble_client_t *handle);
int32_t           mds_ble_client_join(mds_ble_client_t *handle, const char *room_code, const char *name, uint64_t target_peer_id);
int32_t           mds_ble_client_set_ready(mds_ble_client_t *handle, uint8_t ready);
int32_t           mds_ble_client_leave(mds_ble_client_t *handle);
int32_t           mds_ble_client_attempt_reconnect(mds_ble_client_t *handle);
int32_t           mds_ble_client_step(mds_ble_client_t *handle);

int32_t mds_ble_client_on_discover(mds_ble_client_t *handle, uint64_t peer_id, const uint8_t *meta_bytes, size_t meta_len);
int32_t mds_ble_client_on_connect(mds_ble_client_t *handle, uint64_t peer_id);
/* peer_id identifies the disconnected peer; pass 0 when unspecified. reason_code: 0=peerDisconnected, 1=explicitDisconnect. */
int32_t mds_ble_client_on_disconnect(mds_ble_client_t *handle, uint64_t peer_id, uint8_t reason_code);
int32_t mds_ble_client_on_fragment(mds_ble_client_t *handle, uint64_t peer_id, const uint8_t *bytes, size_t len);
int32_t mds_ble_client_on_ready_to_write(mds_ble_client_t *handle);
int32_t mds_ble_client_on_adapter_state(mds_ble_client_t *handle, uint8_t state);
int32_t mds_ble_client_on_scan_stopped(mds_ble_client_t *handle, uint8_t reason_code);
int32_t mds_ble_client_on_advertising_failed(mds_ble_client_t *handle, uint8_t reason_code);
char   *mds_ble_client_status_json(mds_ble_client_t *handle);

/* Free any heap UTF-8 string returned by mds_ble_*_status_json. */
void mds_ble_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif /* MDS_BLE_PROTO_FFI_H */
