import AppKit
import Observation

@MainActor @Observable
final class ScreenshotManager {
    private let settings: SettingsManager
    @ObservationIgnored private let hotKey: ScreenshotHotKey
    @ObservationIgnored private let overlay = ScreenshotOverlayController()
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    
    private(set) var isCapturing = false
    private(set) var lastSavedURL: URL?
    private(set) var permissionDenied = false

    var isEnabled: Bool {
        settings.preferences.screenshotEnabled
    }

    var shortcutConflictError: String? {
        hotKey.conflictError
    }

    let touchBarController: ScreenshotTouchBarController

    init(settings: SettingsManager) {
        self.settings = settings
        self.hotKey = ScreenshotHotKey()
        self.touchBarController = ScreenshotTouchBarController()
        
        hotKey.onTrigger = { [weak self] in
            self?.startCapture()
        }

        touchBarController.onTrigger = { [weak self] in
            self?.startCapture()
        }

        overlay.onComplete = { [weak self] image, data, isSave in
            guard let self else { return }
            self.isCapturing = false
            
            if isSave {
                _ = self.saveScreenshot(data: data)
                self.copyToClipboard(image: image, data: data, alsoAutoSave: false)
            } else {
                self.copyToClipboard(image: image, data: data, alsoAutoSave: self.settings.preferences.screenshotAutoSave)
            }
        }

        overlay.onCancel = { [weak self] in
            self?.isCapturing = false
        }

        if settings.preferences.screenshotEnabled {
            hotKey.register()
            if settings.preferences.screenshotTouchBarEnabled {
                touchBarController.setControlStripPresence(true)
            }
            if settings.preferences.screenshotNativeTouchBarInterceptEnabled {
                touchBarController.setNativeInterception(true)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        settings.update { $0.screenshotEnabled = enabled }
        if enabled {
            hotKey.register()
            touchBarController.setControlStripPresence(settings.preferences.screenshotTouchBarEnabled)
            touchBarController.setNativeInterception(settings.preferences.screenshotNativeTouchBarInterceptEnabled)
        } else {
            hotKey.unregister()
            touchBarController.setControlStripPresence(false)
            touchBarController.setNativeInterception(false)
            cancelCapture()
        }
    }

    func setTouchBarEnabled(_ enabled: Bool) {
        settings.update { $0.screenshotTouchBarEnabled = enabled }
        touchBarController.setControlStripPresence(isEnabled && enabled)
    }

    func setNativeTouchBarInterceptEnabled(_ enabled: Bool) {
        settings.update { $0.screenshotNativeTouchBarInterceptEnabled = enabled }
        touchBarController.setNativeInterception(isEnabled && enabled)
    }

    func startCapture() {
        guard canStartCapture() else { return }
        captureTask = Task { [weak self] in
            let capture = await ScreenshotCaptureService.captureDesktop()
            guard !Task.isCancelled, let self else { return }
            self.captureTask = nil
            if let capture { self.showCapture(capture) }
        }
    }

    private func canStartCapture() -> Bool {
        guard isEnabled, !isCapturing, captureTask == nil else { return false }

        guard ScreenshotCaptureService.hasScreenCapturePermission else {
            permissionDenied = true
            ScreenshotCaptureService.requestPermission()
            return false
        }
        permissionDenied = false
        return true
    }

    private func showCapture(_ capture: ScreenshotCaptureService.DesktopCapture) {
        isCapturing = true
        overlay.show(
            capturedImage: capture.image,
            screenFrame: capture.screenFrame,
            scaleFactor: capture.scaleFactor
        )
    }

    func cancelCapture() {
        captureTask?.cancel()
        captureTask = nil
        overlay.close()
        isCapturing = false
    }

    // MARK: - Clipboard & Save
    func copyToClipboard(image: NSImage, data: Data, alsoAutoSave: Bool = false) {
        let pb = NSPasteboard.general
        pb.clearContents()

        // Provide both PNG and TIFF so any application (Slack, Discord, Figma, Finder, etc.) accepts it
        pb.setData(data, forType: .png)
        if let tiff = image.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }

        NSSound(named: "Purr")?.play()

        if alsoAutoSave {
            _ = saveScreenshot(data: data)
        }
    }

    func saveScreenshot(data: Data, date: Date = Date()) -> URL? {
        let directoryURL = screenshotsDirectoryURL()
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let baseURL = directoryURL.appendingPathComponent(Self.formatFilename(date))
        let stem = baseURL.deletingPathExtension().lastPathComponent
        for suffix in 1...1000 {
            let fileURL = suffix == 1 ? baseURL : directoryURL.appendingPathComponent("\(stem)-\(suffix).png")
            do {
                try data.write(to: fileURL, options: .withoutOverwriting)
                lastSavedURL = fileURL
                NSSound(named: "Purr")?.play()
                return fileURL
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }

    private nonisolated static let filenameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()

    nonisolated static func formatFilename(_ date: Date) -> String {
        "Screenshot \(filenameFormatter.string(from: date)).png"
    }

    func screenshotsDirectoryURL() -> URL {
        let rawPath = settings.preferences.screenshotSaveDirectory
        let expanded = NSString(string: rawPath).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    func openScreenshotsFolder() {
        let url = screenshotsDirectoryURL()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
    }

    func shutdown() {
        hotKey.unregister()
        touchBarController.tearDown()
        cancelCapture()
    }
}
