import AppKit
import SwiftUI

final class ScreenshotOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class ScreenshotOverlayController: NSObject {
    private var windows: [NSWindow] = []
    private var canvasViews: [ScreenshotCanvasView] = []
    private var keyMonitor: Any?
    var onComplete: ((NSImage, Data, Bool) -> Void)? // image, pngData, isSave
    var onCancel: (() -> Void)?

    func show(capturedImage: CGImage, screenFrame: CGRect, scaleFactor: CGFloat) {
        close()

        let window = ScreenshotOverlayWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true

        let canvas = ScreenshotCanvasView(
            frame: CGRect(origin: .zero, size: screenFrame.size),
            capturedImage: capturedImage,
            screenFrame: screenFrame,
            scaleFactor: scaleFactor
        )

        canvas.onCopy = { [weak self] image, data in
            self?.close()
            self?.onComplete?(image, data, false)
        }

        canvas.onSave = { [weak self] image, data in
            self?.close()
            self?.onComplete?(image, data, true)
        }

        canvas.onCancel = { [weak self] in
            self?.close()
            self?.onCancel?()
        }

        let content = NSView(frame: canvas.frame)
        content.wantsLayer = true
        let frozenFrame = NSImageView(frame: content.bounds)
        frozenFrame.image = NSImage(cgImage: capturedImage, size: screenFrame.size)
        frozenFrame.imageScaling = .scaleAxesIndependently
        frozenFrame.autoresizingMask = [.width, .height]
        content.addSubview(frozenFrame)
        canvas.autoresizingMask = [.width, .height]
        content.addSubview(canvas)
        window.contentView = content
        windows.append(window)
        canvasViews.append(canvas)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(canvas)
        NSCursor.crosshair.set()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak canvas] event in
            if canvas?.handleKeyEvent(event) == true {
                return nil
            }
            return event
        }
    }

    func close() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
        canvasViews.removeAll()
    }
}

// MARK: - Canvas View
@MainActor
final class ScreenshotCanvasView: NSView, NSTextFieldDelegate {
    let capturedImage: CGImage
    let screenFrame: CGRect
    let scaleFactor: CGFloat

    var selectionRect: CGRect? {
        didSet {
            refreshSelectionUI()
        }
    }

    var activeTool: AnnotationTool = .pen {
        didSet {
            closeAnnotationPanel()
            toolbarHosting?.rootView = makeToolbarView()
            updateCursor()
        }
    }

    var activeColor: AnnotationColor = .red {
        didSet {
            closeAnnotationPanel()
            toolbarHosting?.rootView = makeToolbarView()
        }
    }

    var strokeWidth: CGFloat = 3.5
    let history = ScreenshotAnnotationHistory()

    var onCopy: ((NSImage, Data) -> Void)?
    var onSave: ((NSImage, Data) -> Void)?
    var onCancel: (() -> Void)?

    private var currentMousePoint: CGPoint?
    private var currentAnnotation: AnnotationItem?
    private var dragStart: CGPoint = .zero
    private var isSelecting = false
    private var isDrawing = false
    private var resizingHandle: HandleType?
    private var resizeGrabOffset: CGPoint = .zero
    private var hoveredHandle: HandleType? {
        didSet {
            if oldValue != hoveredHandle { needsDisplay = true }
        }
    }
    private var activeTextField: NSTextField?

    private var hintHosting: NSHostingView<ScreenshotCaptureHintView>?
    private var toolbarHosting: ScreenshotToolbarHostingView?
    private var panelHosting: NSHostingView<ScreenshotAnnotationPanelView>?
    private var isAdjustingSelection: Bool { isSelecting || resizingHandle != nil }

    enum HandleType: CaseIterable {
        case topLeft, topMid, topRight
        case midLeft, midRight
        case bottomLeft, bottomMid, bottomRight
    }

