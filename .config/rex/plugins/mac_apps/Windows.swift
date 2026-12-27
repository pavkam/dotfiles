import AppKit
import ApplicationServices

struct AppWindow {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let name: String
    let title: String

    private static func frame(_ info: [String: Any]) -> CGRect? {
        guard let box = info[kCGWindowBounds as String] as? [String: NSNumber],
              let x = box["X"], let y = box["Y"], let w = box["Width"], let h = box["Height"],
              w.doubleValue > 1, h.doubleValue > 1 else { return nil }
        return CGRect(x: x.doubleValue, y: y.doubleValue, width: w.doubleValue, height: h.doubleValue)
    }

    init?(_ info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid > 0,
              info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = Self.frame(info),
              (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
        self.id = id
        self.pid = pid
        self.bounds = bounds
        name = info[kCGWindowOwnerName as String] as? String ?? "App"
        title = info[kCGWindowName as String] as? String ?? ""
    }

    // Include panels, sheets and windows omitted by the picker. A matching
    // focused AX frame can't distinguish same-size windows at the same origin.
    func uniqueFrame(in windows: [[String: Any]]) -> Bool {
        var found = false
        for info in windows where (info[kCGWindowOwnerPID as String] as? pid_t) == pid {
            guard Self.frame(info) == bounds else { continue }
            guard !found, (info[kCGWindowNumber as String] as? CGWindowID) == id else { return false }
            found = true
        }
        return found
    }

    // Window numbers and PIDs can both be recycled. Never follow a replacement owner.
    static func find(_ id: CGWindowID, owner: pid_t) -> AppWindow? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        guard let item = info?.first, let window = AppWindow(item),
              window.id == id, window.pid == owner else { return nil }
        return window
    }

    static func visible() -> [AppWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        let apps = NSWorkspace.shared.runningApplications
        let pids = Set(apps.filter {
            $0.activationPolicy != .prohibited && $0.bundleIdentifier != "com.superlogical.rex"
        }.map(\.processIdentifier))
        return info.compactMap { row in
            guard let window = AppWindow(row), pids.contains(window.pid),
                  let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
                  layer == 0 || (!window.title.isEmpty && layer <= NSWindow.Level.floating.rawValue)
            else { return nil }
            return window
        }
    }

    var description: [String: Any] {
        var result: [String: Any] = ["id": id, "pid": pid, "name": name, "title": title]
        result["bundle"] = NSRunningApplication(processIdentifier: pid)?.bundleURL?.path
        return result
    }
}

enum Access {
    static var screen: Bool { CGPreflightScreenCaptureAccess() }
    static var input: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }

    // Requests only follow an explicit choice in the picker.
    static func request(screen: Bool) {
        if screen {
            if CGRequestScreenCaptureAccess() { return }
        } else {
            if CGRequestPostEventAccess() && input { return }
        }
        let section = screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)") {
            NSWorkspace.shared.open(url)
        }
    }
}

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func reply(_ result: [String: Any]) -> Never {
    guard let json = try? JSONSerialization.data(withJSONObject: result) else { fail("Invalid window list.") }
    FileHandle.standardOutput.write(json)
    exit(0)
}

enum Catalog {
    // Limit discovery to the user's Applications folder and the standard Mac locations.
    static func installed() -> [[String: String]] {
        let manager = FileManager.default
        let roots = [("/Applications", "Mac"), ("/System/Applications", "System"),
                     (manager.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path, "Home")]
        var apps = [[String: String]]()
        for (root, source) in roots {
            for directory in [root, root + "/Utilities"] {
                let folder = URL(fileURLWithPath: directory, isDirectory: true)
                let items = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                             options: [.skipsHiddenFiles])
                for item in items ?? [] where item.pathExtension.lowercased() == "app" {
                    let name = item.deletingPathExtension().lastPathComponent
                    let location = directory == root ? source : source + "/Utilities"
                    if name != "Rex" { apps.append(["name": name, "path": item.path, "location": location]) }
                }
            }
        }
        return apps.sorted { ($0["name"] ?? "").localizedStandardCompare($1["name"] ?? "") == .orderedAscending }
    }

    static func launch(_ path: String) {
        guard installed().contains(where: { $0["path"] == path }) else {
            fail("The app moved. Refresh the list and try again.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) { app, _ in
            guard let app else { fail("Could not open this app on the Mac.") }
            DispatchQueue.main.async {
                if app.isHidden { app.unhide() }
                waitForWindow(app, attempts: 40)
            }
        }
    }

    private static func waitForWindow(_ app: NSRunningApplication, attempts: Int) {
        guard Access.screen else { fail("Allow Screen Recording and refresh.") }
        let windows = AppWindow.visible().filter { $0.pid == app.processIdentifier }
        if !windows.isEmpty {
            reply(["windows": windows.map(\.description), "screen": true, "control": Access.input])
        }
        guard !app.isTerminated && attempts > 0 else {
            fail("No window appeared. Open a window on the Mac and refresh.")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            waitForWindow(app, attempts: attempts - 1)
        }
    }
}
