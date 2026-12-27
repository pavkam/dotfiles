import AppKit
import ApplicationServices

// One JSON command per line from the owning Rex viewer. The adapter is the
// sole writer to the pane while live, so text cannot split a Kitty transfer.
struct Command: Decodable {
    let op: String
    var viewport: Viewport?
    var chrome: String?
    var x, y: Double?
    var button: Int?
    var key, text: String?
}

// The adapter never posts to a global event tap, moves the Mac pointer or
// synthesizes input for whatever application happens to be frontmost.
final class WindowInput {
    private let app: NSRunningApplication
    private let windowID: CGWindowID
    private let deliver: (CGEvent, pid_t) -> Void
    private var button: Int?
    private var lastPoint = CGPoint.zero
    private var previousDown: (button: Int, point: CGPoint, time: TimeInterval)?
    private var clicks = 0
    private var serial = 0

    init(app: NSRunningApplication, id: CGWindowID,
         deliver: @escaping (CGEvent, pid_t) -> Void = { $0.postToPid($1) }) {
        self.app = app
        windowID = id
        self.deliver = deliver
    }

    var window: AppWindow? {
        guard !app.isTerminated else { return nil }
        return AppWindow.find(windowID, owner: app.processIdentifier)
    }

    func release() {
        defer { button = nil }
        guard let held = button, let current = window, Access.input else { return }
        mouse(.up, held, lastPoint, current, [])
    }

    func pointer(_ command: Command, placement: Placement, window: AppWindow) {
        guard window.id == windowID, window.pid == app.processIdentifier,
              let value = command.button, (0...127).contains(value),
              let x = command.x, let y = command.y else { return }
        let whereInPane = CGPoint(x: x, y: y)
        let flags = modifiers(value)
        let number = value & 3
        let drag = value & 32 != 0
        if command.op == "up" {
            guard let held = button else { return }
            let point = placement.point(at: whereInPane, in: window.bounds, clamp: true) ?? lastPoint
            mouse(.up, held, point, window, flags)
            button = nil
        } else if value & 64 != 0 {
            guard let point = placement.point(at: whereInPane, in: window.bounds) else { return }
            mouse(.scroll, number, point, window, flags)
        } else if drag {
            guard let held = button, held == number,
                  let point = placement.point(at: whereInPane, in: window.bounds, clamp: true) else { return }
            mouse(.drag, held, point, window, flags)
        } else if number <= 2 {
            release()
            guard let point = placement.point(at: whereInPane, in: window.bounds) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let previous = previousDown, previous.button == number,
               now - previous.time <= NSEvent.doubleClickInterval,
               hypot(previous.point.x - point.x, previous.point.y - point.y) < 5 {
                clicks = min(3, clicks + 1)
            } else {
                clicks = 1
            }
            previousDown = (number, point, now)
            button = number
            serial += 1
            mouse(.down, number, point, window, flags)
        }
    }

    private func modifiers(_ value: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if value & 4 != 0 { flags.insert(.maskShift) }
        if value & 8 != 0 { flags.insert(.maskAlternate) }
        if value & 16 != 0 { flags.insert(.maskControl) }
        return flags
    }

    private enum Phase { case down, drag, up, scroll }

    private func mouse(_ phase: Phase, _ button: Int, _ point: CGPoint, _ window: AppWindow,
                       _ flags: CGEventFlags) {
        // SGR orders buttons left, middle, right. AppKit uses left, right, other.
        let type: NSEvent.EventType
        switch phase {
        case .down: type = [.leftMouseDown, .otherMouseDown, .rightMouseDown][button]
        case .drag: type = [.leftMouseDragged, .otherMouseDragged, .rightMouseDragged][button]
        case .up: type = [.leftMouseUp, .otherMouseUp, .rightMouseUp][button]
        case .scroll: type = .leftMouseDown
        }
        // AppKit doesn't own the foreign NSWindow. Its conversion to CGEvent
        // uses the primary display's flipped Y origin for the window-local point.
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let local = CGPoint(x: point.x - window.bounds.minX, y: height - (point.y - window.bounds.minY))
        guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: Int(window.id), context: nil,
                                            eventNumber: serial, clickCount: clicks,
                                            pressure: phase == .up ? 0 : 1)?.cgEvent else { return }
        // Setting CGEvent.location here invalidates AppKit's window-relative
        // coordinates. Keep the event's NSWindow number for scrolling too.
        if phase == .scroll {
            event.type = .scrollWheel
            let delta: Int64 = button % 2 == 0 ? 48 : -48
            let vertical = button < 2
            // Setting a line delta also recalculates the pixel field.
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: vertical ? delta / 12 : 0)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: vertical ? 0 : delta / 12)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: vertical ? delta : 0)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: vertical ? 0 : delta)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        } else {
            lastPoint = point
            event.setIntegerValueField(.mouseEventButtonNumber, value: [0, 2, 1][button])
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        }
        event.flags = flags
        deliver(event, app.processIdentifier)
    }

    // Keyboard events go to the app's focused window. Match its accessible frame
    // and reject ambiguous matches rather than typing into a different document.
    private func focused(_ window: AppWindow) -> Bool {
        let target = AXUIElementCreateApplication(window.pid)
        guard AXUIElementSetMessagingTimeout(target, 0.15) == .success else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(target, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let focused = value as! AXUIElement
        guard AXUIElementSetMessagingTimeout(focused, 0.15) == .success else { return false }
        func attribute(_ key: String) -> AXValue? {
            var object: CFTypeRef?
            guard AXUIElementCopyAttributeValue(focused, key as CFString, &object) == .success,
                  let object, CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
            return (object as! AXValue)
        }
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = attribute(kAXPositionAttribute), let dimensions = attribute(kAXSizeAttribute),
              AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(dimensions, .cgSize, &size)
        else { return false }
        let bounds = CGRect(origin: origin, size: size)
        guard bounds == window.bounds,
              let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return window.uniqueFrame(in: all)
    }

    func keyboard(_ command: Command, window: AppWindow) {
        guard window.id == windowID, window.pid == app.processIdentifier, focused(window) else { return }
        let codes: [String: CGKeyCode] = [
            "enter": 36, "tab": 48, "backtab": 48, "backspace": 51, "delete": 117,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "home": 115, "end": 119, "page_up": 116, "page_down": 121, "escape": 53,
        ]
        let code: CGKeyCode
        var chars: [UniChar] = []
        if let key = command.key, let mapped = codes[key] { code = mapped }
        else if let text = command.text, !text.isEmpty, text.utf16.count <= 20 {
            chars = Array(text.utf16)
            code = 0
        } else { return }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
            event.flags = command.key == "backtab" ? .maskShift : []
            if !chars.isEmpty { event.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars) }
            deliver(event, app.processIdentifier)
        }
    }
}