    init(frame: CGRect, capturedImage: CGImage, screenFrame: CGRect, scaleFactor: CGFloat) {
        self.capturedImage = capturedImage
        self.screenFrame = screenFrame
        self.scaleFactor = scaleFactor
        super.init(frame: frame)
        wantsLayer = true
        let hint = NSHostingView(rootView: ScreenshotCaptureHintView { [weak self] in
            self?.onCancel?()
        })
        hint.setAccessibilityIdentifier("ScreenshotCaptureHint")
        addSubview(hint)
        hintHosting = hint
        setupToolbar()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        window?.makeFirstResponder(self)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .cursorUpdate, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        ))
    }

    override func layout() {
        super.layout()
        if let hint = hintHosting {
            let size = hint.fittingSize
            let topInset = max(20, (window?.screen?.safeAreaInsets.top ?? 0) + 10)
            hint.frame = CGRect(x: (bounds.width - size.width) / 2, y: bounds.height - size.height - topInset,
                                width: size.width, height: size.height)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        currentMousePoint = pt
        updateCursor(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        currentMousePoint = nil
        hoveredHandle = nil
    }

    override func cursorUpdate(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateCursor(at: pt)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isAdjustingSelection {
            let cursor = resizingHandle.map(cursorForHandle) ?? .crosshair
            addCursorRect(bounds, cursor: cursor)
            return
        }
        addCursorRect(bounds, cursor: .crosshair)
        if let sel = selectionRect {
            addCursorRect(sel, cursor: activeToolCursor)
            for handle in HandleType.allCases {
                addCursorRect(hitRect(for: handle, in: sel), cursor: cursorForHandle(handle))
            }
        }
        if let toolbar = toolbarHosting, !toolbar.isHidden {
            addCursorRect(toolbar.frame, cursor: .pointingHand)
        }
        if let panel = panelHosting {
            addCursorRect(panel.frame, cursor: .pointingHand)
        }
    }

    private func updateCursor(at pt: CGPoint? = nil) {
        if isAdjustingSelection {
            hoveredHandle = nil
            let cursor = resizingHandle.map(cursorForHandle) ?? .crosshair
            cursor.set()
            return
        }
        let targetPt = pt ?? currentMousePoint ?? .zero
        if panelHosting?.frame.contains(targetPt) == true ||
            (toolbarHosting?.isHidden == false && toolbarHosting?.frame.contains(targetPt) == true) {
            hoveredHandle = nil
            NSCursor.pointingHand.set()
            return
        }
        if let sel = selectionRect {
            hoveredHandle = handleAtPoint(targetPt, for: sel)
            if let handle = hoveredHandle {
                cursorForHandle(handle).set()
            } else if sel.contains(targetPt) {
                activeToolCursor.set()
            } else {
                NSCursor.crosshair.set()
            }
        } else {
            hoveredHandle = nil
            NSCursor.crosshair.set()
        }
    }

    private func cursorForHandle(_ handle: HandleType) -> NSCursor {
        switch handle {
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            return NSCursor.crosshair
        case .topMid, .bottomMid:
            return NSCursor.resizeUpDown
        case .midLeft, .midRight:
            return NSCursor.resizeLeftRight
        }
    }

    private var activeToolCursor: NSCursor {
        switch activeTool {
        case .text:
            return NSCursor.iBeam
        case .pen, .line, .arrow, .rectangle, .highlight, .redact:
            return .crosshair
        }
    }

    private func handleCenter(_ handle: HandleType, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .topMid: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .midLeft: return CGPoint(x: rect.minX, y: rect.midY)
        case .midRight: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .bottomMid: return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        }
    }

    private func hitRect(for handle: HandleType, in rect: CGRect) -> CGRect {
        let center = handleCenter(handle, in: rect)
        let radius: CGFloat = 13
        // Keep the middle available for annotations even on narrow selections.
        let inwardX = min(radius, rect.width / 4)
        let inwardY = min(radius, rect.height / 4)
        let left = center.x == rect.maxX ? inwardX : radius
        let right = center.x == rect.minX ? inwardX : radius
        let bottom = center.y == rect.maxY ? inwardY : radius
        let top = center.y == rect.minY ? inwardY : radius
        return CGRect(x: center.x - left, y: center.y - bottom, width: left + right, height: bottom + top)
    }

    // MARK: - Toolbar Setup
    private func setupToolbar() {
        let hosting = ScreenshotToolbarHostingView(rootView: makeToolbarView())
        hosting.isHidden = true
        addSubview(hosting)
        self.toolbarHosting = hosting
    }

    private func makeToolbarView() -> ScreenshotToolbarView {
        ScreenshotToolbarView(
            activeTool: activeTool,
            activeColor: activeTool == .redact ? .black : activeColor,
            panelOpen: panelHosting != nil,
            onTogglePanel: { [weak self] in self?.toggleAnnotationPanel() },
            onCopy: { [weak self] in self?.performCopy() },
            onSave: { [weak self] in self?.performSave() },
            onCancel: { [weak self] in self?.onCancel?() }
        )
    }

    private func makeAnnotationPanel() -> ScreenshotAnnotationPanelView {
        ScreenshotAnnotationPanelView(
            activeTool: activeTool,
            activeColor: activeTool == .redact ? .black : activeColor,
            canUndo: history.canUndo,
            canRedo: history.canRedo,
            onSelectTool: { [weak self] tool in self?.activeTool = tool },
            onSelectColor: { [weak self] color in self?.activeColor = color },
            onUndo: { [weak self] in self?.updateAnnotationHistory(redo: false) },
            onRedo: { [weak self] in self?.updateAnnotationHistory(redo: true) }
        )
    }

    private func toggleAnnotationPanel() {
        if closeAnnotationPanel() { return }
        guard selectionRect != nil, toolbarHosting?.isHidden == false else { return }
        commitActiveText()
        let panel = NSHostingView(rootView: makeAnnotationPanel())
        addSubview(panel)
        panelHosting = panel
        positionAnnotationPanel()
        toolbarHosting?.rootView = makeToolbarView()
        window?.invalidateCursorRects(for: self)
    }

    @discardableResult
    private func closeAnnotationPanel() -> Bool {
        guard let panel = panelHosting else { return false }
        panel.removeFromSuperview()
        panelHosting = nil
        toolbarHosting?.rootView = makeToolbarView()
        window?.invalidateCursorRects(for: self)
        return true
    }

    private func positionAnnotationPanel() {
        guard let panel = panelHosting, let toolbar = toolbarHosting,
              let selectionRect else { return }
        let size = panel.fittingSize
        let margin: CGFloat = 10
        let gap: CGFloat = 8
        let below = toolbar.frame.minY - gap - size.height
        let above = toolbar.frame.maxY + gap
        let fitsBelow = below >= margin
        let fitsAbove = above + size.height <= bounds.height - margin
        let preferBelow = toolbar.frame.midY <= selectionRect.midY
        let y: CGFloat
        if fitsBelow && (preferBelow || !fitsAbove) {
            y = below
        } else if fitsAbove {
            y = above
        } else {
            y = max(margin, min(above, bounds.height - size.height - margin))
        }
        let x = max(margin, min(toolbar.frame.minX, bounds.width - size.width - margin))
        panel.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func updateAnnotationHistory(redo: Bool) {
        if redo { history.redo() } else { history.undo() }
        panelHosting?.rootView = makeAnnotationPanel()
        needsDisplay = true
    }

    private func refreshSelectionUI() {
        let hideHint = isAdjustingSelection || selectionRect != nil
        if let hintHosting, hintHosting.isHidden != hideHint {
            hintHosting.isHidden = hideHint
            window?.invalidateCursorRects(for: self)
        }
        updateToolbarPosition()
        needsDisplay = true
    }

    private func updateToolbarPosition() {
        guard !isAdjustingSelection, let sel = selectionRect, let toolbar = toolbarHosting else {
            closeAnnotationPanel()
            if let toolbarHosting, !toolbarHosting.isHidden {
                toolbarHosting.isHidden = true
                window?.invalidateCursorRects(for: self)
            }
            return
        }

        toolbar.rootView = makeToolbarView()
        let idealSize = toolbar.fittingSize
        toolbar.frame.size = idealSize
        toolbar.isHidden = false

        let gap: CGFloat = 16
        var originX = sel.midX - idealSize.width / 2
        var originY = sel.minY - idealSize.height - gap

        // Clamp horizontally
        originX = max(10, min(bounds.width - idealSize.width - 10, originX))

        // If not enough room below, place above selection
        if originY < 10 {
            originY = sel.maxY + gap
        }
        // If still offscreen at top, place inside bottom of selection
        if originY + idealSize.height > bounds.height - 10 {
            originY = max(10, min(sel.minY + gap, bounds.height - idealSize.height - 10))
        }

        toolbar.frame.origin = CGPoint(x: originX, y: originY)
        positionAnnotationPanel()
        window?.invalidateCursorRects(for: self)
        toolbar.window?.invalidateCursorRects(for: toolbar)
    }

    // MARK: - Drawing
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // Dim the static image underneath the canvas, cutting out the selection.
        let maskColor = NSColor.black.withAlphaComponent(0.48)
        maskColor.setFill()

        if let sel = selectionRect, sel.width > 0, sel.height > 0 {
            // Fill 4 rectangles around selection
            let topRect = CGRect(x: 0, y: sel.maxY, width: bounds.width, height: bounds.height - sel.maxY)
            let bottomRect = CGRect(x: 0, y: 0, width: bounds.width, height: sel.minY)
            let leftRect = CGRect(x: 0, y: sel.minY, width: sel.minX, height: sel.height)
            let rightRect = CGRect(x: sel.maxX, y: sel.minY, width: bounds.width - sel.maxX, height: sel.height)

            topRect.fill()
            bottomRect.fill()
            leftRect.fill()
            rightRect.fill()

            // 3. Draw dual border around selection with outer contrast glow
            let outerGlow = NSColor.black.withAlphaComponent(0.35)
            outerGlow.setStroke()
            let glowPath = NSBezierPath(rect: sel.insetBy(dx: -0.5, dy: -0.5))
            glowPath.lineWidth = 3.0
            glowPath.stroke()

            let strokeColor = NSColor(calibratedRed: 0.15, green: 0.60, blue: 1.0, alpha: 1.0)
            strokeColor.setStroke()
            let borderPath = NSBezierPath(rect: sel)
            borderPath.lineWidth = 2.0
            borderPath.stroke()

            if isAdjustingSelection {
                drawDimensionsPill(for: sel)
            } else {
                drawHandles(for: sel)
            }

            // Clip annotations to selection rectangle
            context.saveGState()
            context.clip(to: sel)

            let annotations = currentAnnotation.map { history.items + [$0] } ?? history.items
            for item in ScreenshotRenderer.redactionsOnTop(annotations) {
                ScreenshotRenderer.draw(item: item, in: context)
            }

            context.restoreGState()
        } else {
            bounds.fill()
        }
    }

    private func drawHandles(for rect: CGRect) {
        let accent = NSColor(calibratedRed: 0.15, green: 0.60, blue: 1.0, alpha: 1.0)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        shadow.set()

        for handle in HandleType.allCases {
            let center = handleCenter(handle, in: rect)
            let size: CGSize
            switch handle {
            case .topMid, .bottomMid: size = CGSize(width: 18, height: 10)
            case .midLeft, .midRight: size = CGSize(width: 10, height: 18)
            default: size = CGSize(width: 13, height: 13)
            }
            let handleRect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                    width: size.width, height: size.height)
            let path = NSBezierPath(roundedRect: handleRect, xRadius: 4, yRadius: 4)
            let isHovered = hoveredHandle == handle
            (isHovered ? accent : NSColor.white).setFill()
            path.fill()
            (isHovered ? NSColor.white : accent).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawDimensionsPill(for rect: CGRect) {
        let widthPx = Int(round(rect.width * scaleFactor))
        let heightPx = Int(round(rect.height * scaleFactor))
        let text = "\(widthPx) × \(heightPx) px"

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let size = attrText.size()

        let pillWidth = size.width + 16
        let pillHeight = size.height + 8
        var pillY = rect.maxY + 8
        if pillY + pillHeight > bounds.height - 10 {
            pillY = rect.minY - pillHeight - 8
        }
        let pillRect = CGRect(x: max(10, min(bounds.width - pillWidth - 10, rect.minX)),
                              y: max(10, pillY), width: pillWidth, height: pillHeight)

        let bg = NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6)
        NSColor.black.withAlphaComponent(0.82).setFill()
        bg.fill()

        let border = NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.20).setStroke()
        border.lineWidth = 1.0
        border.stroke()

        attrText.draw(at: CGPoint(x: pillRect.origin.x + 8, y: pillRect.origin.y + 4))
    }

    // MARK: - Mouse Handling
    override func mouseDown(with event: NSEvent) {
        if closeAnnotationPanel() { return }
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = pt

        commitActiveText()

        // 1. Check if clicking on resize handle
        if let sel = selectionRect, let handle = handleAtPoint(pt, for: sel) {
            let center = handleCenter(handle, in: sel)
            resizeGrabOffset = CGPoint(x: pt.x - center.x, y: pt.y - center.y)
            resizingHandle = handle
            refreshSelectionUI()
            return
        }

        // 2. Check if inside existing selection
        if let sel = selectionRect, sel.contains(pt) {
            // Draw annotation
            isDrawing = true
            currentAnnotation = AnnotationItem(
                tool: activeTool,
                startPoint: pt,
                endPoint: pt,
                points: [pt],
                text: "",
                color: activeColor.nsColor,
                strokeWidth: strokeWidth
            )
            needsDisplay = true
            return
        }

        // 3. Otherwise start brand new selection
        isSelecting = true
        history.clear()
        selectionRect = CGRect(origin: pt, size: .zero)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        if let handle = resizingHandle, let sel = selectionRect {
            let anchoredPoint = CGPoint(x: pt.x - resizeGrabOffset.x, y: pt.y - resizeGrabOffset.y)
            selectionRect = resize(rect: sel, handle: handle, to: anchoredPoint)
            return
        }

        if isSelecting {
            let x = min(dragStart.x, pt.x)
            let y = min(dragStart.y, pt.y)
            let w = abs(pt.x - dragStart.x)
            let h = abs(pt.y - dragStart.y)
            selectionRect = CGRect(x: x, y: y, width: w, height: h)
            return
        }

        if isDrawing, var current = currentAnnotation {
            current.endPoint = pt
            current.points.append(pt)
            currentAnnotation = current
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isSelecting {
            isSelecting = false
            if let sel = selectionRect, (sel.width < 10 || sel.height < 10) {
                selectionRect = nil
            } else {
                refreshSelectionUI()
            }
            return
        }

        if resizingHandle != nil {
            resizingHandle = nil
            refreshSelectionUI()
            return
        }

        if isDrawing {
            isDrawing = false
            if var current = currentAnnotation {
                if current.tool == .text {
                    showTextInput(at: current.startPoint)
                } else if current.tool == .redact {
                    current.endPoint = convert(event.locationInWindow, from: nil)
                    if !current.endpointBounds.isEmpty { history.add(current) }
                } else {
                    history.add(current)
                }
                currentAnnotation = nil
                needsDisplay = true
            }
        }
    }

    // MARK: - Text Annotation Input
    private func showTextInput(at point: CGPoint) {
        commitActiveText()

        let field = NSTextField(frame: CGRect(x: point.x, y: point.y - 12, width: 220, height: 26))
        field.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        field.textColor = activeColor.nsColor
        field.backgroundColor = NSColor.black.withAlphaComponent(0.80)
        field.isBordered = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.placeholderString = "Type annotation..."
        field.delegate = self
        addSubview(field)
        window?.makeFirstResponder(field)
        activeTextField = field
    }

    private func commitActiveText() {
        guard let field = activeTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            let item = AnnotationItem(
                tool: .text,
                startPoint: field.frame.origin,
                endPoint: field.frame.origin,
                text: text,
                color: activeColor.nsColor,
                strokeWidth: strokeWidth
            )
            history.add(item)
        }
        field.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(insertNewline(_:)) {
            commitActiveText()
            return true
        } else if commandSelector == #selector(cancelOperation(_:)) {
            activeTextField?.removeFromSuperview()
            activeTextField = nil
            window?.makeFirstResponder(self)
            needsDisplay = true
            return true
        }
        return false
    }

    // MARK: - Handle Detection & Resize
    private func handleAtPoint(_ pt: CGPoint, for rect: CGRect) -> HandleType? {
        var nearest: HandleType?
        var nearestDistance = CGFloat.infinity
        for handle in HandleType.allCases where hitRect(for: handle, in: rect).contains(pt) {
            let center = handleCenter(handle, in: rect)
            let distance = hypot(pt.x - center.x, pt.y - center.y)
            if distance < nearestDistance {
                nearest = handle
                nearestDistance = distance
            }
        }
        return nearest
    }

    private func resize(rect: CGRect, handle: HandleType, to pt: CGPoint) -> CGRect {
        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .topLeft: minX = min(pt.x, maxX - 10); maxY = max(pt.y, minY + 10)
        case .topMid: maxY = max(pt.y, minY + 10)
        case .topRight: maxX = max(pt.x, minX + 10); maxY = max(pt.y, minY + 10)
        case .midLeft: minX = min(pt.x, maxX - 10)
        case .midRight: maxX = max(pt.x, minX + 10)
        case .bottomLeft: minX = min(pt.x, maxX - 10); minY = min(pt.y, maxY - 10)
        case .bottomMid: minY = min(pt.y, maxY - 10)
        case .bottomRight: maxX = max(pt.x, minX + 10); minY = min(pt.y, maxY - 10)
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }



    // MARK: - Key Events
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        if let field = activeTextField {
            if event.keyCode == 36 { // Enter
                commitActiveText()
                return true
            } else if event.keyCode == 53 { // Esc
                field.removeFromSuperview()
                activeTextField = nil
                needsDisplay = true
                return true
            }
            return false
        }

        if event.keyCode == 53 { // Esc
            if !closeAnnotationPanel() { onCancel?() }
            return true
        }

        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "c" { // ⌘C
                performCopy()
                return true
            } else if key == "s" { // ⌘S
                performSave()
                return true
            } else if key == "z" {
                updateAnnotationHistory(redo: event.modifierFlags.contains(.shift))
                return true
            }
        }

        if event.keyCode == 36 { // Enter
            performCopy()
            return true
        }

        let key = event.charactersIgnoringModifiers?.lowercased()
        guard let tool = AnnotationTool.allCases.first(where: { $0.shortcutKey == key }) else { return false }
        activeTool = tool
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyEvent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Actions
    private func compositeSelection() -> (image: NSImage, pngData: Data)? {
        let sel = selectionRect ?? bounds
        guard sel.width > 5, sel.height > 5 else { return nil }
        commitActiveText()
        return ScreenshotRenderer.composite(
            sourceImage: capturedImage,
            selectionRect: sel,
            desktopBounds: bounds,
            annotations: history.items,
            screenScale: scaleFactor
        )
    }

    func performCopy() {
        if let result = compositeSelection() {
            onCopy?(result.image, result.pngData)
        }
    }

    func performSave() {
        if let result = compositeSelection() {
            onSave?(result.image, result.pngData)
        }
    }
}

