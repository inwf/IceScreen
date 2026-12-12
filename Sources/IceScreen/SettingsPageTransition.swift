#if os(macOS)
import AppKit
import IceCore
import QuartzCore
import SwiftUI

extension SettingsPageMotion {
    // Both pages use this animation from the moment the sidebar selection changes.
    var detailAnimation: Animation {
        .easeInOut(duration: reduceMotion ? 0.15 : (keyboard ? 0.09 : 0.12))
    }
}

struct SettingsNavigationMotion: TransactionKey {
    static let defaultValue: SettingsPageMotion? = nil
}

struct SettingsDetailTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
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
    private var arrows = SettingsArrowSequence()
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

    func navigationMotion(for event: NSEvent?, reduceMotion: Bool) -> SettingsPageMotion {
        let keyboard = event?.type == .keyDown || event?.type == .keyUp
        let arrow = event.flatMap { e in e.type == .keyDown && (e.keyCode == 125 || e.keyCode == 126) ? e : nil }
        let interval = arrows.interval(at: arrow?.timestamp, systemRepeat: arrow?.isARepeat == true ? NSEvent.keyRepeatInterval : nil)
        return SettingsPageMotion(keyboard: keyboard, reduceMotion: reduceMotion, arrowInterval: interval)
    }

    func stop(in window: NSWindow) {
        if anchors.values.contains(where: { $0.marker?.window === window }) { stop() }
    }

    func stop() {
        arrows = SettingsArrowSequence()
        stopFlight()
    }

    private func stopFlight() {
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
        // On repeat the previous highlight keeps moving while SwiftUI mounts
        // the page. Anchor its replacement to the sample time, so the next
        // commit doesn't replay an already displayed part of the movement.
        let sampleTime = motion.isRepeatingArrow ? CACurrentMediaTime() : nil
        let displayed = flight?.presentationSample()
        stopFlight()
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
        func layerRect(_ screen: CGRect) -> CGRect {
            let local = row.convertToLayer(row.convert(window.convertFromScreen(screen), from: nil))
            return layer.convert(local, to: reference)
        }
        let screenRect = displayed?.rect ?? window.convertToScreen(source.convert(source.bounds, to: nil))
        let start = layerRect(screenRect)
        let end = layer.convert(layer.bounds, to: reference)
        guard !start.isEmpty, !end.isEmpty, start != end else { return }
        let velocity = displayed?.velocity.map { layerRect(screenRect.offsetBy(dx: 0, dy: $0)).midY - start.midY }
        let frames = motion.frames(from: start, to: end, velocity: velocity)
        let flight = Flight(source: source, row: row, layers: layers, temporaryBacking: temporaryBacking,
                            frames: frames, duration: motion.sidebarDuration)
        self.flight = flight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak flight] in
            Task { @MainActor in
                if let flight, self?.flight === flight { self?.stopFlight() }
            }
        }
        source.selectionHighlightStyle = .none
        row.clipsToBounds = false
        layer.masksToBounds = false
        layer.zPosition = flight.zPosition - 1 // Let other rows' labels draw over the travelling highlight.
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
            animation.duration = flight.duration
            // A fresh click or single key still starts at transaction commit.
            if let sampleTime {
                animation.beginTime = moving.convertTime(sampleTime, from: nil)
            }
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
        let frames: [CGRect]
        let duration: TimeInterval
        let sourceStyle: NSTableView.SelectionHighlightStyle
        let clipped: Bool
        let masked: Bool
        let zPosition: CGFloat

        init(source: NSTableRowView, row: NSTableRowView, layers: [CALayer], temporaryBacking: [NSView],
             frames: [CGRect], duration: TimeInterval) {
            self.source = source
            self.row = row
            self.layers = layers
            self.temporaryBacking = temporaryBacking
            self.frames = frames
            self.duration = duration
            sourceStyle = source.selectionHighlightStyle
            clipped = row.clipsToBounds
            masked = layers[0].masksToBounds
            zPosition = layers[0].zPosition
        }

        func presentationSample() -> (rect: CGRect, velocity: CGFloat?)? {
            let layer = layers[0]
            guard let reference = layer.superlayer, let window = row.window else { return nil }
            func screenRect(_ rect: CGRect) -> CGRect {
                let local = row.convertFromLayer(layer.convert(rect, from: reference))
                return window.convertToScreen(row.convert(local, to: nil))
            }
            let start = frames[0], end = frames[frames.count - 1]
            guard let visible = layer.presentation(),
                  visible.frame != end || visible.animation(forKey: SettingsSidebarMotion.animationKey) != nil else {
                // A second selection can arrive before the first commit has presented a frame.
                return (screenRect(layer.animation(forKey: SettingsSidebarMotion.animationKey) == nil ? end : start), nil)
            }
            let rect = screenRect(visible.frame)
            let y = visible.frame.midY
            guard y != start.midY, y != end.midY, let next = frames.indices.dropFirst().first(where: {
                end.midY > start.midY ? frames[$0].midY >= y : frames[$0].midY <= y
            }) else { return (rect, nil) }
            // CA linearly interpolates adjacent samples in the row's coordinate space.
            let step = screenRect(frames[next]).midY - screenRect(frames[next - 1]).midY
            return (rect, step * CGFloat(frames.count - 1) / duration)
        }
    }
}
#endif
