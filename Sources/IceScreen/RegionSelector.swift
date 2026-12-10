#if os(macOS)
import AppKit
import IceCore

final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class RegionSelector {
    struct Selection {
        let viewport: Viewport
        let transition: RegionCaptureTransition
    }

    private var panel: NSPanel?
    var isPresented: Bool { panel != nil }
    private var completion: ((Selection?) -> Void)?

    func select(frame: CGRect, completion: @escaping (Selection?) -> Void) {
        cancel()
        self.completion = completion
        let desktopTop = NSScreen.screens.first?.frame.maxY ?? 0
        let screenFrame = CGRect(x: frame.minX, y: desktopTop - frame.maxY, width: frame.width, height: frame.height)
        let panel = SelectionPanel(contentRect: screenFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let surface = RegionSurface(frame: CGRect(origin: .zero, size: frame.size))
        surface.onSelection = { [weak self, weak surface] rect in
            guard let self, let surface, let window = surface.window, self.panel === window else { return }
            guard let rect else { self.cancel(); return }
            let size = surface.bounds.size
            let viewport = Viewport(rect: CGRect(x: rect.minX / size.width, y: rect.minY / size.height,
                                                 width: rect.width / size.width, height: rect.height / size.height))
            @MainActor func screenRect(_ rect: CGRect) -> CGRect { window.convertToScreen(surface.convert(rect, to: nil)) }
            let transition = RegionCaptureTransition(selection: screenRect(rect), crop: screenRect(viewport.sourceRect(in: size)),
                                                     outline: surface.outline)
            self.finish(Selection(viewport: viewport, transition: transition))
        }
        panel.contentView = surface
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(surface)
    }

    func cancel() { finish(nil) }

    private func finish(_ result: Selection?) {
        panel?.orderOut(nil)
        panel = nil
        let callback = completion
        completion = nil
        callback?(result)
    }
}

final class RegionSurface: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var onSelection: ((CGRect?) -> Void)?
    let outline = CALayer()
    private var start: CGPoint?
    private var selection: CGRect? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let selection, !selection.isEmpty {
                outline.isHidden = false
                outline.frame = convertToLayer(selection.insetBy(dx: -1, dy: -1))
            } else { outline.isHidden = true }
            CATransaction.commit()
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        outline.isHidden = true
        outline.borderColor = CaptureSelectionStyle.color.cgColor
        outline.borderWidth = 2
        layer?.addSublayer(outline)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.36).setFill()
        bounds.fill()
        if let selection {
            NSColor.clear.setFill()
            selection.fill(using: .copy)
        }
        let message = L10n.text("拖动选择捕获区域 · Esc 取消", "Drag to select a capture region · Esc to cancel")
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let available = CGRect(x: 12, y: 12, width: max(0, bounds.width - 24), height: max(0, bounds.height - 24))
        guard !available.isEmpty else { return }
        let textBounds = (message as NSString).boundingRect(with: CGSize(width: available.width, height: available.height),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        (message as NSString).draw(with: CGRect(x: available.minX, y: available.minY, width: available.width,
                                              height: min(available.height, ceil(textBounds.height))),
                                   options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine], attributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        selection = nil
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let end = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                           width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(bounds)
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        guard let selection, selection.width >= 4, selection.height >= 4 else { return }
        onSelection?(selection)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onSelection?(nil) }
    }
    override func rightMouseDown(with event: NSEvent) { onSelection?(nil) }
}
#endif
