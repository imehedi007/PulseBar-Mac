import AppKit
import ApplicationServices
import Carbon
import Observation

@MainActor @Observable
final class FinderCutShortcut {
    private static let finderFileType = NSPasteboard.PasteboardType("com.apple.finder.noderef")
    private(set) var isEnabled = false
    private(set) var message: String?
    @ObservationIgnored private var tap: CFMachPort?
    @ObservationIgnored private var source: CFRunLoopSource?
    @ObservationIgnored private var cutChangeCount: Int?
    @ObservationIgnored private var capture: Task<Void, Never>?
    @ObservationIgnored private var pendingCopy: (changeCount: Int, selectionCount: Int)?
    @ObservationIgnored private var handledKey: Int64?
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func setEnabled(_ enabled: Bool) {
        message = nil
        guard enabled else {
            stop()
            return
        }
        guard !isEnabled else { return }
        guard AXIsProcessTrusted() else {
            message = "Allow PulseBar in Accessibility, then turn Finder Cut on."
            return
        }

        let events = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                          options: .defaultTap, eventsOfInterest: events,
                                          callback: { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return MainActor.assumeIsolated {
                let shortcut = Unmanaged<FinderCutShortcut>.fromOpaque(context).takeUnretainedValue()
                return shortcut.handle(type, event: event, proxy: proxy)
            }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            message = "Finder Cut could not start. Check Accessibility and Input Monitoring."
            return
        }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isEnabled = CGEvent.tapIsEnabled(tap: tap)
        if !isEnabled {
            stop()
            message = "Finder Cut could not start. Check Accessibility and Input Monitoring."
        }
    }

    func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        isEnabled = false
        handledKey = nil
        cancelCut()
    }

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func handle(_ type: CGEventType, event: CGEvent, proxy: CGEventTapProxy?) -> Unmanaged<CGEvent>? {
        let original = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            cancelCut()
            handledKey = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return original
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if key == handledKey {
            if type == .keyUp { handledKey = nil }
            if type == .keyUp || event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
        }
        guard type == .keyDown else { return original }
        if key == kVK_Escape { cancelCut() }
        let shortcutModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        let modifiers = event.flags.intersection(shortcutModifiers)
        guard modifiers.contains(.maskCommand),
              let character = NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased() else { return original }
        if character == "c" && modifiers == .maskCommand { cancelCut() }
        guard modifiers == .maskCommand, character == "x" || character == "v",
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.bundleIdentifier == "com.apple.finder" else { return original }
        let pid = frontmost.processIdentifier
        let target = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard target == 0 || target == Int64(pid) else { return original }

        switch character {
        case "x":
            cancelCut()
            guard let browser = fileBrowser(pid: pid),
                  let selectionCount = selectionCount(in: browser) else { return original }
            // Finder owns the file references. Let it copy the actual selection.
            watchForFinderCopy(selectionCount: selectionCount)
            guard sendShortcut(from: proxy, key: kVK_ANSI_C, flags: .maskCommand) else {
                cancelCut()
                return original
            }
            handledKey = key
            return nil
        case "v":
            guard pendingCopy != nil || cutChangeCount != nil,
                  fileBrowser(pid: pid) != nil,
                  consumeCut(),
                  sendShortcut(from: proxy, key: kVK_ANSI_V, flags: [.maskCommand, .maskAlternate]) else { return original }
            handledKey = key
            return nil
        default:
            return original
        }
    }

    private func sendShortcut(from proxy: CGEventTapProxy?, key: Int, flags: CGEventFlags) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            event.tapPostEvent(proxy)
        }
        return true
    }

    func watchForFinderCopy(selectionCount: Int) {
        pendingCopy = (pasteboard.changeCount, selectionCount)
        capture = Task { [weak self] in
            // Finder processes the Copy event after this callback returns.
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let self, !Task.isCancelled else { return }
                self.captureFinderCopy()
                if self.pendingCopy == nil { return }
            }
            self?.pendingCopy = nil
        }
    }

    private func captureFinderCopy() {
        guard let pendingCopy, pasteboard.changeCount != pendingCopy.changeCount else { return }
        self.pendingCopy = nil
        let expectedCount = pendingCopy.changeCount + 1
        guard pasteboard.changeCount == expectedCount,
              pasteboard.types?.contains(Self.finderFileType) == true,
              let files = pasteboard.pasteboardItems?.filter({ $0.types.contains(.fileURL) }),
              files.count == pendingCopy.selectionCount, pasteboard.changeCount == expectedCount else { return }
        cutChangeCount = expectedCount
    }

    func consumeCut() -> Bool {
        captureFinderCopy()
        defer { cancelCut() }
        return cutChangeCount == pasteboard.changeCount
    }

    private func cancelCut() {
        capture?.cancel()
        capture = nil
        pendingCopy = nil
        cutChangeCount = nil
    }

    private func fileBrowser(pid: pid_t) -> (container: AXUIElement, focusedList: AXUIElement?)? {
        let finder = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(finder, 0.15)
        var element: AXUIElement? = attribute(kAXFocusedUIElementAttribute, of: finder)
        var focusedList: AXUIElement?
        for _ in 0..<8 {
            guard let candidate = element, let role: String = attribute(kAXRoleAttribute, of: candidate) else { return nil }
            let identifier: String? = attribute(kAXIdentifierAttribute, of: candidate)
            if ["IconView", "ListView", "ColumnView", "GalleryView", "DesktopView"].contains(identifier) {
                return (candidate, focusedList)
            }
            switch role {
            case "AXList", "AXTable", "AXOutline":
                if focusedList == nil { focusedList = candidate }
                element = attribute(kAXParentAttribute, of: candidate)
            case "AXCell", "AXRow", "AXImage", "AXGroup", "AXBrowser", "AXScrollArea", "AXColumn", "AXStaticText":
                element = attribute(kAXParentAttribute, of: candidate)
            default:
                return nil
            }
        }
        return nil
    }

    private func selectionCount(in browser: (container: AXUIElement, focusedList: AXUIElement?)) -> Int? {
        if let list = browser.focusedList { return selectedCount(of: list) }
        if let count = selectedCount(of: browser.container) { return count }
        // Column View exposes each column as a scroll area containing a list.
        let columns: [AXUIElement] = attribute(kAXVisibleColumnsAttribute, of: browser.container) ?? []
        for column in columns.reversed() {
            let children: [AXUIElement] = attribute(kAXChildrenAttribute, of: column) ?? []
            for child in children {
                if let count = selectedCount(of: child) { return count }
            }
        }
        return nil
    }

    private func selectedCount(of element: AXUIElement) -> Int? {
        for key in [kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute, kAXSelectedCellsAttribute] {
            if let items: [AXUIElement] = attribute(key, of: element), !items.isEmpty {
                return items.count
            }
        }
        return nil
    }

    private func attribute<T>(_ key: String, of element: AXUIElement) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
