// Thin Objective-C CoreBluetooth bridge for MatchSticks Driver Station Stage P1 prototype (ADR-0030).
// Supports both BLE Peripheral (Direction A host / Direction B client) and BLE Central
// (Direction A client / Direction B host) over a dedicated serial dispatch queue (no AppKit RunLoop needed).

#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <string.h>

typedef void (*mds_cb_state_fn)(void *ctx, uint8_t state);
typedef void (*mds_cb_discover_fn)(void *ctx, uint64_t peer_id, const uint8_t *meta, size_t meta_len, int16_t rssi);
typedef void (*mds_cb_connect_fn)(void *ctx, uint64_t peer_id, int32_t mtu_payload);
typedef void (*mds_cb_disconnect_fn)(void *ctx, uint64_t peer_id, const char *reason);
typedef void (*mds_cb_fragment_fn)(void *ctx, uint64_t peer_id, const uint8_t *bytes, size_t len);
typedef void (*mds_cb_ready_fn)(void *ctx, uint64_t peer_id);
typedef void (*mds_cb_log_fn)(void *ctx, const char *msg);

static uint8_t map_cb_state(CBManagerState s) {
    switch (s) {
        case CBManagerStatePoweredOn:    return 0;
        case CBManagerStatePoweredOff:   return 1;
        case CBManagerStateUnauthorized: return 2;
        case CBManagerStateUnsupported:  return 3;
        default:                         return 1; // Unknown / Resetting treated fail-closed as PoweredOff
    }
}

static int32_t clamp_payload(NSUInteger raw) {
    if (raw < 20) return 20;
    if (raw > 512) return 512;
    return (int32_t)raw;
}

// ============================================================================
// Probe helper (read-only state check, never shows system power alert)
// ============================================================================

@interface MDSBleProbeDelegate : NSObject <CBCentralManagerDelegate>
@property (nonatomic, strong) dispatch_semaphore_t sem;
@property (nonatomic, assign) CBManagerState finalState;
@property (nonatomic, assign) BOOL resolved;
@end

@implementation MDSBleProbeDelegate
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    CBManagerState st = central.state;
    if (st != CBManagerStateUnknown && st != CBManagerStateResetting) {
        self.finalState = st;
        self.resolved = YES;
        dispatch_semaphore_signal(self.sem);
    }
}
@end

uint8_t mds_cb_probe_state(int32_t *out_auth_raw) {
    @autoreleasepool {
        if (out_auth_raw) {
            *out_auth_raw = (int32_t)[CBManager authorization];
        }
        MDSBleProbeDelegate *delegate = [[MDSBleProbeDelegate alloc] init];
        delegate.sem = dispatch_semaphore_create(0);
        delegate.finalState = CBManagerStateUnknown;
        dispatch_queue_t q = dispatch_queue_create("org.ghfrc.matchsticks.ble-probe", DISPATCH_QUEUE_SERIAL);
        CBCentralManager *cm = [[CBCentralManager alloc] initWithDelegate:delegate
                                                                    queue:q
                                                                  options:@{ CBCentralManagerOptionShowPowerAlertKey: @NO }];
        dispatch_semaphore_wait(delegate.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)));
        CBManagerState st = delegate.resolved ? delegate.finalState : cm.state;
        cm.delegate = nil;
        return map_cb_state(st);
    }
}

// ============================================================================
// Main CoreBluetooth Driver (Peripheral or Central)
// ============================================================================

@interface MDSBlePeerRecord : NSObject
@property (nonatomic, assign) uint64_t peerId;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) CBCharacteristic *metaChar;
@property (nonatomic, strong) CBCharacteristic *writeChar;
@property (nonatomic, strong) CBCharacteristic *notifyChar;
@property (nonatomic, assign) int16_t rssi;
@property (nonatomic, assign) BOOL metaDelivered;
@property (nonatomic, assign) BOOL wantOpenLink;
@property (nonatomic, assign) BOOL notifyActive;
@property (nonatomic, assign) BOOL inFlightWrite;
@property (nonatomic, assign) int32_t mtuPayload;
@end

@implementation MDSBlePeerRecord
@end