// MARK: - Toolbar Hosting View with Pointer Cursor
final class ScreenshotToolbarHostingView: NSHostingView<ScreenshotToolbarView> {
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        NSCursor.pointingHand.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.pointingHand.set()
    }
}

private struct PointingHandHoverModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onHover { isHovered in
                if isHovered {
                    NSCursor.pointingHand.set()
                }
            }
    }
}

extension View {
    fileprivate func pointerOnHover() -> some View {
        self.modifier(PointingHandHoverModifier())
    }
}

private struct ScreenshotCaptureHintView: View {
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Label("Drag to capture", systemImage: "viewfinder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .allowsHitTesting(false)

            Button(action: onCancel) {
                HStack(spacing: 6) {
                    Text("Cancel")
                        .font(.system(size: 12, weight: .medium))
                    Text("Esc")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerOnHover()
            .help("Cancel screenshot (Esc)")
            .accessibilityIdentifier("ScreenshotHintCancel")
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(.white.opacity(0.19), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .fixedSize()
    }
}

// MARK: - Screenshot Toolbar and Annotation Panel
struct ScreenshotToolbarView: View {
    let activeTool: AnnotationTool
    let activeColor: AnnotationColor
    let panelOpen: Bool
    let onTogglePanel: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onTogglePanel) {
                HStack(spacing: 7) {
                    Image(systemName: activeTool.iconName)
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 18)
                    Text("Annotate")
                    AnnotationSwatch(color: activeColor)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    Image(systemName: panelOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .modifier(ScreenshotToolbarLabel())
            }
            .buttonStyle(ScreenshotToolbarButtonStyle(fill: panelOpen ? screenshotToolbarAccent : .white.opacity(0.10)))
            .accessibilityLabel("Annotate")
            .accessibilityValue("\(activeTool.rawValue), \(activeColor.rawValue)")
            .accessibilityIdentifier("ScreenshotToolbarAnnotate")

            Button(action: onCopy) {
                Label("Copy", systemImage: "doc.on.doc")
                    .modifier(ScreenshotToolbarLabel())
            }
            .buttonStyle(ScreenshotToolbarButtonStyle(fill: screenshotToolbarAccent))
            .help("Copy to Clipboard (⌘C / Enter)")
            .accessibilityIdentifier("ScreenshotToolbarCopy")

            Button(action: onSave) {
                Label("Save", systemImage: "square.and.arrow.down")
                    .modifier(ScreenshotToolbarLabel())
            }
            .buttonStyle(ScreenshotToolbarButtonStyle())
            .help("Save to ~/Screenshots (⌘S)")
            .accessibilityIdentifier("ScreenshotToolbarSave")

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ScreenshotToolbarButtonStyle())
            .help("Cancel (Esc)")
            .accessibilityLabel("Cancel")
            .accessibilityIdentifier("ScreenshotToolbarCancel")
        }
        .padding(6)
        .fixedSize()
        .background { ScreenshotControlBackground() }
    }
}

