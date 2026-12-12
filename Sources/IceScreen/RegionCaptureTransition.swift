import Foundation

/// Maps rectangles between two measured coordinate spaces, including partially visible crops.
struct RegionRectMapping {
    let scale: CGSize
    private let from: CGRect
    private let to: CGRect

    init(from: CGRect, to: CGRect) {
        self.from = from
        self.to = to
        scale = CGSize(width: to.width / from.width, height: to.height / from.height)
    }

    func rect(_ rect: CGRect) -> CGRect {
        CGRect(x: to.minX + (rect.minX - from.minX) * scale.width,
               y: to.minY + (rect.minY - from.minY) * scale.height,
               width: rect.width * scale.width, height: rect.height * scale.height)
    }

    func translation(at anchor: CGPoint) -> CGPoint {
        CGPoint(x: to.minX - from.minX + (to.width - from.width) * anchor.x,
                y: to.minY - from.minY + (to.height - from.height) * anchor.y)
    }
}

#if os(macOS)
import AppKit
import IceCore
import QuartzCore

@MainActor
final class RegionCaptureTransition {
    private let selection: CGRect
    private let crop: CGRect
    private let outline: CALayer
    let window: FloatingPanel
    private let canvas = NSView()
    private let clip = NSView()
    private weak var surface: PanelSurface?
    private var background: NSColor?
    private var surfaceOpacity: Float = 1
    private let reduceMotion: Bool?
    private var completion: (() -> Void)?
    private var firstFrameTimeout: Task<Void, Never>?
    private(set) var isRevealed = false
    private(set) var isFinished = false
    private static let curve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)

    convenience init?(quickCapture viewport: Viewport, in sourceFrame: CGRect) {
        guard let primary = NSScreen.screens.first, !sourceFrame.isEmpty else { return nil }
        let rect = viewport.screenRect(in: sourceFrame, desktopTop: primary.frame.maxY)
        self.init(selection: rect, crop: rect, outline: CaptureSelectionStyle.makeOutline())
    }

    init(selection: CGRect, crop: CGRect, outline: CALayer, reduceMotion: Bool? = nil) {
        self.selection = selection
        self.crop = crop
        self.outline = outline
        self.reduceMotion = reduceMotion
        window = FloatingPanel(contentRect: selection.insetBy(dx: -2, dy: -2), styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.setAccessibilityElement(false)
        canvas.wantsLayer = true
        canvas.setAccessibilityChildren([])
        window.contentView = canvas
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        canvas.addSubview(clip)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.layer?.addSublayer(outline)
        outline.zPosition = 1
        outline.frame = layerRect(selection.insetBy(dx: -1, dy: -1), in: canvas)
        CATransaction.commit()
        window.orderFrontRegardless()
    }

    func attach(to surface: PanelSurface, completion: @escaping () -> Void) {
        self.completion = completion
        guard let target = surface.window, target.alphaValue > 0,
              let layer = surface.layer, !surface.bounds.isEmpty else { finish(); return }
        self.surface = surface
        background = target.backgroundColor
        surfaceOpacity = layer.opacity
        // Keep the real window's event region at its resting position while its image travels.
        target.backgroundColor = NSColor.black.withAlphaComponent(1.0 / 255)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        window.collectionBehavior = target.collectionBehavior
        surface.frameView.releaseFrame()
        surface.frameView.onFirstFrameRendered = { [weak self] in self?.reveal() }
        surface.frameView.onRenderFailure = { [weak self] in self?.finish() }
        // A suspended stream can produce neither a complete frame nor an error.
        // Restore the panel without stopping capture if the source is slow to resume.
        firstFrameTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.finish()
        }
    }

    private func layerRect(_ screen: CGRect, in view: NSView) -> CGRect {
        view.convertToLayer(view.convert(window.convertFromScreen(screen), from: nil))
    }

    private func reveal() {
        guard !isFinished, !isRevealed, let surface, let target = surface.window,
              let controls = surface.layer, let image = surface.frameView.layer, let mask = clip.layer else { return }
        let view = surface.frameView
        let destination = target.convertToScreen(view.convert(view.bounds, to: nil))
        guard target.isVisible, !destination.isEmpty else { finish(); return }
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        isRevealed = true
        let reduceMotion = self.reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reduceMotion ? 0.15 : 0.32
        func animate(_ layer: CALayer, _ key: String, from: Any, to: Any, start: Double = 0, end: Double = 1) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration * (end - start)
            animation.fillMode = .backwards
            animation.timingFunction = Self.curve
            if start > 0 {
                animation.beginTime = duration * start
                let group = CAAnimationGroup()
                group.animations = [animation]
                group.duration = duration * end
                layer.add(group, forKey: "region." + key)
            } else {
                layer.add(animation, forKey: "region." + key)
            }
        }
        func move(_ layer: CALayer, from start: CGRect, to end: CGRect) {
            let mapping = RegionRectMapping(from: end, to: start)
            let translation = mapping.translation(at: layer.anchorPoint)
            var initial = CATransform3DMakeScale(mapping.scale.width, mapping.scale.height, 1)
            initial.m41 = translation.x
            initial.m42 = translation.y
            animate(layer, "transform", from: NSValue(caTransform3D: initial), to: NSValue(caTransform3D: CATransform3DIdentity))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in Task { @MainActor in self?.finish() } }
        if !reduceMotion {
            window.setFrame(selection.union(destination).insetBy(dx: -2, dy: -2), display: false)
            // The stationary controls must draw above the arriving image at the handoff.
            window.order(.below, relativeTo: target.windowNumber)
            window.hasShadow = target.hasShadow
            clip.frame = canvas.convert(window.convertFromScreen(destination), from: nil)
            view.transitionBackingScale = target.backingScaleFactor
            clip.addSubview(view)
            view.frame = clip.bounds
            canvas.layoutSubtreeIfNeeded()
            mask.opacity = Float(target.alphaValue)
            mask.cornerRadius = image.cornerRadius
            move(mask, from: layerRect(selection, in: canvas), to: layerRect(destination, in: canvas))
            animate(mask, "cornerRadius", from: 0, to: mask.cornerRadius)
            animate(image, "cornerRadius", from: 0, to: image.cornerRadius)
            animate(mask, "opacity", from: 1, to: mask.opacity)
            // Viewport clamps tiny selections. Reveal the additional captured pixels
            // from behind the selected edges as the frame moves to its final size.
            if crop != selection {
                let visible = layerRect(selection, in: clip), full = layerRect(crop, in: clip)
                let initial = RegionRectMapping(from: visible, to: mask.bounds).rect(full)
                move(image, from: initial, to: image.frame)
            }
            let first = layerRect(selection.insetBy(dx: -1, dy: -1), in: canvas)
            outline.frame = layerRect(destination.insetBy(dx: -1, dy: -1), in: canvas)
            move(outline, from: first, to: outline.frame)
            view.redraw()
        }
        outline.opacity = 0
        animate(outline, "opacity", from: 1, to: 0, end: reduceMotion ? 1 : 0.30)
        controls.opacity = surfaceOpacity
        animate(controls, "opacity", from: 0, to: surfaceOpacity, start: reduceMotion ? 0 : 0.50)
        CATransaction.commit()
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let surface {
            let view = surface.frameView
            view.onFirstFrameRendered = nil
            view.onRenderFailure = nil
            if view.superview === clip {
                let first = surface.subviews.first
                surface.addSubview(view, positioned: .below, relativeTo: first)
                view.transitionBackingScale = nil
                view.frame = surface.bounds
                view.layer?.removeAnimation(forKey: "region.transform")
                view.layer?.removeAnimation(forKey: "region.cornerRadius")
                view.redraw()
            }
            surface.layer?.removeAnimation(forKey: "region.opacity")
            surface.layer?.opacity = surfaceOpacity
            if let background { surface.window?.backgroundColor = background }
            surface.window?.invalidateShadow()
        }
        outline.removeFromSuperlayer()
        clip.layer?.removeAllAnimations()
        window.close()
        CATransaction.commit()
        let callback = completion
        completion = nil
        callback?()
    }
}
#endif
