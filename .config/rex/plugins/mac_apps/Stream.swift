import AppKit
import CoreMedia
import ScreenCaptureKit

final class WindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
    private let input: WindowInput
    private let target: SCWindow
    private let tty: FileHandle
    private let output = DispatchQueue(label: "rex.mac-apps.output", qos: .userInitiated)
    private let control: Bool
    private var viewport: Viewport?
    private var placement: Placement?
    private var size = CGSize.zero
    private var stream: SCStream?
    private var ready = false
    private var escapeOnResume = false
    private var finished = false
    private var encoding = false
    private var pending: CVPixelBuffer?
    private var timer: Timer?

    init(_ target: SCWindow, input: WindowInput, tty: FileHandle, control: Bool) {
        self.target = target
        self.input = input
        self.tty = tty
        self.control = control
    }

    func run() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkWindow()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let decoder = JSONDecoder()
            while let line = readLine() {
                guard let command = try? decoder.decode(Command.self, from: Data(line.utf8)) else { break }
                DispatchQueue.main.sync { self.receive(command) }
            }
            DispatchQueue.main.async { self.finish() }
        }
    }

    private func checkWindow() {
        guard !finished else { return }
        guard let window = input.window else { return finish("Window closed or hidden. Choose another.") }
        if control && !Access.input { return finish("Click access changed. Reopen the window.") }
        if let viewport, size != window.bounds.size {
            configure(viewport, window: window)
        }
    }

    private func receive(_ command: Command) {
        guard !finished else { return }
        switch command.op {
        case "layout":
            if command.viewport == viewport && command.chrome?.isEmpty != false { return }
            guard let window = input.window else { return finish("Window closed or hidden.") }
            if command.viewport != viewport || window.bounds.size != size {
                if let viewport = command.viewport {
                    configure(viewport, window: window)
                } else {
                    stopCapture()
                }
            }
            if let text = command.chrome, !text.isEmpty { write(text) }
        case "refresh":
            if let viewport, let window = input.window { configure(viewport, window: window) }
        case "key" where command.key == "escape" && viewport == nil:
            // Actions hides the image. Its explicit Send Escape command is
            // dispatched before the viewer restores the live layout.
            escapeOnResume = control
        case "down", "up", "key":
            guard ready, control, let placement, let window = input.window,
                  window.bounds.size == size, Access.input else { return }
            if command.op == "key" { input.keyboard(command, window: window) }
            else { input.pointer(command, placement: placement, window: window) }
        case "release": input.release()
        default: break
        }
    }

    private func configure(_ view: Viewport, window: AppWindow) {
        stopCapture()
        viewport = view
        size = window.bounds.size
        guard let placement = view.fit(size) else { return }
        self.placement = placement
        let pixels = placement.resolution(for: size)
        let config = SCStreamConfiguration()
        config.width = pixels.width
        config.height = pixels.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true
        config.preservesAspectRatio = false
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.shouldBeOpaque = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let next = SCStream(filter: filter, configuration: config, delegate: self)
        stream = next
        do {
            try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        } catch { return finish("Could not connect to this window.") }
        next.startCapture { [weak self, weak next] error in
            DispatchQueue.main.async {
                guard let self, let next, next === self.stream, error != nil else { return }
                self.finish("Capture failed. Check Screen Recording and refresh.")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak next] in
            guard let self, let next, next === self.stream, !self.ready else { return }
            self.finish("No frames. Restore the window on the Mac and retry.")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            if stream === self.stream { self.finish("Capture stopped. Reopen a visible window.") }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard stream === self.stream, outputType == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let value = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: value)
        else { return }
        switch status {
        case .started, .complete: break
        case .suspended, .blank:
            // A locked display can continue producing valid samples without
            // pixels. Never accept clicks against a stale image.
            return finish("Unlock the Mac or restore the window.")
        case .stopped: return finish("Capture stopped. Reopen the window.")
        case .idle: return
        @unknown default: return
        }
        guard let image = sample.imageBuffer else { return }
        pending = image
        sendNewest()
    }

    // Only the latest complete sample waits behind the one being encoded.
    // A slow client drops intermediate frames instead of accumulating latency.
    private func sendNewest() {
        guard !encoding, let image = pending, let placement, let current = stream else { return }
        encoding = true
        pending = nil
        output.async {
            let sent = autoreleasepool { () -> Bool in
                guard let data = Kitty.frame(image, at: placement) else { return false }
                do { try self.tty.write(contentsOf: data); return true }
                catch { return false }
            }
            DispatchQueue.main.async {
                self.encoding = false
                if current === self.stream {
                    guard sent else { return self.finish("Could not draw the Mac window.") }
                    self.ready = true
                    if self.escapeOnResume {
                        self.escapeOnResume = false
                        self.receive(Command(op: "key", key: "escape"))
                    }
                }
                self.sendNewest()
            }
        }
    }

    private func write(_ text: String) {
        output.async {
            do { try self.tty.write(contentsOf: Data(text.utf8)) }
            catch { DispatchQueue.main.async { self.finish() } }
        }
    }

    private func stopCapture() {
        ready = false
        pending = nil
        placement = nil
        viewport = nil
        input.release()
        if let previous = stream {
            stream = nil
            previous.stopCapture { _ in }
            write(Kitty.remove)
        }
    }

    func finish(_ message: String? = nil) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        stopCapture()
        output.async {
            if let message { fail(message) }
            exit(0)
        }
    }
}
