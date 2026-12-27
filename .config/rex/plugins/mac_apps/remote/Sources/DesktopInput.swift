import Foundation
import RFBTransport

// Input belongs to the authenticated Screen Sharing session. No CGEvents
// or Accessibility actions are posted to the host's local console here.
struct DesktopInput {
    private var held: UInt8 = 0
    private var heldModifiers = [UInt32]()
    private var last: (UInt16, UInt16) = (0, 0)
    private static let codes: [String: UInt32] = [
        "enter": 0xff0d, "tab": 0xff09, "escape": 0xff1b, "backspace": 0xff08, "delete": 0xffff,
        "home": 0xff50, "left": 0xff51, "up": 0xff52, "right": 0xff53, "down": 0xff54,
        "page_up": 0xff55, "page_down": 0xff56, "end": 0xff57,
    ]

    mutating func release() -> [ClientInputEvent] {
        guard held != 0 else { return [] }
        held = 0
        defer { heldModifiers = [] }
        return [.pointer(buttonMask: 0, x: last.0, y: last.1)]
            + heldModifiers.reversed().map { .key(downFlag: false, key: $0) }
    }

    private static func modifiers(_ value: Int) -> [UInt32] {
        var result = [UInt32]()
        if value & 4 != 0 { result.append(0xffe1) }  // Shift
        // Apple Screen Sharing maps Meta_L to Option and Alt_L to Command.
        if value & 8 != 0 { result.append(0xffe7) }
        if value & 16 != 0 { result.append(0xffe3) } // Control
        return result
    }

    static func keys(_ command: Command) -> [ClientInputEvent] {
        func tap(_ code: UInt32, modifier: UInt32? = nil) -> [ClientInputEvent] {
            var events: [ClientInputEvent] = [.key(downFlag: true, key: code), .key(downFlag: false, key: code)]
            if let modifier {
                events.insert(.key(downFlag: true, key: modifier), at: 0)
                events.append(.key(downFlag: false, key: modifier))
            }
            return events
        }
        if let key = command.key {
            switch key {
            case "spotlight": return tap(0x20, modifier: 0xffeb)
            case "previous": return tap(0xff09, modifier: 0xffeb)
            case "window": return tap(0x60, modifier: 0xffeb)
            case "backtab": return tap(0xff09, modifier: 0xffe1)
            default: return codes[key].map { tap($0) } ?? []
            }
        }
        guard let text = command.text, text.unicodeScalars.count == 1,
              let value = text.unicodeScalars.first?.value, value >= 32,
              !(127...159).contains(value) else { return [] }
        return tap(value < 256 ? value : 0x01000000 | value)
    }

    mutating func events(_ command: Command, placement: Placement, size: CGSize) -> [ClientInputEvent] {
        if command.op == "key" { return Self.keys(command) }
        guard command.op == "up" || command.op == "down",
              let value = command.button, (0...127).contains(value),
              let x = command.x, let y = command.y else { return [] }
        let up = command.op == "up"
        let drag = value & 32 != 0
        guard let point = placement.point(at: CGPoint(x: x, y: y), in: CGRect(origin: .zero, size: size),
                                          clamp: held != 0 && (up || drag)) else { return [] }
        let col = UInt16(point.x), row = UInt16(point.y)
        if up {
            last = (col, row)
            return release()
        }
        let button = value & 3
        if value & 64 != 0 {
            let extra = Self.modifiers(value).filter { !heldModifiers.contains($0) }
            var events = extra.map { ClientInputEvent.key(downFlag: true, key: $0) }
            events.append(.pointer(buttonMask: held | (8 << button), x: col, y: row))
            events.append(.pointer(buttonMask: held, x: col, y: row))
            return events + extra.reversed().map { .key(downFlag: false, key: $0) }
        }
        guard button < 3, !drag || held == (1 << button) else { return [] }
        var before = [ClientInputEvent]()
        if !drag {
            before = release()
            heldModifiers = Self.modifiers(value)
            before += heldModifiers.map { .key(downFlag: true, key: $0) }
        }
        held = 1 << button
        last = (col, row)
        return before + [.pointer(buttonMask: held, x: col, y: row)]
    }
}
