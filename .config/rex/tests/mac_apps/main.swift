// No screen capture or event posting. Two test windows receive serialized
// events over a pipe, never through the Mac's input system.
import AppKit
import CoreVideo
import Foundation
import zlib

private var checks = 0

private func check(_ condition: @autoclosure () -> Bool, line: Int = #line) {
    precondition(condition(), "Failed on line \(line)")
    checks += 1
}

private func decoded(_ frame: Data, width: Int, height: Int, placement: Placement) -> Data {
    let chunks = String(decoding: frame, as: UTF8.self).components(separatedBy: "\u{1b}_G")
    check(chunks.first == "\u{1b}7\u{1b}[\(placement.row);\(placement.column)H")
    var encoded = ""
    for (index, chunk) in chunks.dropFirst().enumerated() {
        let fields = chunk.components(separatedBy: ";")
        let header = fields[0]
        if index == 0 {
            check(header.contains("a=T,f=24,o=z,t=d,s=\(width),v=\(height),i=\(Kitty.id),"))
            check(header.contains("c=\(placement.columns),r=\(placement.rows),C=1,"))
        }
        let more = index < chunks.count - 2
        check(header.contains(more ? "m=1" : "m=0"))
        let data = fields[1].components(separatedBy: "\u{1b}\\")[0]
        check(data.count <= 4096 && data.count % 4 == 0)
        if more { check(data.count == 4096) }
        encoded += data
    }
    let compressed = Data(base64Encoded: encoded)!
    var result = Data(count: width * height * 3)
    var length = uLong(result.count)
    let status = result.withUnsafeMutableBytes { output in
        compressed.withUnsafeBytes { source in
            uncompress(output.bindMemory(to: Bytef.self).baseAddress, &length,
                       source.bindMemory(to: Bytef.self).baseAddress, uLong(compressed.count))
        }
    }
    check(status == Z_OK && length == result.count)
    return result
}

func emitEvents(id: CGWindowID, pid: pid_t) {
    let app = NSRunningApplication(processIdentifier: pid)!
    // Keep the test independent of Screen Recording and display lock state.
    let window = AppWindow([
        kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
        kCGWindowIsOnscreen as String: true,
        kCGWindowBounds as String: ["X": 160, "Y": 110, "Width": 360, "Height": 240] as [String: NSNumber],
    ])!
    let input = WindowInput(app: app, id: id) { event, destination in
        check(destination == pid)
        print((event.data! as Data).base64EncodedString())
    }
    let view = Placement(column: 3, row: 2, columns: 60, rows: 20, cw: 8, ch: 16)
    func pointer(_ op: String, _ button: Int, x: Double = 256, y: Double = 176) {
        input.pointer(Command(op: op, x: x, y: y, button: button), placement: view, window: window)
    }
    pointer("up", 0) // Release left over from the picker.
    pointer("down", 0, x: 2)
    pointer("down", 128)
    pointer("down", 4)
    pointer("down", 32)
    pointer("up", 0)
    for button in [1, 2] { pointer("down", button); pointer("up", button) }
    for button in 64...67 { pointer("down", button) }
    exit(0)
}

final class Counter: NSObject {
    var count = 0
    @objc func increment(_ sender: NSButton) { count += 1 }
}

func testWindowInput() throws {
    func sample(_ x: CGFloat) -> NSWindow {
        let frame = CGRect(x: x, y: 110, width: 360, height: 240)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Mac Apps input check"
        window.orderBack(nil)
        return window
    }
    let first = sample(120), second = sample(160)
    let counters = [Counter(), Counter()]
    for (index, window) in [first, second].enumerated() {
        let button = NSButton(title: "Test", target: counters[index], action: #selector(Counter.increment(_:)))
        button.frame = NSRect(x: 100, y: 100, width: 160, height: 40)
        window.contentView?.addSubview(button)
    }
    let pipe = Pipe(), child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--events", String(second.windowNumber), String(getpid())]
    child.standardOutput = pipe
    try child.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    check(child.terminationStatus == 0)
    let events = String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
        let payload = Data(base64Encoded: String(line))!
        let cg = CGEvent(withDataAllocator: nil, data: payload as CFData)!
        return NSEvent(cgEvent: cg)!
    }
    check(events.map(\.type) == [.leftMouseDown, .leftMouseDragged, .leftMouseUp,
                                 .otherMouseDown, .otherMouseUp, .rightMouseDown, .rightMouseUp,
                                 .scrollWheel, .scrollWheel, .scrollWheel, .scrollWheel])
    for event in events {
        check(event.window === second)
        check(event.locationInWindow == CGPoint(x: second.frame.width / 2, y: second.frame.height / 2))
    }
    check(events[0].modifierFlags.contains(.shift))
    check(events[3].buttonNumber == 2 && events[5].buttonNumber == 1)
    check(events[7].scrollingDeltaY == 48 && events[8].scrollingDeltaY == -48)
    check(events[9].scrollingDeltaX == 48 && events[10].scrollingDeltaX == -48)

    // Complete a click in this process only. The two buttons overlap on screen.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { NSApp.postEvent(events[0], atStart: false) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.postEvent(events[2], atStart: false) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
        check(counters.map(\.count) == [0, 1])
        first.orderOut(nil)
        second.orderOut(nil)
        print("Mac Apps graphics and input: \(checks) checks passed")
        exit(0)
    }
    NSApp.run()
}

