import Foundation

struct SettingsPageMotion {
    let keyboard: Bool
    let reduceMotion: Bool
    var duration: TimeInterval { reduceMotion ? 0.15 : (keyboard ? 0.19 : 0.28) }

    // The leading edge leaves first and the trailing edge arrives last. Cap the
    // stretch even when jumping across all seven rows, including the section gap.
    static func selectionFrame(from start: CGRect, to end: CGRect, at progress: CGFloat) -> CGRect {
        if progress <= 0 || start == end { return start }
        if progress >= 1 { return end }
        func ease(_ value: CGFloat) -> CGFloat {
            let t = min(1, max(0, value))
            return t * t * (3 - 2 * t)
        }
        let leading = ease(progress / 0.85)
        let trailing = ease((progress - 0.15) / 0.85)
        let travel = (leading + trailing) / 2
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * travel }
        let restingHeight = mix(start.height, end.height)
        let stretch = min(abs(end.midY - start.midY), restingHeight * 2) * (leading - trailing)
        let pulse = sin(.pi * progress)
        let height = (restingHeight + stretch) * (1 - 0.15 * pulse * pulse)
        let width = mix(start.width, end.width)
        return CGRect(x: mix(start.midX, end.midX) - width / 2,
                      y: mix(start.midY, end.midY) - height / 2, width: width, height: height)
    }

    func fade(entering: Bool) -> (delay: TimeInterval, duration: TimeInterval) {
        if reduceMotion { return (0, duration) }
        return entering ? (duration * 0.50, duration * 0.50) : (0, duration * 0.30)
    }
}

#if os(macOS)
import AppKit
import QuartzCore
import SwiftUI

struct SettingsNavigationMotion: TransactionKey {
    static let defaultValue: SettingsPageMotion? = nil
}

struct SettingsDetailTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .transaction { transaction in
                guard let motion = transaction[SettingsNavigationMotion.self] else { return }
                let fade = motion.fade(entering: phase != .didDisappear)
                transaction.animation = .easeInOut(duration: fade.duration).delay(fade.delay)
            }
            .offset(x: !reduceMotion && phase == .willAppear ? -10 : 0)
            .allowsHitTesting(phase != .didDisappear)
            .accessibilityHidden(phase == .didDisappear)
    }
}

/// Measure the actual List row, including the separate About section. The
/// marker has no drawing, accessibility element, or input surface of its own.
struct SettingsRowAnchor: NSViewRepresentable {
    let page: SettingsPage
    let sidebar: SettingsSidebarMotion

    final class Marker: NSView {
        weak var sidebar: SettingsSidebarMotion?
        fileprivate(set) var page: SettingsPage?
        var row: NSTableRowView? {
            var ancestor = superview
            while let view = ancestor {
                if let row = view as? NSTableRowView { return row }
                ancestor = view.superview
            }
            return nil
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, let row { sidebar?.detach(row) }
            super.viewWillMove(toWindow: newWindow)
        }
    }

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.setAccessibilityElement(false)
        return marker
    }
    func updateNSView(_ marker: Marker, context: Context) {
        marker.sidebar = sidebar
        sidebar.register(marker, for: page)
    }
}

@MainActor
final class SettingsSidebarMotion: ObservableObject {
    private struct Anchor { weak var marker: SettingsRowAnchor.Marker? }
    private var anchors: [SettingsPage: Anchor] = [:]
    private var flight: Flight?
    private static let animationKey = "IceScreen.settings.selection"

    func register(_ marker: SettingsRowAnchor.Marker, for page: SettingsPage) {
        if let previous = marker.page, previous != page, anchors[previous]?.marker === marker {
            if let row = marker.row { detach(row) }
            anchors.removeValue(forKey: previous)
        }
        marker.page = page
        anchors[page] = Anchor(marker: marker)
    }

    func detach(_ row: NSTableRowView) {
        if flight?.row === row || flight?.source === row { stop() }
    }

    func stop(in window: NSWindow) {
        if flight?.row.window === window { stop() }
    }

    func stop() {
        guard let flight else { return }
        self.flight = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in flight.layers { layer.removeAnimation(forKey: Self.animationKey) }
        flight.row.clipsToBounds = flight.clipped
        flight.row.layer?.masksToBounds = flight.masked
        flight.row.layer?.zPosition = flight.zPosition
        flight.source.selectionHighlightStyle = flight.sourceStyle
        for view in flight.temporaryBacking.reversed() { view.wantsLayer = false }
        CATransaction.commit()
    }

