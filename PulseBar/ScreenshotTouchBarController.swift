import Foundation
import AppKit

/// Manages Touch Bar screenshot integration for PulseBar.
///
/// Supports two complementary approaches:
/// 1. **Native Control Strip Interception (Primary)**:
///    Allows users to drag macOS's native Screenshot camera button anywhere in the Touch Bar Control Strip
///    (such as the far right edge via System Settings > Keyboard > Touch Bar Settings > Customize Control Strip).
///    When tapped, PulseBar intercepts the system screenshot launcher, closes the native utility,
///    and opens PulseBar's Lightshot-style annotation tool.
/// 2. **Custom System Tray Item**:
///    Injects an optional custom camera button into the Control Strip via DFRFoundation.
@MainActor
final class ScreenshotTouchBarController: NSObject {
    static let itemIdentifier = NSTouchBarItem.Identifier("com.pulsebar.controlstrip.screenshot")
    static let nativeScreenshotBundleIdentifier = "com.apple.screencaptureui"

    var onTrigger: (() -> Void)?
    private var touchBarItem: NSCustomTouchBarItem?
    private(set) var isControlStripPresent = false
    private(set) var isInterceptingNative = false

    private var nativeLaunchTimer: Timer?
    private var nativeHandoff: Task<Void, Never>?

    private typealias DFRElementSetControlStripPresenceForIdentifierFunc = @convention(c) (CFString, Bool) -> Void

    private lazy var setPresenceFunc: DFRElementSetControlStripPresenceForIdentifierFunc? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW) else {
            return nil
        }
        guard let sym = dlsym(handle, "DFRElementSetControlStripPresenceForIdentifier") else {
            return nil
        }
        return unsafeBitCast(sym, to: DFRElementSetControlStripPresenceForIdentifierFunc.self)
    }()

    /// Indicates whether the host macOS system has DFR (Digital Function Row / Touch Bar) support.
    var isTouchBarSupported: Bool {
        setPresenceFunc != nil && NSClassFromString("NSTouchBarItem") != nil
    }

    // MARK: - Native Touch Bar Screenshot Interception
    func setNativeInterception(_ enabled: Bool) {
        guard enabled != isInterceptingNative else { return }
        isInterceptingNative = enabled

        if enabled {
            // Launch notifications omit accessory apps such as screencaptureui.
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.checkForNativeScreenshotLaunch()
                }
            }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            nativeLaunchTimer = timer
        } else {
            nativeLaunchTimer?.invalidate()
            nativeLaunchTimer = nil
            nativeHandoff?.cancel()
            nativeHandoff = nil
        }
    }

    private func checkForNativeScreenshotLaunch() {
        guard nativeHandoff == nil,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.nativeScreenshotBundleIdentifier)
                  .first(where: { !$0.isTerminated }) else { return }

        let launchers = ["com.apple.systemuiserver", "com.apple.controlstrip"]
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .map { String($0.processIdentifier) }

        nativeHandoff = Task { [weak self] in
            // Stop the interactive session that can otherwise relaunch the native UI.
            await Self.endNativeCaptureSession(launchedBy: launchers)
            guard !Task.isCancelled else { return }
            if !app.isTerminated, kill(app.processIdentifier, SIGKILL) != 0 {
                self?.nativeHandoff = nil
                return
            }

            let deadline = ContinuousClock.now + .seconds(1)
            while !app.isTerminated && ContinuousClock.now < deadline {
                do {
                    try await Task.sleep(for: .milliseconds(12))
                } catch {
                    return
                }
            }

            // Give WindowServer a frame to remove the native overlay after the process exits.
            if app.isTerminated {
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled, let self else { return }
            self.nativeHandoff = nil
            if app.isTerminated { self.onTrigger?() }
        }
    }

    private nonisolated static func endNativeCaptureSession(launchedBy parents: [String]) async {
        guard !parents.isEmpty else { return }
        await Task.detached {
            await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                process.arguments = ["-KILL", "-P", parents.joined(separator: ","), "-x", "screencapture"]
                process.terminationHandler = { _ in completion.resume() }
                do {
                    try process.run()
                } catch {
                    completion.resume()
                }
            }
        }.value
    }

    // MARK: - Custom Control Strip Presence
    func setControlStripPresence(_ present: Bool) {
        guard let setPresence = setPresenceFunc else { return }
        if present {
            registerItemIfNeeded()
            setPresence(Self.itemIdentifier.rawValue as CFString, true)
            isControlStripPresent = true
        } else {
            if isControlStripPresent {
                setPresence(Self.itemIdentifier.rawValue as CFString, false)
                isControlStripPresent = false
            }
        }
    }

    private func registerItemIfNeeded() {
        guard touchBarItem == nil else { return }

        let item = NSCustomTouchBarItem(identifier: Self.itemIdentifier)
        let image = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: "Take Screenshot") ?? NSImage()
        let button = NSButton(image: image, target: self, action: #selector(handleButtonTap))
        item.view = button
        item.customizationLabel = "Screenshot"
        self.touchBarItem = item

        guard let itemClass = NSClassFromString("NSTouchBarItem") as AnyObject? else { return }
        let sel = NSSelectorFromString("addSystemTrayItem:")
        if itemClass.responds(to: sel) {
            _ = itemClass.perform(sel, with: item)
        }
    }

    @objc private func handleButtonTap() {
        onTrigger?()
    }

    /// Unregisters the Control Strip presence and stops native interception during app termination or feature deactivation.
    func tearDown() {
        setControlStripPresence(false)
        setNativeInterception(false)
        touchBarItem = nil
    }
    deinit {
        nativeLaunchTimer?.invalidate()
        nativeHandoff?.cancel()
    }
}
