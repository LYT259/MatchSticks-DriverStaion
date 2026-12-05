import AppKit
import SwiftUI
import DSCore

@MainActor
func robotTelemetryTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var wire = ByteWriter()
    wire.u16be(41); wire.u8(0x01); wire.u8(0x00); wire.u8(0x31); wire.u16be(0x0C8D); wire.u8(0x01)
    NICodec.appendTag(0x04, Data([0x00, 0x00, 0x00, 0x06, 0xC4, 0x2C, 0x70, 0x00]), to: &wire)
    guard let response = NICodec.decodeResponse(wire.data) else {
        check(false, "real eight-byte Disk response remains decodable")
        return
    }
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    model.handleClientEventForTest(.response(response))
    check(String(describing: model.diskFree) == "nil",
          "unknown eight-byte Disk layout publishes no invented free-space value")
}