@interface MDSBleMacController : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate>
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL isPeripheral;
@property (nonatomic, assign) void *ctx;
@property (nonatomic, assign) mds_cb_state_fn onState;
@property (nonatomic, assign) mds_cb_discover_fn onDiscover;
@property (nonatomic, assign) mds_cb_connect_fn onConnect;
@property (nonatomic, assign) mds_cb_disconnect_fn onDisconnect;
@property (nonatomic, assign) mds_cb_fragment_fn onFragment;
@property (nonatomic, assign) mds_cb_ready_fn onReady;
@property (nonatomic, assign) mds_cb_log_fn onLog;

@property (nonatomic, strong) CBUUID *metaUUID;
@property (nonatomic, strong) CBUUID *outboundUUID;
@property (nonatomic, strong) CBUUID *inboundUUID;
@property (nonatomic, assign) uint8_t adapterState;

// Peripheral mode state
@property (nonatomic, strong) CBPeripheralManager *peripheralManager;
@property (nonatomic, strong) CBUUID *pendingAdvServiceUUID;
@property (nonatomic, strong) NSData *metaData;
@property (nonatomic, strong) CBMutableService *publishedService;
@property (nonatomic, strong) CBMutableCharacteristic *pmMetaChar;
@property (nonatomic, strong) CBMutableCharacteristic *pmInboundChar;
@property (nonatomic, strong) CBMutableCharacteristic *pmOutboundChar;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *centralUuidToPeerId;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, CBCentral *> *peerIdToCentral;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *peerIdToMtu;

// Central mode state
@property (nonatomic, strong) CBCentralManager *centralManager;
@property (nonatomic, strong) CBUUID *targetScanServiceUUID;
@property (nonatomic, assign) BOOL wantScanning;
@property (nonatomic, strong) NSMutableDictionary<NSString *, MDSBlePeerRecord *> *periphUuidToRecord;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, MDSBlePeerRecord *> *peerIdToRecord;
@property (nonatomic, assign) uint64_t nextPeerId;
@property (nonatomic, assign) BOOL shuttingDown;
@end

@implementation MDSBleMacController

- (void)emitLog:(NSString *)msg {
    if (self.onLog && !self.shuttingDown) {
        self.onLog(self.ctx, msg.UTF8String);
    }
}

- (instancetype)initWithPeripheral:(BOOL)isPeripheral
                          metaUUID:(NSString *)metaUUID
                      outboundUUID:(NSString *)outboundUUID
                       inboundUUID:(NSString *)inboundUUID
                               ctx:(void *)ctx
                           onState:(mds_cb_state_fn)onState
                        onDiscover:(mds_cb_discover_fn)onDiscover
                         onConnect:(mds_cb_connect_fn)onConnect
                      onDisconnect:(mds_cb_disconnect_fn)onDisconnect
                        onFragment:(mds_cb_fragment_fn)onFragment
                           onReady:(mds_cb_ready_fn)onReady
                             onLog:(mds_cb_log_fn)onLog {
    self = [super init];
    if (!self) return nil;
    _queue = dispatch_queue_create("org.ghfrc.matchsticks.ble-driver", DISPATCH_QUEUE_SERIAL);
    _isPeripheral = isPeripheral;
    _metaUUID = [CBUUID UUIDWithString:metaUUID];
    _outboundUUID = [CBUUID UUIDWithString:outboundUUID];
    _inboundUUID = [CBUUID UUIDWithString:inboundUUID];
    _ctx = ctx;
    _onState = onState;
    _onDiscover = onDiscover;
    _onConnect = onConnect;
    _onDisconnect = onDisconnect;
    _onFragment = onFragment;
    _onReady = onReady;
    _onLog = onLog;
    _adapterState = 1;
    _nextPeerId = 10;
    _centralUuidToPeerId = [NSMutableDictionary dictionary];
    _peerIdToCentral = [NSMutableDictionary dictionary];
    _peerIdToMtu = [NSMutableDictionary dictionary];
    _periphUuidToRecord = [NSMutableDictionary dictionary];
    _peerIdToRecord = [NSMutableDictionary dictionary];

    dispatch_semaphore_t readySem = dispatch_semaphore_create(0);
    __block BOOL signaled = NO;

    if (isPeripheral) {
        _peripheralManager = [[CBPeripheralManager alloc] initWithDelegate:self
                                                                     queue:_queue
                                                                   options:@{ CBPeripheralManagerOptionShowPowerAlertKey: @NO }];
    } else {
        _centralManager = [[CBCentralManager alloc] initWithDelegate:self
                                                               queue:_queue
                                                             options:@{ CBCentralManagerOptionShowPowerAlertKey: @NO }];
    }

    // Brief bounded wait (up to 1.5s) so initial adapterState reflects real CoreBluetooth state before caller creates room.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), _queue, ^{
        if (!signaled && self.adapterState != 1) {
            signaled = YES;
            dispatch_semaphore_signal(readySem);
        }
    });
    for (int i = 0; i < 15; i++) {
        __block CBManagerState rawState = CBManagerStateUnknown;
        dispatch_sync(_queue, ^{
            rawState = isPeripheral ? self.peripheralManager.state : self.centralManager.state;
            if (rawState != CBManagerStateUnknown && rawState != CBManagerStateResetting) {
                self.adapterState = map_cb_state(rawState);
            }
        });
        if (rawState != CBManagerStateUnknown && rawState != CBManagerStateResetting) {
            break;
        }
        [NSThread sleepForTimeInterval:0.1];
    }
    return self;
}