    func move(from oldPage: SettingsPage, to newPage: SettingsPage, motion: SettingsPageMotion) {
        let displayed = flight?.visibleScreenRect()
        stop()
        guard !motion.reduceMotion, let source = anchors[oldPage]?.marker?.row,
              let marker = anchors[newPage]?.marker, let row = marker.row, source !== row,
              let window = row.window, window.isVisible, source.window === window,
              !row.visibleRect.isEmpty, !source.visibleRect.isEmpty else { return }

        // A sidebar row has one cell. Move AppKit's actual selection drawing
        // and apply the inverse transform to the cell containing the label.
        var cell: NSView = marker
        if row.numberOfColumns > 0, let column = row.view(atColumn: 0) as? NSView { cell = column }
        while let outer = cell.superview, outer !== row { cell = outer }
        guard cell.superview === row else { return }
        let views = [row, cell]
        var temporaryBacking: [NSView] = []
        for view in views where view.layer == nil {
            temporaryBacking.append(view)
            view.wantsLayer = true
        }
        defer {
            if self.flight == nil {
                for view in temporaryBacking.reversed() { view.wantsLayer = false }
            }
        }
        let layers = views.compactMap(\.layer)
        guard layers.count == views.count, let layer = layers.first, let reference = layer.superlayer else { return }
        let screenRect = displayed ?? window.convertToScreen(source.convert(source.bounds, to: nil))
        let local = row.convertToLayer(row.convert(window.convertFromScreen(screenRect), from: nil))
        let start = layer.convert(local, to: reference)
        let end = layer.convert(layer.bounds, to: reference)
        guard !start.isEmpty, !end.isEmpty, start != end else { return }
        let flight = Flight(source: source, row: row, layers: layers, temporaryBacking: temporaryBacking,
                            start: start, end: end, duration: motion.duration)
        self.flight = flight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak flight] in
            Task { @MainActor in
                if let flight, self?.flight === flight { self?.stop() }
            }
        }
        source.selectionHighlightStyle = .none
        row.clipsToBounds = false
        layer.masksToBounds = false
        layer.zPosition = flight.zPosition - 1 // Let other rows' labels draw over the travelling highlight.
        let frames = (0...32).map { SettingsPageMotion.selectionFrame(from: start, to: end, at: CGFloat($0) / 32) }
        for moving in flight.layers {
            let anchor = reference.convert(moving.position, from: moving.superlayer)
            let animation = CAKeyframeAnimation(keyPath: "transform")
            animation.values = frames.map { frame in
                let from = moving === layer ? end : frame
                let to = moving === layer ? frame : end
                let sx = to.width / from.width, sy = to.height / from.height
                let mapped = CGPoint(x: to.minX + (anchor.x - from.minX) * sx,
                                     y: to.minY + (anchor.y - from.minY) * sy)
                let point = reference.convert(mapped, to: moving.superlayer)
                var transform = CATransform3DMakeScale(sx, sy, 1)
                transform.m41 = point.x - moving.position.x
                transform.m42 = point.y - moving.position.y
                return NSValue(caTransform3D: CATransform3DConcat(moving.transform, transform))
            }
            animation.duration = motion.duration
            animation.beginTime = moving.convertTime(flight.startedAt, from: nil)
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            moving.add(animation, forKey: Self.animationKey)
        }
        CATransaction.commit()
    }

    @MainActor private final class Flight {
        let source: NSTableRowView
        let row: NSTableRowView
        let layers: [CALayer]
        let temporaryBacking: [NSView]
        let start: CGRect
        let end: CGRect
        let duration: TimeInterval
        let startedAt = CACurrentMediaTime()
        let sourceStyle: NSTableView.SelectionHighlightStyle
        let clipped: Bool
        let masked: Bool
        let zPosition: CGFloat

        init(source: NSTableRowView, row: NSTableRowView, layers: [CALayer], temporaryBacking: [NSView],
             start: CGRect, end: CGRect, duration: TimeInterval) {
            self.source = source
            self.row = row
            self.layers = layers
            self.temporaryBacking = temporaryBacking
            self.start = start
            self.end = end
            self.duration = duration
            sourceStyle = source.selectionHighlightStyle
            clipped = row.clipsToBounds
            masked = layers[0].masksToBounds
            zPosition = layers[0].zPosition
        }

        func visibleScreenRect() -> CGRect? {
            let layer = layers[0]
            guard let reference = layer.superlayer, let window = row.window else { return nil }
            let rect: CGRect
            if let visible = layer.presentation(), visible.frame != end {
                rect = visible.frame
            } else {
                rect = SettingsPageMotion.selectionFrame(from: start, to: end, at: (CACurrentMediaTime() - startedAt) / duration)
            }
            let local = row.convertFromLayer(layer.convert(rect, from: reference))
            return window.convertToScreen(row.convert(local, to: nil))
        }
    }
}
#endif
