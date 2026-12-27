import Foundation
import RFBProtocol
import RFBTransport

// The client runs on the Mac that owns this Rex pane. A sign-in cannot be
// redirected to another computer through a window title, host alias or URL.
private struct Login: Decodable {
    let account: String
    let password: String
}

private func stop(_ reason: DesktopError) -> Never {
    FileHandle.standardError.write(Data((reason.rawValue + "\n").utf8))
    exit(1)
}

@main
struct Desktop {
    static func sharingAvailable() -> Bool {
        let job = Process()
        job.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        job.arguments = ["print", "system/com.apple.screensharing"]
        job.standardOutput = FileHandle.nullDevice
        job.standardError = FileHandle.nullDevice
        do { try job.run() } catch { return false }
        job.waitUntilExit()
        return job.terminationStatus == 0
    }

    private static func connect() -> TransportSession {
        // Only a pipe from the foreground viewer. Never read a credential
        // from the invocation, shell environment, a file or the pasteboard.
        guard isatty(STDIN_FILENO) == 0, sharingAvailable(),
              let line = readLine(), line.utf8.count <= 8192,
              let login = try? JSONDecoder().decode(Login.self, from: Data(line.utf8)),
              !login.password.isEmpty else { stop(.unavailable) }
        return TransportSession(
            host: "127.0.0.1", port: 5900, password: login.password,
            username: login.account.isEmpty ? NSUserName() : login.account,
            preferredPixelFormat: .bgra8888,
            preferredEncodings: [.zlib, .zrle, .raw, .lastRect, .desktopSize, .extendedDesktopSize,
                                 .serverDisplayInfo, .unknown(1105), .encryptionInfo],
            preferFullQualityVideo: true, targetFrameRate: 15,
            requestsVirtualDisplays: true, serverRendersCursor: true,
            securityPolicy: .requireEncryption, appleSessionPreference: .separateSession)
    }

    @MainActor static func main() async {
        switch CommandLine.arguments.dropFirst().first {
        case "prepare":
            guard sharingAvailable() else { stop(.unavailable) }
            print(Host.current().localizedName ?? "This Mac")
        case "stream":
            guard let tty = FileHandle(forWritingAtPath: "/dev/tty") else { stop(.unavailable) }
            signal(SIGPIPE, SIG_IGN)
            let client = DesktopClient(transport: connect(), tty: tty)
            await client.run()
        default: stop(.unavailable)
        }
    }
}

@MainActor
private final class DesktopClient {
    let transport: TransportSession
    let tty: FileHandle
    private let surface = DesktopSurface()
    private var input = DesktopInput()
    private var viewport: Viewport?
    private var placement: Placement?
    private var generation = 0
    private var finished = false
    private var closing: Task<Void, Never>?
    private var encoding = false
    private var dirty = false
    private var deferred: Command?
    private var signals = [DispatchSourceSignal]()
    private var firstFrame = false
    private var progressRow: Int?
    private var refreshAfterConfirmation = false

    init(transport: TransportSession, tty: FileHandle) {
        self.transport = transport
        self.tty = tty
    }

