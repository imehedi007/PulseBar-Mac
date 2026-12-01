import Foundation
import AppKit
import ScreenCaptureKit
import Testing
@testable import PulseBar

struct ScreenshotTests {
    @MainActor @Test func screenshotPreferencesPersistenceAndDefaults() throws {
        let name = "PulseBarScreenshotTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let settings = SettingsManager(defaults: defaults)
        #expect(settings.preferences.screenshotEnabled == true)
        #expect(settings.preferences.screenshotAutoSave == false)
        #expect(settings.preferences.screenshotSaveDirectory == "~/Screenshots")
        #expect(settings.preferences.screenshotTouchBarEnabled == false)
        #expect(settings.preferences.screenshotNativeTouchBarInterceptEnabled == true)

        settings.update {
            $0.screenshotEnabled = false
            $0.screenshotAutoSave = true
            $0.screenshotSaveDirectory = "~/Downloads/Captures"
            $0.screenshotTouchBarEnabled = true
            $0.screenshotNativeTouchBarInterceptEnabled = false
        }

        let restored = SettingsManager(defaults: defaults)
        #expect(restored.preferences.screenshotEnabled == false)
        #expect(restored.preferences.screenshotAutoSave == true)
        #expect(restored.preferences.screenshotSaveDirectory == "~/Downloads/Captures")
        #expect(restored.preferences.screenshotTouchBarEnabled == true)
        #expect(restored.preferences.screenshotNativeTouchBarInterceptEnabled == false)
    }

    @MainActor @Test func screenshotHotKeyLifecycle() {
        let hotKey = ScreenshotHotKey()
        #expect(!hotKey.isRegistered)

        hotKey.register()
        // If Carbon hotkey succeeds, isRegistered is true and conflictError is nil
        if hotKey.isRegistered {
            #expect(hotKey.conflictError == nil)
        }
        hotKey.unregister()
        #expect(!hotKey.isRegistered)
    }

    @MainActor @Test func screenshotTouchBarControllerLifecycle() {
        let touchBar = ScreenshotTouchBarController()
        #expect(touchBar.isControlStripPresent == false)

        var triggered = false
        touchBar.onTrigger = {
            triggered = true
        }

        touchBar.setControlStripPresence(true)
        if touchBar.isTouchBarSupported {
            #expect(touchBar.isControlStripPresent == true)
        }

        touchBar.setControlStripPresence(false)
        #expect(touchBar.isControlStripPresent == false)

        touchBar.setNativeInterception(true)
        #expect(touchBar.isInterceptingNative == true)
        touchBar.setNativeInterception(false)
        #expect(touchBar.isInterceptingNative == false)

        touchBar.tearDown()
        #expect(touchBar.isControlStripPresent == false)
        #expect(touchBar.isInterceptingNative == false)
        #expect(!triggered)
    }

