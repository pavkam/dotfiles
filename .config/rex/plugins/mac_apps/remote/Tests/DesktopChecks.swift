import XCTest
import RFBProtocol
import RFBTransport
import zlib
@testable import RexDesktop

final class DesktopChecks: XCTestCase {
    let owned = AppleRemoteSessionState(loginWindowActive: false, loginWindowLockScreenActive: false,
                                        onConsole: false)
    let console = AppleRemoteSessionState(loginWindowActive: false, loginWindowLockScreenActive: false)
    let locked = AppleRemoteSessionState(loginWindowActive: false, loginWindowLockScreenActive: true,
                                         onConsole: false)
    let login = AppleRemoteSessionState(loginWindowActive: true, loginWindowLockScreenActive: false,
                                        onConsole: false)
    let screen = ServerInit(framebufferWidth: 48, framebufferHeight: 36, pixelFormat: .bgra8888, name: "test")
    let placement = Placement(column: 3, row: 2, columns: 12, rows: 4, cw: 8, ch: 18)

    func pixels(x: UInt16 = 0, width: UInt16 = 48, value: UInt8 = 180) -> (FramebufferRect, Data) {
        (FramebufferRect(x: x, y: 0, width: width, height: 36, encoding: .raw),
         Data(repeating: value, count: Int(width) * 36 * 4))
    }

    func testNeverDrawLoginLockOrUnconfirmedDesktop() throws {
        let surface = DesktopSurface()
        try surface.start(screen)
        XCTAssertFalse(try surface.update([pixels()]))
        XCTAssertNil(surface.snapshot())
        for state in [console, locked, login] {
            try surface.observe(state)
            XCTAssertFalse(try surface.update([pixels()]))
            XCTAssertNil(surface.snapshot())
            XCTAssertFalse(surface.confirmed)
        }
    }

    func testNoOldPixelsAndCompleteReplacement() throws {
        let surface = DesktopSurface()
        try surface.start(screen)
        XCTAssertFalse(try surface.update([pixels(value: 1)]))
        try surface.observe(owned)
        surface.requireFreshFrame()
        XCTAssertFalse(try surface.update([pixels(width: 24), pixels(width: 24)]))
        XCTAssertNil(surface.snapshot())
        XCTAssertTrue(try surface.update([pixels(x: 24, width: 24)]))
        let image = try XCTUnwrap(surface.snapshot())
        let frame = try XCTUnwrap(DesktopSurface.encode(image, at: placement))
        XCTAssertTrue(String(decoding: frame, as: UTF8.self).contains("a=T,f=24,o=z,t=d,s=96,v=72"))
        XCTAssertTrue(try surface.update([pixels(value: 9)]))
        let second = try XCTUnwrap(surface.snapshot())
        XCTAssertNotEqual(frame, DesktopSurface.encode(second, at: placement))
    }

    func testLossOfPrivacyImmediatelyRevokesAccess() throws {
        for invalid in [locked, login, console] {
            let surface = DesktopSurface()
            try surface.start(screen)
            try surface.observe(owned)
            XCTAssertTrue(try surface.update([pixels()]))
            XCTAssertNotNil(surface.snapshot())
            XCTAssertThrowsError(try surface.observe(invalid))
            XCTAssertNil(surface.snapshot())
            XCTAssertFalse(surface.confirmed)
            XCTAssertFalse(try surface.update([pixels()]))
        }
    }

    func testTopLeftClickMatchesTopLeftKittyPixel() throws {
        let surface = DesktopSurface()
        try surface.start(screen)
        try surface.observe(owned)
        // A red patch above blue reveals a flipped image or swapped channels.
        let patch = FramebufferRect(x: 0, y: 0, width: 24, height: 18, encoding: .raw)
        let red = Data(Array(repeating: [UInt8(0), 0, 255, 255], count: 24 * 18).joined())
        let blue = Data(Array(repeating: [UInt8(255), 0, 0, 255], count: 48 * 36).joined())
        XCTAssertTrue(try surface.update([(pixels().0, blue), (patch, red)]))
        let image = try XCTUnwrap(surface.snapshot())
        let frame = try XCTUnwrap(DesktopSurface.encode(image, at: placement))
        let text = String(decoding: frame, as: UTF8.self)
        let payload = try XCTUnwrap(text.components(separatedBy: "m=0;").last?.split(separator: "\u{1b}").first)
        let compressed = try XCTUnwrap(Data(base64Encoded: String(payload)))
        var rgb = [UInt8](repeating: 0, count: 96 * 72 * 3)
        var size = uLong(rgb.count)
        let result = compressed.withUnsafeBytes { source in
            uncompress(&rgb, &size, source.bindMemory(to: Bytef.self).baseAddress, uLong(compressed.count))
        }
        XCTAssertEqual(result, Z_OK)
        XCTAssertEqual(Int(size), rgb.count)
        XCTAssertEqual(Array(rgb.prefix(3)), [255, 0, 0])
        XCTAssertEqual(Array(rgb.suffix(3)), [0, 0, 255])
        var input = DesktopInput()
        let click = Command(op: "down", x: 16.5, y: 18.5, button: 0)
        XCTAssertEqual(input.events(click, placement: placement, size: surface.size),
                       [.pointer(buttonMask: 1, x: 0, y: 0)])
    }