    func run() async {
        for code in [SIGTERM, SIGINT, SIGHUP] {
            signal(code, SIG_IGN)
            let signalSource = DispatchSource.makeSignalSource(signal: code, queue: .main)
            signalSource.setEventHandler { Task { @MainActor in self.finish() } }
            signalSource.resume()
            signals.append(signalSource)
        }
        Task.detached {
            let decoder = JSONDecoder()
            while let line = readLine() {
                guard let command = try? decoder.decode(Command.self, from: Data(line.utf8)) else { break }
                await self.receive(command)
            }
            await self.finish()
        }
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !firstFrame && !surface.complete { finish(surface.reason) }
        }
        do {
            // Stage a virtual display before connecting. Dynamic viewer resizes
            // change Kitty placement, never a physical monitor's resolution.
            _ = try await transport.requestRemoteDisplaySize(
                pixelWidth: 1152, pixelHeight: 864, pointWidth: 1152, pointHeight: 864)
            try await transport.connect()
            let negotiated = await transport.handshakeInfo
            guard negotiated.negotiatedVersion?.isApple == true,
                  case .appleComCryption = negotiated.contentEncryption else {
                throw DesktopError.insecure
            }
            // One event source orders changes of session ownership and frames.
            for await event in transport.events {
                if finished { break }
                switch event {
                case .serverInit(let info):
                    try surface.start(info)
                case .appleDisplayLayout(let displays):
                    try surface.layout(displays)
                case .appleRemoteSessionState(let state):
                    let wasPrivate = surface.confirmed
                    try surface.observe(state)
                    if surface.confirmed && !wasPrivate { refreshAfterConfirmation = true }
                case .framebufferUpdate(let rects):
                    let revision = surface.revision
                    let changed = try surface.update(rects)
                    // This batch may already have been in flight during the handoff.
                    // Invalidate it before yielding control to any input or drawing.
                    if refreshAfterConfirmation { surface.requireFreshFrame() }
                    let resized = surface.revision != revision
                    if resized {
                        deferred = nil
                        invalidate()
                        await send(input.release())
                    }
                    if refreshAfterConfirmation || (resized && surface.confirmed && !surface.complete) {
                        refreshAfterConfirmation = false
                        try await transport.requestFramebufferUpdate(incremental: false)
                    } else if changed { draw() }
                    try await transport.finishFramebufferUpdate()
                case .appleSeparateSessionEnded, .appleUserClosedConnection, .disconnected, .error:
                    throw DesktopError.closed
                default: break
                }
            }
            finish(.closed)
        } catch VNCProtocolError.authenticationFailed {
            finish(.denied)
        } catch { finish(error as? DesktopError ?? .unavailable) }
        // A server-side disconnect can end the event stream before the
        // transport has released its virtual display.
        await closing?.value
    }

    private func write(_ text: String) {
        do { try tty.write(contentsOf: Data(text.utf8)) }
        catch { finish() }
    }

    private func invalidate() {
        generation += 1
        placement = nil
        dirty = false
        clearProgress()
        write(Kitty.remove)
    }

    private func clearProgress() {
        guard let row = progressRow else { return }
        progressRow = nil
        write("\u{1b}7\u{1b}[\(row);1H\u{1b}[2K\u{1b}8")
    }

    private func receive(_ command: Command) async {
        guard !finished else { return }
        switch command.op {
        case "layout":
            let moved = command.viewport != viewport
            if moved {
                invalidate()
                viewport = command.viewport
            }
            if let text = command.chrome, !text.isEmpty { write(text) }
            if moved {
                await send(input.release())
                if let view = viewport, !firstFrame, view.columns >= 14, view.rows > 0 {
                    progressRow = view.top
                    write("\u{1b}7\u{1b}[\(view.top);1H Signing in…\u{1b}8")
                }
                if viewport != nil { draw() }
            }
        case "release": await send(input.release())
        case "refresh":
            guard surface.confirmed else { return }
            do { try await transport.requestFramebufferUpdate(incremental: false) }
            catch { finish(.closed) }
            draw()
        case "key" where viewport == nil:
            if let key = command.key, ["escape", "previous", "window", "spotlight"].contains(key), firstFrame {
                deferred = command
            }
        case "key", "down", "up":
            guard let placement, surface.confirmed, surface.complete else { return }
            await send(input.events(command, placement: placement, size: surface.size))
        default: break
        }
    }

    private func send(_ events: [ClientInputEvent]) async {
        guard !events.isEmpty, surface.confirmed, !finished else { return }
        do { try await transport.sendInputEvents(events) }
        catch { finish(.closed) }
    }

    private func draw() {
        guard !finished, let view = viewport, surface.complete, surface.confirmed,
              let fit = view.fit(surface.size) else { return }
        guard !encoding else { dirty = true; return }
        guard let image = surface.snapshot() else { return }
        encoding = true
        let ticket = generation
        Task {
            let frame = await Task.detached(priority: .userInitiated) {
                autoreleasepool { DesktopSurface.encode(image, at: fit) }
            }.value
            self.encoding = false
            guard !self.finished else { return }
            if ticket == self.generation, self.surface.confirmed && self.surface.complete {
                guard let frame else { return self.finish(.invalid) }
                self.clearProgress()
                guard !self.finished else { return }
                do { try self.tty.write(contentsOf: frame) }
                catch { return self.finish() }
                self.firstFrame = true
                self.placement = fit
                if let key = self.deferred {
                    self.deferred = nil
                    await self.receive(key)
                }
            }
            if self.dirty { self.dirty = false; self.draw() }
        }
    }

    func finish(_ error: DesktopError? = nil) {
        guard !finished else { return }
        finished = true
        deferred = nil
        invalidate()
        closing = Task {
            await transport.disconnect()
            if let error { stop(error) }
            exit(0)
        }
        // Allow the transport's four-second display-release wait to finish,
        // while bounding shutdown if a connection hangs.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            if let error { stop(error) }
            exit(0)
        }
    }
}