    @MainActor @Test func captureOmitsCursorAndKeepsRetinaResolution() {
        let size = CGSize(width: 1440, height: 900)
        let configuration = ScreenshotCaptureService.streamCaptureConfiguration(size: size, scale: 2)
        #expect(!configuration.showsCursor)
        #expect(configuration.width == 2880)
        #expect(configuration.height == 1800)

        if #available(macOS 26.0, *) {
            let screenshot = ScreenshotCaptureService.screenshotConfiguration(size: size, scale: 2)
            #expect(!screenshot.showsCursor)
            #expect(screenshot.width == 2880)
            #expect(screenshot.height == 1800)
        }
    }

    @Test func annotationToolsAndColors() {
        for tool in AnnotationTool.allCases {
            #expect(!tool.id.isEmpty)
            #expect(!tool.iconName.isEmpty)
        }

        for col in AnnotationColor.allCases {
            #expect(!col.id.isEmpty)
            #expect(col.nsColor.cgColor.alpha > 0)
        }
    }

    @Test func annotationHistoryUndoRedo() {
        let history = ScreenshotAnnotationHistory()
        #expect(!history.canUndo)
        #expect(!history.canRedo)
        #expect(history.items.isEmpty)

        let item1 = AnnotationItem(
            tool: .arrow,
            startPoint: CGPoint(x: 10, y: 10),
            endPoint: CGPoint(x: 50, y: 50),
            color: .red,
            strokeWidth: 3.0
        )
        history.add(item1)
        #expect(history.items.count == 1)
        #expect(history.canUndo)
        #expect(!history.canRedo)

        let item2 = AnnotationItem(
            tool: .rectangle,
            startPoint: CGPoint(x: 20, y: 20),
            endPoint: CGPoint(x: 60, y: 60),
            color: .blue,
            strokeWidth: 2.0
        )
        history.add(item2)
        #expect(history.items.count == 2)

        history.undo()
        #expect(history.items.count == 1)
        #expect(history.items.first?.tool == .arrow)
        #expect(history.canUndo)
        #expect(history.canRedo)

        history.redo()
        #expect(history.items.count == 2)
        #expect(history.items.last?.tool == .rectangle)
        #expect(!history.canRedo)

        history.clear()
        #expect(history.items.isEmpty)
        #expect(history.canUndo)
        history.undo()
        #expect(history.items.count == 2)
    }

    @Test func filenameFormatting() {
        var components = DateComponents()
        components.year = 2026
        components.month = 11
        components.day = 20
        components.hour = 14
        components.minute = 30
        components.second = 45
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(from: components) else { return }

        let filename = ScreenshotManager.formatFilename(date)
        #expect(filename == "Screenshot 2026-11-20 at 14.30.45.png")
    }

    @Test func screenshotRendererCompositing() throws {
        // Create a 200x200 test CGImage
        let width = 200
        let height = 200
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))

        context.setFillColor(NSColor.darkGray.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let sourceCG = try #require(context.makeImage())

        // Annotations inside cropRect (20, 20, 100, 100)
        let crop = CGRect(x: 20, y: 20, width: 100, height: 100)
        let arrow = AnnotationItem(tool: .arrow, startPoint: CGPoint(x: 30, y: 30), endPoint: CGPoint(x: 80, y: 80), color: .red, strokeWidth: 4.0)
        let rect = AnnotationItem(tool: .rectangle, startPoint: CGPoint(x: 40, y: 40), endPoint: CGPoint(x: 90, y: 90), color: .yellow, strokeWidth: 2.0)
        let pen = AnnotationItem(tool: .pen, startPoint: CGPoint(x: 25, y: 25), endPoint: CGPoint(x: 65, y: 65), points: [CGPoint(x: 25, y: 25), CGPoint(x: 45, y: 50), CGPoint(x: 65, y: 65)], color: .green, strokeWidth: 3.0)
        let text = AnnotationItem(tool: .text, startPoint: CGPoint(x: 30, y: 30), endPoint: CGPoint(x: 30, y: 30), text: "PulseBar Note", color: .white, strokeWidth: 1.0)

        let result = ScreenshotRenderer.composite(
            sourceImage: sourceCG,
            cropRect: crop,
            annotations: [arrow, rect, pen, text],
            screenScale: 2.0 // Retina
        )

        let composite = try #require(result)
        #expect(composite.image.size.width == 100)
        #expect(composite.image.size.height == 100)
        #expect(!composite.pngData.isEmpty)

        // Verify PNG magic bytes
        let magic = [UInt8](composite.pngData.prefix(4))
        #expect(magic == [0x89, 0x50, 0x4E, 0x47]) // PNG header
    }

    @MainActor @Test func screenshotSaveAndAutoSaveWorkflow() throws {
        let name = "PulseBarScreenshotSaveTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = SettingsManager(defaults: defaults)
        settings.update {
            $0.screenshotSaveDirectory = tempDir.path
            $0.screenshotAutoSave = true
        }

        let manager = ScreenshotManager(settings: settings)
        #expect(manager.isEnabled)

        // Test saving
        let dummyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let savedURL = try #require(manager.saveScreenshot(data: dummyPNG))
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        #expect(manager.lastSavedURL == savedURL)

        // Test clipboard copy
        let image = NSImage(size: NSSize(width: 10, height: 10))
        manager.copyToClipboard(image: image, data: dummyPNG, alsoAutoSave: true)
        let pb = NSPasteboard.general
        #expect(pb.data(forType: .png) == dummyPNG)

        // Toggle disable
        manager.setEnabled(false)
        #expect(!manager.isEnabled)
    }

    @MainActor @Test func screenshotsSavedInSameSecondKeepSeparateFiles() throws {
        let name = "PulseBarScreenshotCollisionTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsManager(defaults: defaults)
        settings.update {
            $0.screenshotEnabled = false
            $0.screenshotSaveDirectory = directory.path
        }
        let manager = ScreenshotManager(settings: settings)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Data([1])
        let second = Data([2])
        let third = Data([3])

        let firstURL = try #require(manager.saveScreenshot(data: first, date: date))
        let secondURL = try #require(manager.saveScreenshot(data: second, date: date))
        let thirdURL = try #require(manager.saveScreenshot(data: third, date: date))

        #expect(firstURL.lastPathComponent == ScreenshotManager.formatFilename(date))
        #expect(Set([firstURL, secondURL, thirdURL]).count == 3)
        #expect(try Data(contentsOf: firstURL) == first)
        #expect(try Data(contentsOf: secondURL) == second)
        #expect(try Data(contentsOf: thirdURL) == third)
        #expect(manager.lastSavedURL == thirdURL)

        let stem = firstURL.deletingPathExtension().lastPathComponent
        for suffix in 4..<1000 {
            try first.write(to: directory.appendingPathComponent("\(stem)-\(suffix).png"))
        }

        let lastURL = try #require(manager.saveScreenshot(data: second, date: date))
        #expect(lastURL.lastPathComponent == "\(stem)-1000.png")
        #expect(manager.saveScreenshot(data: third, date: date) == nil)
        #expect(manager.lastSavedURL == lastURL)
        #expect(try Data(contentsOf: lastURL) == second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1000)
    }

    @MainActor @Test func captureHintAndToolbarFollowSelectionDrag() throws {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let context = try #require(CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let canvas = ScreenshotCanvasView(frame: frame, capturedImage: image, screenFrame: frame, scaleFactor: 1)
        let hint = try #require(canvas.subviews.first { $0.accessibilityIdentifier() == "ScreenshotCaptureHint" })
        let toolbar = try #require(canvas.subviews.compactMap { $0 as? ScreenshotToolbarHostingView }.first)

        func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }

        #expect(!hint.isHidden)
        #expect(toolbar.isHidden)

        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 100, y: 140))
        #expect(hint.isHidden)
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 100, y: 140))
        #expect(canvas.selectionRect == nil)
        #expect(!hint.isHidden)
        #expect(toolbar.isHidden)

        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 100, y: 140))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 420, y: 340))
        #expect(canvas.selectionRect == CGRect(x: 100, y: 140, width: 320, height: 200))
        #expect(hint.isHidden)
        #expect(toolbar.isHidden)

        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 420, y: 340))
        #expect(hint.isHidden)
        #expect(!toolbar.isHidden)

        // Grab the corner outside its visible shape without snapping it to the pointer.
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 431, y: 351))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 471, y: 381))
        #expect(canvas.selectionRect == CGRect(x: 100, y: 140, width: 360, height: 230))
        #expect(toolbar.isHidden)
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 471, y: 381))
        #expect(!toolbar.isHidden)

        // The center of a narrow selection still accepts annotations.
        let narrowSelection = CGRect(x: 100, y: 140, width: 18, height: 18)
        canvas.selectionRect = narrowSelection
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 109, y: 149))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 111, y: 150))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 111, y: 150))
        #expect(canvas.selectionRect == narrowSelection)
        #expect(canvas.history.items.count == 1)
    }

    @MainActor @Test func solidRedactionFlattensCopyAndSaveAndSupportsUndo() throws {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = try #require(CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        source.setFillColor(NSColor.red.cgColor)
        source.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        let image = try #require(source.makeImage())
        let canvas = ScreenshotCanvasView(frame: frame, capturedImage: image, screenFrame: frame, scaleFactor: 2)
        canvas.selectionRect = CGRect(x: 5, y: 5, width: 90, height: 90)
        canvas.activeColor = .white

        func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }

        let redactKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "d", charactersIgnoringModifiers: "d",
            isARepeat: false, keyCode: 2
        ))
        #expect(canvas.handleKeyEvent(redactKey))
        #expect(canvas.activeTool == .redact)

        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 60, y: 60))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 60, y: 60))
        #expect(!canvas.history.canUndo)

        // Reverse drag with fractional edges. Release extends beyond the last drag event.
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 42.75, y: 50.25))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 26, y: 29))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 25.25, y: 28.25))
        #expect(canvas.history.items.map(\.tool) == [.redact])

        var copiedPNG: Data?
        var copiedTIFF: Data?
        var savedPNG: Data?
        canvas.onCopy = { image, data in
            copiedPNG = data
            copiedTIFF = image.tiffRepresentation
        }
        canvas.onSave = { _, data in savedPNG = data }
        canvas.performCopy()
        canvas.performSave()

        for data in [copiedPNG, copiedTIFF, savedPNG] {
            let encoded = try #require(data)
            let bitmap = try #require(NSBitmapImageRep(data: encoded))
            #expect(bitmap.pixelsWide == 180)
            #expect(bitmap.pixelsHigh == 180)
            for y in 89..<134 {
                for x in 40..<76 {
                    let color = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                    #expect(color.redComponent == 0 && color.greenComponent == 0 && color.blueComponent == 0)
                    #expect(color.alphaComponent == 1)
                }
            }
            #expect(try #require(bitmap.colorAt(x: 39, y: 100)).redComponent > 0.8)
        }

        let undoKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "z", charactersIgnoringModifiers: "z",
            isARepeat: false, keyCode: 6
        ))
        #expect(canvas.handleKeyEvent(undoKey))
        canvas.performCopy()
        let undonePNG = try #require(copiedPNG)
        let undone = try #require(NSBitmapImageRep(data: undonePNG))
        #expect(try #require(undone.colorAt(x: 53, y: 100)).redComponent > 0.8)

        canvas.history.redo()
        canvas.history.add(AnnotationItem(
            tool: .line, startPoint: CGPoint(x: 18, y: 45), endPoint: CGPoint(x: 55, y: 45),
            color: .white, strokeWidth: 4
        ))
        canvas.performSave()
        let layeredPNG = try #require(savedPNG)
        let layered = try #require(NSBitmapImageRep(data: layeredPNG))
        #expect(try #require(layered.colorAt(x: 53, y: 100)).redComponent == 0)
        #expect(try #require(layered.colorAt(x: 30, y: 100)).greenComponent > 0.8)
    }

    @Test func straightLineExportsOnlyTheSegmentBetweenItsEndpoints() throws {
        let size = 64
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        context.setFillColor(NSColor.black.cgColor)
        context.fill(bounds)
        let source = try #require(context.makeImage())
        let line = AnnotationItem(
            tool: .line, startPoint: CGPoint(x: 12, y: 32), endPoint: CGPoint(x: 50, y: 32),
            points: [CGPoint(x: 12, y: 32), CGPoint(x: 30, y: 50), CGPoint(x: 50, y: 32)],
            color: .red, strokeWidth: 3
        )

        let export = try #require(ScreenshotRenderer.composite(
            sourceImage: source, selectionRect: bounds, desktopBounds: bounds, annotations: [line], screenScale: 1
        ))
        let bitmap = try #require(NSBitmapImageRep(data: export.pngData))
        #expect(try #require(bitmap.colorAt(x: 30, y: 32)).redComponent > 0.8)
        #expect(try #require(bitmap.colorAt(x: 30, y: 14)).redComponent < 0.1)
        #expect(try #require(bitmap.colorAt(x: 44, y: 28)).redComponent < 0.1)
    }

    @MainActor @Test func overlayKeyboardEventHandling() throws {
        // Create dummy CGImage
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        let img = try #require(context.makeImage())

        let canvas = ScreenshotCanvasView(
            frame: CGRect(x: 0, y: 0, width: 200, height: 200),
            capturedImage: img,
            screenFrame: CGRect(x: 0, y: 0, width: 200, height: 200),
            scaleFactor: 1.0
        )

        var cancelled = false
        canvas.onCancel = { cancelled = true }

        var copied = false
        canvas.onCopy = { _, _ in copied = true }

        // Esc key (code 53)
        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        #expect(canvas.handleKeyEvent(escEvent) == true)
        #expect(cancelled == true)

        // ⌘C key (code 8)
        let cmdCEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8
        ))
        #expect(canvas.handleKeyEvent(cmdCEvent) == true)
        #expect(copied == true)

        // Tool hotkeys: 'a' for arrow
        let aEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0
        ))
        #expect(canvas.handleKeyEvent(aEvent) == true)
        #expect(canvas.activeTool == .arrow)

        let lineEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "l", charactersIgnoringModifiers: "l",
            isARepeat: false, keyCode: 37
        ))
        #expect(canvas.handleKeyEvent(lineEvent))
        #expect(canvas.activeTool == .line)
    }

    @Test func annotationCoordinateAlignmentWithoutVerticalShift() throws {
        // Desktop: 200 x 200 points, scale = 2.0 (400 x 400 pixels).
        let scale: CGFloat = 2.0
        let desktopBounds = CGRect(x: 0, y: 0, width: 200, height: 200)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let desktopCtx = try #require(CGContext(
            data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 1600,
            space: colorSpace, bitmapInfo: bitmapInfo
        ))

        desktopCtx.setFillColor(NSColor.black.cgColor)
        desktopCtx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))

        // Feature near top of desktop at AppKit point (50, 150) -> x=100, y=300 in desktopCtx
        desktopCtx.setFillColor(NSColor.red.cgColor)
        desktopCtx.fill(CGRect(x: 100, y: 300, width: 20, height: 20))
        let sourceCG = try #require(desktopCtx.makeImage())

        // Selection: y=120..180 (height 60). Feature at y=150 is near the top of this selection.
        let sel = CGRect(x: 20, y: 120, width: 100, height: 60)

        // Draw a green rectangle annotation right over the feature at (50, 150)
        let rect = AnnotationItem(
            tool: .rectangle,
            startPoint: CGPoint(x: 45, y: 145),
            endPoint: CGPoint(x: 65, y: 165),
            color: .green,
            strokeWidth: 2.0
        )

        let result = try #require(ScreenshotRenderer.composite(
            sourceImage: sourceCG,
            selectionRect: sel,
            desktopBounds: desktopBounds,
            annotations: [rect],
            screenScale: scale
        ))

        #expect(result.image.size.width == 100)
        #expect(result.image.size.height == 60)

        // Verify the green rectangle was rendered at the exact feature position, NOT shifted downwards
        let finalCG = try #require(result.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try #require(finalCG.dataProvider?.data)
        let ptr = CFDataGetBytePtr(data)

        // Rect starts at AppKit y=145 inside sel(minY=120, height=60).
        // In compCtx: scaledY = (145 - 120) * 2 = 50.
        // In finalCG (row 0 is top), contextY = 50 is row = targetHeight - 50 = 120 - 50 = 70.
        // Along col = 60 (between x=50 and x=90):
        let targetWidth = 200
        let row = 70
        let col = 60
        let offset = (row * targetWidth + col) * 4

        // Expect green stroke border to be prominent at this location
        #expect(ptr?[offset + 1] ?? 0 > 200)
    }
}