private struct ScreenshotToolbarLabel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 9)
            .frame(height: 34)
            .contentShape(Rectangle())
    }
}

private struct ScreenshotAnnotationPanelView: View {
    let activeTool: AnnotationTool
    let activeColor: AnnotationColor
    let canUndo: Bool
    let canRedo: Bool
    let onSelectTool: (AnnotationTool) -> Void
    let onSelectColor: (AnnotationColor) -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Grid(horizontalSpacing: 6, verticalSpacing: 5) {
                GridRow {
                    toolButton(.pen)
                    toolButton(.line)
                }
                GridRow {
                    toolButton(.arrow)
                    toolButton(.rectangle)
                }
                GridRow {
                    toolButton(.highlight)
                    toolButton(.text)
                }
                GridRow {
                    toolButton(.redact, width: 286)
                        .gridCellColumns(2)
                }
            }
            separator
            HStack(spacing: 8) {
                ForEach(AnnotationColor.allCases) { color in
                    Button { onSelectColor(color) } label: {
                        AnnotationSwatch(color: color)
                            .frame(width: 16, height: 16)
                            .padding(3)
                            .overlay {
                                Circle()
                                    .strokeBorder(.white.opacity(activeColor == color ? 0.95 : 0), lineWidth: 1.5)
                            }
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ScreenshotToolbarButtonStyle())
                    .help(color.rawValue)
                    .accessibilityLabel(color.rawValue)
                    .accessibilityAddTraits(activeColor == color ? .isSelected : [])
                    .accessibilityIdentifier("ScreenshotColor_\(color.rawValue)")
                }
            }
            .disabled(activeTool == .redact)
            separator
            HStack(spacing: 6) {
                Button(action: onUndo) {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                        .modifier(ScreenshotToolbarLabel())
                }
                .buttonStyle(ScreenshotToolbarButtonStyle())
                .disabled(!canUndo)
                .help("Undo (⌘Z)")
                .accessibilityIdentifier("ScreenshotToolbarUndo")

                Button(action: onRedo) {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                        .modifier(ScreenshotToolbarLabel())
                }
                .buttonStyle(ScreenshotToolbarButtonStyle())
                .disabled(!canRedo)
                .help("Redo (⌘⇧Z)")
                .accessibilityIdentifier("ScreenshotToolbarRedo")
            }
        }
        .padding(10)
        .fixedSize()
        .background { ScreenshotControlBackground() }
    }

    private var separator: some View {
        Rectangle()
            .fill(.white.opacity(0.15))
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private func toolButton(_ tool: AnnotationTool, width: CGFloat = 140) -> some View {
        Button {
            onSelectTool(tool)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: tool.iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 18)
                Text(tool.rawValue)
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text(tool.shortcutKey.uppercased())
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(ScreenshotToolbarButtonStyle(fill: activeTool == tool ? screenshotToolbarAccent : .white.opacity(0.06)))
        .help("\(tool == .redact ? "Solid redaction" : tool.rawValue) (\(tool.shortcutKey.uppercased()))")
        .accessibilityLabel(tool.rawValue)
        .accessibilityAddTraits(activeTool == tool ? .isSelected : [])
        .accessibilityIdentifier("ScreenshotTool_\(tool.rawValue)")
    }
}

private var screenshotToolbarAccent: Color {
    Color(red: 0.12, green: 0.36, blue: 0.69)
}

private struct AnnotationSwatch: View {
    let color: AnnotationColor

    var body: some View {
        Circle()
            .fill(Color(nsColor: color.nsColor))
            .overlay { Circle().strokeBorder(.white.opacity(0.30), lineWidth: 1) }
    }
}

private struct ScreenshotControlBackground: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13)
        shape.fill(Color(red: 0.10, green: 0.12, blue: 0.16).opacity(0.96))
            .overlay { shape.strokeBorder(.white.opacity(0.20), lineWidth: 1) }
            .shadow(color: .black.opacity(0.45), radius: 12, y: 5)
            .allowsHitTesting(false)
    }
}

private struct ScreenshotToolbarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var fill: Color = .clear

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .foregroundStyle(.white)
            .background(fill, in: shape)
            .overlay {
                shape.fill(.white.opacity(configuration.isPressed ? 0.14 : 0))
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled ? 1 : 0.35)
    }
}