// ----------------------------------------------------------------------------
// Peripheral Manager (GATT Server)
// ----------------------------------------------------------------------------

- (void)publishServiceIfReady {
    if (!self.isPeripheral || !self.pendingAdvServiceUUID || self.adapterState != 0) return;
    if (self.publishedService) {
        [self.peripheralManager stopAdvertising];
        [self.peripheralManager removeAllServices];
        self.publishedService = nil;
    }

    CBMutableCharacteristic *metaChar = [[CBMutableCharacteristic alloc]
        initWithType:self.metaUUID
          properties:CBCharacteristicPropertyRead
               value:nil
         permissions:CBAttributePermissionsReadable];
    CBMutableCharacteristic *inChar = [[CBMutableCharacteristic alloc]
        initWithType:self.inboundUUID
          properties:(CBCharacteristicPropertyWrite | CBCharacteristicPropertyWriteWithoutResponse)
               value:nil
         permissions:CBAttributePermissionsWriteable];
    CBMutableCharacteristic *outChar = [[CBMutableCharacteristic alloc]
        initWithType:self.outboundUUID
          properties:CBCharacteristicPropertyNotify
               value:nil
         permissions:CBAttributePermissionsReadable];

    CBMutableService *service = [[CBMutableService alloc] initWithType:self.pendingAdvServiceUUID primary:YES];
    service.characteristics = @[metaChar, inChar, outChar];
    self.pmMetaChar = metaChar;
    self.pmInboundChar = inChar;
    self.pmOutboundChar = outChar;
    self.publishedService = service;
    [self.peripheralManager addService:service];
}

- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)peripheral {
    uint8_t st = map_cb_state(peripheral.state);
    self.adapterState = st;
    [self emitLog:[NSString stringWithFormat:@"macOS CBPeripheralManager state=%ld mapped=%u", (long)peripheral.state, st]];
    if (self.onState && !self.shuttingDown) {
        self.onState(self.ctx, st);
    }
    if (st == 0 && self.pendingAdvServiceUUID) {
        [self publishServiceIfReady];
    }
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral didAddService:(CBService *)service error:(NSError *)error {
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS didAddService error: %@", error.localizedDescription]];
        return;
    }
    [self emitLog:[NSString stringWithFormat:@"macOS GATT service added: %@, starting advertising", service.UUID.UUIDString]];
    [peripheral startAdvertising:@{ CBAdvertisementDataServiceUUIDsKey: @[service.UUID] }];
}

- (void)peripheralManagerDidStartAdvertising:(CBPeripheralManager *)peripheral error:(NSError *)error {
    (void)peripheral;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS startAdvertising error: %@", error.localizedDescription]];
    } else {
        [self emitLog:@"macOS BLE advertising active (Legacy 128-bit Service UUID)"];
    }
}

