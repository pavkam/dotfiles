import AppKit
import ScreenCaptureKit

let args = Array(CommandLine.arguments.dropFirst())
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
var session: WindowStream?
var signals = [DispatchSourceSignal]()

switch args.first {
case "list":
    let screen = Access.screen
    reply(["screen": screen, "control": Access.input,
           "windows": screen ? AppWindow.visible().map(\.description) : [],
           "apps": screen ? Catalog.installed() : []])
case "launch" where args.count == 2:
    guard Access.screen else { fail("Allow Screen Recording first.") }
    Catalog.launch(args[1])
case "screen", "control":
    Access.request(screen: args[0] == "screen")
    exit(0)
case "stream" where args.count == 4:
    guard let id = CGWindowID(args[1]), id != kCGNullWindowID,
          let pid = pid_t(args[2]), pid > 0,
          let app = NSRunningApplication(processIdentifier: pid),
          app.bundleIdentifier != "com.superlogical.rex", app.activationPolicy != .prohibited,
          AppWindow.find(id, owner: pid) != nil else { fail("Window closed or hidden.") }
    guard Access.screen else { fail("Allow Screen Recording and refresh.") }
    let control = args[3] == "control"
    guard !control || Access.input else { fail("Allow Accessibility or reopen in view only.") }
    guard let tty = FileHandle(forWritingAtPath: "/dev/tty") else { fail("Open Mac Apps in a Rex pane.") }
    signal(SIGPIPE, SIG_IGN)
    for code in [SIGINT, SIGTERM, SIGHUP] {
        signal(code, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
        source.setEventHandler {
            if let session { session.finish() } else { exit(0) }
        }
        source.resume()
        signals.append(source)
    }
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
        DispatchQueue.main.async {
            guard let window = content?.windows.first(where: {
                $0.windowID == id && $0.owningApplication?.processID == pid
            }) else { fail("Window unavailable. Check Screen Recording and refresh.") }
            let input = WindowInput(app: app, id: id)
            session = WindowStream(window, input: input, tty: tty, control: control)
            session?.run()
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
        if session == nil { fail("Screen Recording timed out. Refresh to retry.") }
    }
default:
    fail("Use Ctrl+Space then M in Rex to open Mac Apps.")
}

application.run()
