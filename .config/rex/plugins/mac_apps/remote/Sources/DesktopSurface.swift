import CoreGraphics
import CoreVideo
import Foundation
import RFBProtocol
import RFBRendering
import RFBTransport

enum DesktopError: String, Error {
    case unavailable = "Check Screen Sharing on this Mac."
    case denied = "Sign-in failed. Check account and Screen Sharing access."
    case locked = "Locked. Try a different Mac user."
    case console = "Use a different Mac user for a private desktop."
    case closed = "Remote desktop disconnected."
    case invalid = "Invalid desktop image. Reconnect to retry."
    case insecure = "Encrypted Apple Screen Sharing is required."
    case timeout = "No private desktop received. Check Screen Sharing."
}

// Decode every update in order, even while the viewer is hidden. Zlib and
// ZRLE keep state across rectangles. A request for a virtual display is not
// evidence that macOS actually moved this session off the physical console.
final class DesktopSurface {
    private var renderer: FramebufferRenderer?
    private var missing = [IndexSet]()
    private(set) var size = CGSize.zero
    private(set) var revision = 0
    private(set) var confirmed = false
    private(set) var complete = false
    private(set) var reason = DesktopError.timeout

    func observe(_ state: AppleRemoteSessionState) throws {
        if state.onConsole || state.requiresLogin {
            reason = state.requiresLogin ? .locked : .console
            if confirmed {
                confirmed = false
                complete = false
                throw reason
            }
            return
        }
        if !confirmed {
            confirmed = true
            reason = .timeout
            requireFreshFrame()
        }
    }

    func requireFreshFrame() {
        complete = false
        missing = Array(repeating: IndexSet(integersIn: 0..<Int(size.width)), count: Int(size.height))
    }

    private func resize(width: UInt16, height: UInt16) throws {
        guard width >= 2, height >= 2, width <= 8192, height <= 8192,
              Int(width) * Int(height) <= 16_777_216 else { throw DesktopError.invalid }
        size = CGSize(width: Int(width), height: Int(height))
        revision += 1
        requireFreshFrame()
    }

    func start(_ info: ServerInit) throws {
        // Apple can defer both dimensions until DisplayInfo2 or DesktopSize.
        if info.framebufferWidth == 0 && info.framebufferHeight == 0 { return }
        try allocate(width: info.framebufferWidth, height: info.framebufferHeight)
    }

    func layout(_ displays: [AppleDisplayInfo]) throws {
        guard renderer == nil, displays.count == 1, let display = displays.first,
              let width = UInt16(exactly: display.width), let height = UInt16(exactly: display.height) else { return }
        try allocate(width: width, height: height)
    }

    private func allocate(width: UInt16, height: UInt16) throws {
        try resize(width: width, height: height)
        let buffer = Framebuffer(width: Int(size.width), height: Int(size.height), pixelFormat: .bgra8888)
        renderer = FramebufferRenderer(framebuffer: buffer, pixelFormat: .bgra8888)
    }

    // Before the first frame and on every resize, demand fresh pixels over
    // the whole image. Never fill gaps from a prior desktop or a login screen.
    func update(_ rectangles: [(FramebufferRect, Data)]) throws -> Bool {
        var changed = false
        for (rect, _) in rectangles {
            if rect.isSuccessfulDesktopResize {
                if renderer == nil { try allocate(width: rect.width, height: rect.height) }
                else { try resize(width: rect.width, height: rect.height) }
                continue
            }
            guard rect.encoding.isFramebufferContent else { continue }
            let x = Int(rect.x), y = Int(rect.y)
            let right = x + Int(rect.width), bottom = y + Int(rect.height)
            guard right <= Int(size.width), bottom <= Int(size.height),
                  [.raw, .zlib, .zrle].contains(rect.encoding) else { throw DesktopError.invalid }
            if confirmed && !complete {
                for row in y..<bottom { missing[row].remove(integersIn: x..<right) }
            }
            changed = true
        }
        guard let renderer else { return false }
        let result = renderer.applyBatch(rectangles, snapshot: false)
        guard result.issues.isEmpty else { throw DesktopError.invalid }
        if confirmed && !complete && missing.allSatisfy(\.isEmpty) {
            complete = true
            missing.removeAll()
        }
        return changed && complete
    }

    func snapshot() -> CGImage? {
        guard confirmed, complete else { return nil }
        return renderer?.snapshot()
    }

    static func encode(_ image: CGImage, at placement: Placement) -> Data? {
        let target = placement.resolution(for: CGSize(width: image.width, height: image.height))
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, target.width, target.height, kCVPixelFormatType_32BGRA, nil,
                                  &buffer) == kCVReturnSuccess, let buffer,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: target.width,
                                height: target.height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        context?.interpolationQuality = .medium
        context?.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard context != nil else { return nil }
        return Kitty.frame(buffer, at: placement)
    }
}