- (uint64_t)peerIdForCentral:(CBCentral *)central {
    NSString *key = central.identifier.UUIDString;
    NSNumber *existing = self.centralUuidToPeerId[key];
    if (existing) return existing.unsignedLongLongValue;
    uint64_t assigned = self.nextPeerId++;
    self.centralUuidToPeerId[key] = @(assigned);
    return assigned;
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral central:(CBCentral *)central didSubscribeToCharacteristic:(CBCharacteristic *)characteristic {
    (void)peripheral;
    if (![characteristic.UUID isEqual:self.outboundUUID]) return;
    uint64_t pid = [self peerIdForCentral:central];
    int32_t mtu = clamp_payload(central.maximumUpdateValueLength);
    self.peerIdToCentral[@(pid)] = central;
    self.peerIdToMtu[@(pid)] = @(mtu);
    [self emitLog:[NSString stringWithFormat:@"macOS peripheral subscribed peer=%llu central=%@ maxUpdate=%luB",
                   pid, central.identifier.UUIDString, (unsigned long)central.maximumUpdateValueLength]];
    if (self.onConnect && !self.shuttingDown) {
        self.onConnect(self.ctx, pid, mtu);
    }
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral central:(CBCentral *)central didUnsubscribeFromCharacteristic:(CBCharacteristic *)characteristic {
    (void)peripheral;
    if (![characteristic.UUID isEqual:self.outboundUUID]) return;
    NSNumber *existing = self.centralUuidToPeerId[central.identifier.UUIDString];
    if (!existing) return;
    uint64_t pid = existing.unsignedLongLongValue;
    [self.peerIdToCentral removeObjectForKey:existing];
    [self.peerIdToMtu removeObjectForKey:existing];
    [self emitLog:[NSString stringWithFormat:@"macOS peripheral unsubscribed peer=%llu", pid]];
    if (self.onDisconnect && !self.shuttingDown) {
        self.onDisconnect(self.ctx, pid, "central unsubscribed");
    }
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral didReceiveReadRequest:(CBATTRequest *)request {
    if ([request.characteristic.UUID isEqual:self.metaUUID] && self.metaData) {
        if (request.offset > self.metaData.length) {
            [peripheral respondToRequest:request withResult:CBATTErrorInvalidOffset];
            return;
        }
        request.value = [self.metaData subdataWithRange:NSMakeRange(request.offset, self.metaData.length - request.offset)];
        [peripheral respondToRequest:request withResult:CBATTErrorSuccess];
        return;
    }
    [peripheral respondToRequest:request withResult:CBATTErrorRequestNotSupported];
}

- (void)peripheralManager:(CBPeripheralManager *)peripheral didReceiveWriteRequests:(NSArray<CBATTRequest *> *)requests {
    for (CBATTRequest *req in requests) {
        if (![req.characteristic.UUID isEqual:self.inboundUUID]) {
            [peripheral respondToRequest:requests.firstObject withResult:CBATTErrorRequestNotSupported];
            return;
        }
    }
    // Respond once for the first request per CoreBluetooth API contract.
    [peripheral respondToRequest:requests.firstObject withResult:CBATTErrorSuccess];

    for (CBATTRequest *req in requests) {
        if (!req.value || req.value.length == 0) continue;
        uint64_t pid = [self peerIdForCentral:req.central];
        if (!self.peerIdToCentral[@(pid)]) {
            self.peerIdToCentral[@(pid)] = req.central;
            self.peerIdToMtu[@(pid)] = @(clamp_payload(req.central.maximumUpdateValueLength));
        }
        if (self.onFragment && !self.shuttingDown) {
            self.onFragment(self.ctx, pid, (const uint8_t *)req.value.bytes, req.value.length);
        }
    }
}

- (void)peripheralManagerIsReadyToUpdateSubscribers:(CBPeripheralManager *)peripheral {
    (void)peripheral;
    NSArray<NSNumber *> *peers = [self.peerIdToCentral.allKeys copy];
    for (NSNumber *pid in peers) {
        if (self.onReady && !self.shuttingDown) {
            self.onReady(self.ctx, pid.unsignedLongLongValue);
        }
    }
}

// ----------------------------------------------------------------------------
// Central Manager (GATT Client)
// ----------------------------------------------------------------------------

- (void)startScanIfReady {
    if (self.isPeripheral || !self.wantScanning || !self.targetScanServiceUUID || self.adapterState != 0) return;
    [self emitLog:[NSString stringWithFormat:@"macOS CBCentralManager scanning for service %@", self.targetScanServiceUUID.UUIDString]];
    [self.centralManager scanForPeripheralsWithServices:@[self.targetScanServiceUUID]
                                                options:@{ CBCentralManagerScanOptionAllowDuplicatesKey: @NO }];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    uint8_t st = map_cb_state(central.state);
    self.adapterState = st;
    [self emitLog:[NSString stringWithFormat:@"macOS CBCentralManager state=%ld mapped=%u", (long)central.state, st]];
    if (self.onState && !self.shuttingDown) {
        self.onState(self.ctx, st);
    }
    if (st == 0 && self.wantScanning) {
        [self startScanIfReady];
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    (void)advertisementData;
    NSString *key = peripheral.identifier.UUIDString;
    MDSBlePeerRecord *rec = self.periphUuidToRecord[key];
    if (!rec) {
        rec = [[MDSBlePeerRecord alloc] init];
        rec.peerId = self.nextPeerId++;
        rec.peripheral = peripheral;
        rec.mtuPayload = 20;
        self.periphUuidToRecord[key] = rec;
        self.peerIdToRecord[@(rec.peerId)] = rec;
    }
    rec.rssi = RSSI ? (int16_t)RSSI.shortValue : 0;
    if (peripheral.state == CBPeripheralStateDisconnected) {
        peripheral.delegate = self;
        [self emitLog:[NSString stringWithFormat:@"macOS discovered matching BLE peripheral peer=%llu id=%@ rssi=%d, connecting to read RoomMeta",
                       rec.peerId, key, rec.rssi]];
        [central connectPeripheral:peripheral options:nil];
    }
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    peripheral.delegate = self;
    [self emitLog:[NSString stringWithFormat:@"macOS connected peer=%llu, discovering service %@",
                   rec.peerId, self.targetScanServiceUUID.UUIDString]];
    [peripheral discoverServices:@[self.targetScanServiceUUID]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central;
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    BOOL shouldNotify = rec.wantOpenLink;
    rec.notifyActive = NO;
    rec.wantOpenLink = NO;
    rec.inFlightWrite = NO;
    rec.metaChar = nil;
    rec.writeChar = nil;
    rec.notifyChar = nil;
    rec.metaDelivered = NO;
    [self emitLog:[NSString stringWithFormat:@"macOS failed to connect peer=%llu: %@", rec.peerId, error.localizedDescription]];
    if (shouldNotify && self.onDisconnect && !self.shuttingDown) {
        self.onDisconnect(self.ctx, rec.peerId, error ? error.localizedDescription.UTF8String : "connect failed");
    }
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central;
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    BOOL wasActive = rec.notifyActive || rec.wantOpenLink;
    rec.notifyActive = NO;
    rec.wantOpenLink = NO;
    rec.inFlightWrite = NO;
    rec.metaChar = nil;
    rec.writeChar = nil;
    rec.notifyChar = nil;
    rec.metaDelivered = NO;
    [self emitLog:[NSString stringWithFormat:@"macOS disconnected peer=%llu err=%@", rec.peerId, error.localizedDescription]];
    if (wasActive && self.onDisconnect && !self.shuttingDown) {
        self.onDisconnect(self.ctx, rec.peerId, error ? error.localizedDescription.UTF8String : "peripheral disconnected");
    }
}

- (void)failOpenLinkIfRequested:(MDSBlePeerRecord *)rec peripheral:(CBPeripheral *)peripheral detail:(NSString *)detail {
    if (!rec.wantOpenLink) return;
    rec.wantOpenLink = NO;
    rec.notifyActive = NO;
    [self.centralManager cancelPeripheralConnection:peripheral];
    if (self.onDisconnect && !self.shuttingDown) {
        self.onDisconnect(self.ctx, rec.peerId, detail.UTF8String);
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS didDiscoverServices error: %@", error.localizedDescription]];
        [self failOpenLinkIfRequested:rec peripheral:peripheral detail:[NSString stringWithFormat:@"service discovery failed: %@", error.localizedDescription]];
        return;
    }
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID isEqual:self.targetScanServiceUUID]) {
            [peripheral discoverCharacteristics:@[self.metaUUID, self.outboundUUID, self.inboundUUID] forService:svc];
            return;
        }
    }
    if (rec.wantOpenLink) {
        [self failOpenLinkIfRequested:rec peripheral:peripheral detail:@"target service not found"];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS didDiscoverCharacteristics error: %@", error.localizedDescription]];
        [self failOpenLinkIfRequested:rec peripheral:peripheral detail:[NSString stringWithFormat:@"characteristic discovery failed: %@", error.localizedDescription]];
        return;
    }
    for (CBCharacteristic *ch in service.characteristics) {
        if ([ch.UUID isEqual:self.metaUUID]) rec.metaChar = ch;
        else if ([ch.UUID isEqual:self.outboundUUID]) rec.writeChar = ch;
        else if ([ch.UUID isEqual:self.inboundUUID]) rec.notifyChar = ch;
    }
    if (rec.wantOpenLink && !rec.notifyChar) {
        [self failOpenLinkIfRequested:rec peripheral:peripheral detail:@"notify characteristic not found"];
        return;
    }
    // 先读 RoomMeta（若本扫描会话还没读过），读完在 didUpdateValueForCharacteristic 里再补订阅 notify（#602）；
    // 若 metaDelivered 已为真则直接订阅。这样 open_link 撞上在途元数据读取也不会漏掉 setNotifyValue。
    if (rec.metaChar && !rec.metaDelivered) {
        [peripheral readValueForCharacteristic:rec.metaChar];
        return;
    }
    if (rec.wantOpenLink && rec.notifyChar && !rec.notifyActive) {
        [peripheral setNotifyValue:YES forCharacteristic:rec.notifyChar];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec) return;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS didUpdateValue error: %@", error.localizedDescription]];
        [self failOpenLinkIfRequested:rec peripheral:peripheral detail:[NSString stringWithFormat:@"RoomMeta read failed: %@", error.localizedDescription]];
        return;
    }
    NSData *val = characteristic.value;
    if (!val || val.length == 0) return;

    if ([characteristic.UUID isEqual:self.metaUUID]) {
        rec.metaDelivered = YES;
        [self emitLog:[NSString stringWithFormat:@"macOS read RoomMeta (%luB) from peer=%llu", (unsigned long)val.length, rec.peerId]];
        if (self.onDiscover && !self.shuttingDown) {
            self.onDiscover(self.ctx, rec.peerId, (const uint8_t *)val.bytes, val.length, rec.rssi);
        }
        // onDiscover 可能同步触发上层 open_link（win_core 之外 macOS 原本就是如此）；open_link 已自行发起订阅时不重复。
        if (rec.wantOpenLink && rec.notifyChar && !rec.notifyActive) {
            [peripheral setNotifyValue:YES forCharacteristic:rec.notifyChar];
        }
        return;
    }

    if ([characteristic.UUID isEqual:self.inboundUUID]) {
        if (self.onFragment && !self.shuttingDown) {
            self.onFragment(self.ctx, rec.peerId, (const uint8_t *)val.bytes, val.length);
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec || ![characteristic.UUID isEqual:self.inboundUUID]) return;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS notify subscribe failed peer=%llu: %@", rec.peerId, error.localizedDescription]];
        [self.centralManager cancelPeripheralConnection:peripheral];
        return;
    }
    if (characteristic.isNotifying && !rec.notifyActive) {
        rec.notifyActive = YES;
        NSUInteger maxNoResp = [peripheral maximumWriteValueLengthForType:CBCharacteristicWriteWithoutResponse];
        rec.mtuPayload = clamp_payload(maxNoResp);
        [self emitLog:[NSString stringWithFormat:@"macOS notify active peer=%llu negotiatedPayload=%dB (maxNoResp=%luB)",
                       rec.peerId, rec.mtuPayload, (unsigned long)maxNoResp]];
        if (self.onConnect && !self.shuttingDown) {
            self.onConnect(self.ctx, rec.peerId, rec.mtuPayload);
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    MDSBlePeerRecord *rec = self.periphUuidToRecord[peripheral.identifier.UUIDString];
    if (!rec || ![characteristic.UUID isEqual:self.outboundUUID]) return;
    rec.inFlightWrite = NO;
    if (error) {
        [self emitLog:[NSString stringWithFormat:@"macOS write failed peer=%llu: %@", rec.peerId, error.localizedDescription]];
        [self.centralManager cancelPeripheralConnection:peripheral];
        return;
    }
    if (self.onReady && !self.shuttingDown) {
        self.onReady(self.ctx, rec.peerId);
    }
}

@end

// ============================================================================
// C entry points called by Rust `src/platform/macos.rs`
// ============================================================================

void *mds_cb_create(uint8_t is_peripheral,
                    const char *meta_uuid,
                    const char *outbound_uuid,
                    const char *inbound_uuid,
                    void *ctx,
                    mds_cb_state_fn on_state,
                    mds_cb_discover_fn on_discover,
                    mds_cb_connect_fn on_connect,
                    mds_cb_disconnect_fn on_disconnect,
                    mds_cb_fragment_fn on_fragment,
                    mds_cb_ready_fn on_ready,
                    mds_cb_log_fn on_log) {
    @autoreleasepool {
        MDSBleMacController *ctrl = [[MDSBleMacController alloc]
            initWithPeripheral:(is_peripheral != 0)
                      metaUUID:[NSString stringWithUTF8String:meta_uuid]
                  outboundUUID:[NSString stringWithUTF8String:outbound_uuid]
                   inboundUUID:[NSString stringWithUTF8String:inbound_uuid]
                           ctx:ctx
                       onState:on_state
                    onDiscover:on_discover
                     onConnect:on_connect
                  onDisconnect:on_disconnect
                    onFragment:on_fragment
                       onReady:on_ready
                         onLog:on_log];
        return (__bridge_retained void *)ctrl;
    }
}

uint8_t mds_cb_adapter_state(void *handle) {
    if (!handle) return 3;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    __block uint8_t st = 1;
    dispatch_sync(ctrl.queue, ^{ st = ctrl.adapterState; });
    return st;
}

uint8_t mds_cb_start_advertising(void *handle, const char *service_uuid, const uint8_t *meta, size_t meta_len) {
    if (!handle || !service_uuid || !meta) return 0;
    @autoreleasepool {
        MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
        NSString *uuidStr = [NSString stringWithUTF8String:service_uuid];
        NSData *metaData = [NSData dataWithBytes:meta length:meta_len];
        __block uint8_t ok = 0;
        dispatch_sync(ctrl.queue, ^{
            if (!ctrl.isPeripheral || ctrl.adapterState != 0) return;
            ctrl.pendingAdvServiceUUID = [CBUUID UUIDWithString:uuidStr];
            ctrl.metaData = metaData;
            [ctrl publishServiceIfReady];
            ok = 1;
        });
        return ok;
    }
}

void mds_cb_stop_advertising(void *handle) {
    if (!handle) return;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    dispatch_sync(ctrl.queue, ^{
        if (!ctrl.isPeripheral) return;
        ctrl.pendingAdvServiceUUID = nil;
        // Stop BLE advertisement only; keep published GATT service alive for active connections
        // (essential for Direction B where member stops advertising right after host connects).
        [ctrl.peripheralManager stopAdvertising];
    });
}

uint8_t mds_cb_start_scanning(void *handle, const char *service_uuid) {
    if (!handle || !service_uuid) return 0;
    @autoreleasepool {
        MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
        NSString *uuidStr = [NSString stringWithUTF8String:service_uuid];
        __block uint8_t ok = 0;
        dispatch_sync(ctrl.queue, ^{
            if (ctrl.isPeripheral || ctrl.adapterState != 0) return;
            // 与 Windows（每次 start_scan 清 reported）和 Linux（StartScanning 清 discovered_devices）一致：
            // 新的扫描会话允许重新上报发现；同一扫描会话内仍靠引擎侧排队与再建链，不依赖平台重播报（#602）。
            for (MDSBlePeerRecord *rec in ctrl.periphUuidToRecord.allValues) {
                if (rec.peripheral.state != CBPeripheralStateConnected) {
                    rec.metaDelivered = NO;
                }
            }
            ctrl.targetScanServiceUUID = [CBUUID UUIDWithString:uuidStr];
            ctrl.wantScanning = YES;
            [ctrl startScanIfReady];
            ok = 1;
        });
        return ok;
    }
}

void mds_cb_stop_scanning(void *handle) {
    if (!handle) return;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    dispatch_sync(ctrl.queue, ^{
        if (ctrl.isPeripheral) return;
        ctrl.wantScanning = NO;
        [ctrl.centralManager stopScan];
    });
}

uint8_t mds_cb_open_link(void *handle, uint64_t peer_id) {
    if (!handle) return 0;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    __block uint8_t ok = 0;
    dispatch_sync(ctrl.queue, ^{
        if (ctrl.isPeripheral || ctrl.adapterState != 0) return;
        MDSBlePeerRecord *rec = ctrl.peerIdToRecord[@(peer_id)];
        if (!rec || !rec.peripheral) return;
        rec.wantOpenLink = YES;
        if (rec.peripheral.state == CBPeripheralStateConnected) {
            if (rec.notifyChar && !rec.notifyActive) {
                [rec.peripheral setNotifyValue:YES forCharacteristic:rec.notifyChar];
            } else if (rec.notifyActive && ctrl.onConnect && !ctrl.shuttingDown) {
                ctrl.onConnect(ctrl.ctx, rec.peerId, rec.mtuPayload);
            } else if (!rec.notifyChar && ctrl.targetScanServiceUUID) {
                [rec.peripheral discoverServices:@[ctrl.targetScanServiceUUID]];
            }
        } else {
            [ctrl.centralManager connectPeripheral:rec.peripheral options:nil];
        }
        ok = 1;
    });
    return ok;
}

void mds_cb_close_link(void *handle, uint64_t peer_id) {
    if (!handle) return;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    dispatch_sync(ctrl.queue, ^{
        if (ctrl.isPeripheral) {
            // CoreBluetooth Peripheral API cannot forcibly disconnect a single Central;
            // drop local central subscription map so future writes return Unavailable.
            [ctrl.peerIdToCentral removeObjectForKey:@(peer_id)];
            [ctrl.peerIdToMtu removeObjectForKey:@(peer_id)];
            return;
        }
        MDSBlePeerRecord *rec = ctrl.peerIdToRecord[@(peer_id)];
        if (!rec || !rec.peripheral) return;
        rec.wantOpenLink = NO;
        rec.notifyActive = NO;
        rec.inFlightWrite = NO;
        [ctrl.centralManager cancelPeripheralConnection:rec.peripheral];
    });
}

int32_t mds_cb_write_fragment(void *handle, uint64_t peer_id, const uint8_t *bytes, size_t len) {
    if (!handle || !bytes || len == 0) return 2;
    @autoreleasepool {
        MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
        NSData *data = [NSData dataWithBytes:bytes length:len];
        __block int32_t result = 2; // Unavailable
        dispatch_sync(ctrl.queue, ^{
            if (ctrl.adapterState != 0) {
                result = 2;
                return;
            }
            if (ctrl.isPeripheral) {
                CBCentral *central = ctrl.peerIdToCentral[@(peer_id)];
                if (!central || !ctrl.pmOutboundChar) {
                    result = 2;
                    return;
                }
                // Strict single-peer unicast: ALWAYS pass a 1-element array @[central], NEVER nil.
                BOOL sent = [ctrl.peripheralManager updateValue:data
                                              forCharacteristic:ctrl.pmOutboundChar
                                           onSubscribedCentrals:@[central]];
                result = sent ? 0 : 1; // 0 = Accepted, 1 = Backpressured
            } else {
                MDSBlePeerRecord *rec = ctrl.peerIdToRecord[@(peer_id)];
                if (!rec || !rec.peripheral || !rec.writeChar || rec.peripheral.state != CBPeripheralStateConnected) {
                    result = 2;
                    return;
                }
                if (rec.inFlightWrite) {
                    result = 1; // Backpressured until didWriteValueForCharacteristic
                    return;
                }
                rec.inFlightWrite = YES;
                [rec.peripheral writeValue:data
                         forCharacteristic:rec.writeChar
                                      type:CBCharacteristicWriteWithResponse];
                result = 0; // Accepted
            }
        });
        return result;
    }
}

int32_t mds_cb_negotiated_mtu(void *handle, uint64_t peer_id) {
    if (!handle) return 20;
    MDSBleMacController *ctrl = (__bridge MDSBleMacController *)handle;
    __block int32_t mtu = 20;
    dispatch_sync(ctrl.queue, ^{
        if (ctrl.isPeripheral) {
            NSNumber *n = ctrl.peerIdToMtu[@(peer_id)];
            mtu = n ? n.intValue : 20;
        } else {
            MDSBlePeerRecord *rec = ctrl.peerIdToRecord[@(peer_id)];
            mtu = rec ? rec.mtuPayload : 20;
        }
    });
    return mtu;
}

void mds_cb_destroy(void *handle) {
    if (!handle) return;
    MDSBleMacController *ctrl = (__bridge_transfer MDSBleMacController *)handle;
    dispatch_sync(ctrl.queue, ^{
        ctrl.shuttingDown = YES;
        if (ctrl.isPeripheral) {
            [ctrl.peripheralManager stopAdvertising];
            [ctrl.peripheralManager removeAllServices];
            ctrl.peripheralManager.delegate = nil;
        } else {
            [ctrl.centralManager stopScan];
            for (MDSBlePeerRecord *rec in ctrl.peerIdToRecord.allValues) {
                if (rec.peripheral) {
                    rec.peripheral.delegate = nil;
                    [ctrl.centralManager cancelPeripheralConnection:rec.peripheral];
                }
            }
            ctrl.centralManager.delegate = nil;
        }
    });
}
