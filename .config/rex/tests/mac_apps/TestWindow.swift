// An isolated target for the live smoke test. Both windows deliberately
// share a process and overlap. Never print the contents of typed text.
import AppKit

func report(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

final class TestWindow: NSWindow {
    var count = 0

    init(_ title: String, x: CGFloat) {
        super.init(contentRect: NSRect(x: x, y: 120, width: 460, height: 300),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        self.title = title
        self.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 22, weight: .semibold)
        label.frame = NSRect(x: 24, y: 226, width: 398, height: 38)
        contentView?.addSubview(label)
        let button = NSButton(title: "Count 0", target: self, action: #selector(pressed(_:)))
        // The middle of the captured image includes the title bar.
        button.frame = NSRect(x: 140, y: frame.height / 2 - 24, width: 180, height: 48)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        contentView?.addSubview(button)
        let field = NSTextField(frame: NSRect(x: 24, y: 45, width: 412, height: 30))
        field.placeholderString = "Type here"
        contentView?.addSubview(field)
        orderBack(nil)
        report("OPEN \(title) id=\(windowNumber) size=\(frame.size)")
    }

    @objc func pressed(_ sender: NSButton) {
        count += 1
        sender.title = "Count \(count)"
        report("PRESS \(title) \(count)")
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .scrollWheel:
            report("POINTER \(title) \(event.type.rawValue) \(event.locationInWindow)")
        case .keyDown: report("KEY \(title)")
        default: break
        }
        super.sendEvent(event)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let targets = [TestWindow("Rex Sample A", x: 120), TestWindow("Rex Sample B", x: 180)]
app.run()