func testKeyboardTarget() {
    let base: [String: Any] = [
        kCGWindowNumber as String: CGWindowID(15), kCGWindowOwnerPID as String: pid_t(88),
        kCGWindowIsOnscreen as String: true, kCGWindowLayer as String: 0,
        kCGWindowBounds as String: ["X": 50, "Y": 80, "Width": 300, "Height": 200] as [String: NSNumber],
    ]
    let window = AppWindow(base)!
    var panel = base
    panel[kCGWindowNumber as String] = CGWindowID(16)
    panel[kCGWindowLayer as String] = NSWindow.Level.modalPanel.rawValue
    check(window.uniqueFrame(in: [base]))
    check(!window.uniqueFrame(in: [panel]))
    check(!window.uniqueFrame(in: [base, panel]))
    panel[kCGWindowIsOnscreen as String] = false
    check(!window.uniqueFrame(in: [panel, base]))
    panel[kCGWindowOwnerPID as String] = pid_t(89)
    check(window.uniqueFrame(in: [panel, base]))
}

_ = NSApplication.shared.setActivationPolicy(.accessory)
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--events" {
    emitEvents(id: CGWindowID(CommandLine.arguments[2])!, pid: pid_t(CommandLine.arguments[3])!)
}

testKeyboardTarget()
let window = CGRect(x: -940, y: 210, width: 800, height: 600)
for columns in [1, 23, 46, 80, 148, 256] {
    for rows in [1, 10, 25, 45, 80] {
        let view = Viewport(columns: columns, rows: rows, top: 2, cw: 11, ch: 22)
        let fit = view.fit(window.size)!
        check(fit.column >= 1 && fit.row >= 2)
        check(fit.column + fit.columns <= columns + 1 && fit.row + fit.rows <= rows + 2)
        let rect = fit.pixels
        check(fit.point(at: rect.origin, in: window) == window.origin)
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        check(fit.point(at: centre, in: window) == CGPoint(x: window.midX, y: window.midY))
        for point in [CGPoint(x: rect.minX - 1, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY),
                      CGPoint(x: rect.midX, y: rect.minY - 1), CGPoint(x: rect.midX, y: rect.maxY)] {
            check(fit.point(at: point, in: window) == nil)
            check(window.contains(fit.point(at: point, in: window, clamp: true)!))
        }
        let resolution = fit.resolution(for: window.size)
        check(resolution.width <= 1600 && resolution.height <= 1200)
    }
}
check(Viewport(columns: 1, rows: 0, top: 1, cw: 9, ch: 17).fit(window.size) == nil)
check(Viewport(columns: 1, rows: 2, top: 1, cw: 0, ch: 17).fit(window.size) == nil)
let placement = Viewport(columns: 80, rows: 30, top: 2, cw: 8, ch: 16).fit(window.size)!
check(placement.columns == 80 && placement.rows == 30)

var seed: UInt64 = 10
let pattern = Data((0..<(130 * 96 * 3)).map { _ in
    seed = seed &* 6364136223846793005 &+ 1
    return UInt8(truncatingIfNeeded: seed >> 32)
})
let encoded = Kitty.transmission(pattern, width: 130, height: 96, at: placement)!
check(decoded(encoded, width: 130, height: 96, placement: placement) == pattern)
check(Kitty.remove.contains("d=I,i=\(Kitty.id)"))
var buffer: CVPixelBuffer?
check(CVPixelBufferCreate(nil, 2, 1, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
let image = buffer!
CVPixelBufferLockBaseAddress(image, [])
let pixel = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
for (i, byte) in [UInt8(10), 80, 120, 255, 0, 0, 255, 255].enumerated() { pixel[i] = byte }
CVPixelBufferUnlockBaseAddress(image, [])
let frame = Kitty.frame(image, at: placement)!
check(decoded(frame, width: 2, height: 1, placement: placement) == Data([120, 80, 10, 255, 0, 0]))
try testWindowInput()