    func testResizeRequiresNewCompleteContent() throws {
        let surface = DesktopSurface()
        try surface.start(screen)
        try surface.observe(owned)
        XCTAssertTrue(try surface.update([pixels()]))
        let resize = FramebufferRect(x: 0, y: 0, width: 64, height: 36, encoding: .desktopSize)
        XCTAssertFalse(try surface.update([(resize, Data()), pixels()]))
        XCTAssertNil(surface.snapshot())
        XCTAssertTrue(try surface.update([pixels(x: 48, width: 16)]))
        XCTAssertEqual(surface.snapshot()?.width, 64)
        XCTAssertThrowsError(try surface.update([pixels(x: 63, width: 2)]))
        XCTAssertThrowsError(try surface.start(ServerInit(framebufferWidth: 0, framebufferHeight: 40,
                                                         pixelFormat: .bgra8888, name: "")))
    }

    func testDeferredAppleGeometryAndRejectedResizes() throws {
        let surface = DesktopSurface()
        try surface.start(ServerInit(framebufferWidth: 0, framebufferHeight: 0, pixelFormat: .bgra8888, name: ""))
        try surface.observe(owned)
        XCTAssertFalse(try surface.update([]))
        XCTAssertNil(surface.snapshot())
        try surface.layout([AppleDisplayInfo(displayIndex: 1, originX: 0, originY: 0, width: 48, height: 36, flags: 0)])
        XCTAssertTrue(try surface.update([pixels()]))
        let failed = FramebufferRect(x: 0, y: 1, width: 800, height: 600, encoding: .extendedDesktopSize)
        XCTAssertFalse(try surface.update([(failed, Data())]))
        XCTAssertEqual(surface.snapshot()?.width, 48)
        let same = FramebufferRect(x: 0, y: 0, width: 48, height: 36, encoding: .desktopSize)
        let revision = surface.revision
        XCTAssertFalse(try surface.update([(same, Data())]))
        XCTAssertGreaterThan(surface.revision, revision)
        XCTAssertNil(surface.snapshot())
        XCTAssertTrue(try surface.update([pixels()]))
    }

    func testRemoteButtonsDragReleaseAndScroll() {
        var input = DesktopInput()
        func events(_ op: String, _ button: Int, x: Double = 64) -> [ClientInputEvent] {
            input.events(Command(op: op, x: x, y: 54, button: button), placement: placement,
                         size: CGSize(width: 1152, height: 864))
        }
        XCTAssertEqual(events("up", 0), [])
        XCTAssertEqual(events("down", 0, x: 2), [])
        for button in 0...2 {
            XCTAssertEqual(events("down", button), [.pointer(buttonMask: 1 << button, x: 576, y: 432)])
            XCTAssertEqual(events("down", button | 32, x: 0), [.pointer(buttonMask: 1 << button, x: 0, y: 432)])
            XCTAssertEqual(events("up", button), [.pointer(buttonMask: 0, x: 576, y: 432)])
        }
        XCTAssertEqual(events("down", 65), [.pointer(buttonMask: 16, x: 576, y: 432),
                                             .pointer(buttonMask: 0, x: 576, y: 432)])
        XCTAssertEqual(events("down", 32), [])
        XCTAssertEqual(input.release(), [])
    }

    func testPointerModifiersStayDownThroughDragAndAlwaysRelease() {
        var input = DesktopInput()
        func events(_ op: String, _ button: Int) -> [ClientInputEvent] {
            input.events(Command(op: op, x: 64, y: 54, button: button), placement: placement,
                         size: CGSize(width: 1152, height: 864))
        }
        let press = ClientInputEvent.pointer(buttonMask: 1, x: 576, y: 432)
        let lift = ClientInputEvent.pointer(buttonMask: 0, x: 576, y: 432)
        for (flag, code): (Int, UInt32) in [(4, 0xffe1), (8, 0xffe9), (16, 0xffe3)] {
            XCTAssertEqual(events("down", flag), [.key(downFlag: true, key: code), press])
            XCTAssertEqual(events("down", 32 + flag), [press])
            XCTAssertEqual(events("up", 0), [lift, .key(downFlag: false, key: code)])
            XCTAssertEqual(events("down", 64 + flag), [.key(downFlag: true, key: code),
                .pointer(buttonMask: 8, x: 576, y: 432), lift, .key(downFlag: false, key: code)])
        }
        XCTAssertEqual(events("down", 20), [.key(downFlag: true, key: 0xffe1), .key(downFlag: true, key: 0xffe3), press])
        XCTAssertEqual(input.release(), [lift, .key(downFlag: false, key: 0xffe3), .key(downFlag: false, key: 0xffe1)])
        XCTAssertEqual(input.release(), [])
    }

    func testRemoteShortcutsAreCompletePairs() {
        for (command, key): (String, UInt32) in [("spotlight", 32), ("previous", 0xff09), ("window", 96)] {
            XCTAssertEqual(DesktopInput.keys(Command(op: "key", key: command)), [
                .key(downFlag: true, key: 0xffeb), .key(downFlag: true, key: key),
                .key(downFlag: false, key: key), .key(downFlag: false, key: 0xffeb)])
        }
        XCTAssertTrue(DesktopInput.keys(Command(op: "key", text: "two")).isEmpty)
        XCTAssertTrue(DesktopInput.keys(Command(op: "key", text: "\u{1b}")).isEmpty)
        XCTAssertEqual(DesktopInput.keys(Command(op: "key", text: "λ")), [
            .key(downFlag: true, key: 0x010003bb), .key(downFlag: false, key: 0x010003bb)])
    }
}
