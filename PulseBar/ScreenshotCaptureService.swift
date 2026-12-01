import AppKit
import CoreGraphics
import ScreenCaptureKit

@MainActor
final class ScreenshotCaptureService {
    typealias DesktopCapture = (image: CGImage, screenFrame: CGRect, scaleFactor: CGFloat)

    static var hasScreenCapturePermission: Bool {
        if #available(macOS 10.15, *) {
            return CGPreflightScreenCaptureAccess()
        }
        return true
    }

    static func requestPermission() {
        if #available(macOS 10.15, *) {
            _ = CGRequestScreenCaptureAccess()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Captures one display at its backing resolution, without the live pointer.
    static func captureDesktop(screen: NSScreen? = NSScreen.main ?? NSScreen.screens.first) async -> DesktopCapture? {
        guard let screen,
              let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }

        let displayID = displayNumber.uint32Value
        let frame = screen.frame
        let scale = screen.backingScaleFactor
        if #available(macOS 26.0, *) {
            let configuration = screenshotConfiguration(size: frame.size, scale: scale)
            let output = try? await SCScreenshotManager.captureScreenshot(
                rect: CGDisplayBounds(displayID), configuration: configuration
            )
            if let image = output?.sdrImage {
                return (image, frame, scale)
            }
            if Task.isCancelled { return nil }
        }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == displayID }) else {
            return nil
        }
        let nativeWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == ScreenshotTouchBarController.nativeScreenshotBundleIdentifier
        }
        let filter = SCContentFilter(display: display, excludingWindows: nativeWindows)
        let configuration = streamCaptureConfiguration(size: frame.size, scale: scale)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
            return nil
        }
        return (image, frame, scale)
    }

    static func streamCaptureConfiguration(size: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int((size.width * scale).rounded())
        configuration.height = Int((size.height * scale).rounded())
        configuration.showsCursor = false
        return configuration
    }

    @available(macOS 26.0, *)
    static func screenshotConfiguration(size: CGSize, scale: CGFloat) -> SCScreenshotConfiguration {
        let configuration = SCScreenshotConfiguration()
        configuration.width = Int((size.width * scale).rounded())
        configuration.height = Int((size.height * scale).rounded())
        configuration.dynamicRange = .sdr
        configuration.showsCursor = false
        return configuration
    }
}
