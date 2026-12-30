import XCTest
@testable import IceCore
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class InteractionTests: XCTestCase {
    func testSpaceTapKeepsPreviewAndSecondPressClosesIt() {
        var gesture = PreviewGesture()
        XCTAssertTrue(gesture.press(at: 1))
        gesture.release(at: 1.1)
        XCTAssertTrue(gesture.isPresented)
        XCTAssertFalse(gesture.press(at: 2))
        gesture.release(at: 2.1)
        XCTAssertFalse(gesture.isPresented)
    }

    func testSpaceHoldClosesEvenWhenPresentationHasNotRunYet() {
        var gesture = PreviewGesture()
        XCTAssertTrue(gesture.press(at: 1))
        gesture.release(at: 1.5)
        XCTAssertFalse(gesture.isPresented)
        XCTAssertTrue(gesture.press(at: 2))
        gesture.close()
        gesture.release(at: 2.6)
        XCTAssertFalse(gesture.isPresented)
    }

    func testPreviewOpenedByButtonIgnoresUnrelatedKeyRelease() {
        var gesture = PreviewGesture()
        gesture.present()
        gesture.release(at: 10)
        XCTAssertTrue(gesture.isPresented)
        XCTAssertFalse(gesture.press(at: 11))
    }

    func testPointerJitterStillCountsAsClick() {
        var gesture = PanelClickGesture()
        gesture.begin(at: CGPoint(x: 50, y: 50))
        XCTAssertFalse(gesture.move(to: CGPoint(x: 51, y: 52)))
        XCTAssertTrue(gesture.end(at: CGPoint(x: 51, y: 51)))
        XCTAssertFalse(gesture.end(at: CGPoint(x: 51, y: 51)))
    }

    func testDragReturningToOriginDoesNotBecomeClick() {
        var gesture = PanelClickGesture()
        gesture.begin(at: CGPoint(x: 50, y: 50))
        XCTAssertTrue(gesture.move(to: CGPoint(x: 60, y: 50)))
        XCTAssertFalse(gesture.end(at: CGPoint(x: 50, y: 50)))
        gesture.begin(at: .zero)
        gesture.cancel()
        XCTAssertFalse(gesture.end(at: .zero))
    }

    func testSingleClickPreferencePreservesExplicitOptOut() throws {
        XCTAssertTrue(Preferences().clickToFocus)
        let disabled = try JSONDecoder().decode(Preferences.self, from: Data(#"{"clickToFocus":false}"#.utf8))
        XCTAssertFalse(disabled.clickToFocus)
    }

    func testCommandShiftShortcutAndRegionRemainDistinct() throws {
        let key = Shortcut(keyCode: 34, command: true, function: false, shift: true, label: "I")
        XCTAssertEqual(key.display, "⇧⌘I")
        XCTAssertTrue(key.matches(keyCode: 34, command: true, option: false, control: false, function: false, shift: true))
        XCTAssertFalse(key.matches(keyCode: 34, command: true, option: false, control: false, function: false, shift: false))
        let region = try XCTUnwrap(key.regionVariant)
        XCTAssertEqual(region.display, "⌥⇧⌘I")
        XCTAssertFalse(region.matches(keyCode: 34, command: true, option: false, control: false, function: false, shift: true))
        XCTAssertTrue(region.matches(keyCode: 34, command: true, option: true, control: false, function: false, shift: true))
        XCTAssertEqual(try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(key)), key)
    }

    func testDefaultShortcutsAndLegacySettingsDecode() throws {
        XCTAssertEqual(Preferences().shortcut.display, "fn P")
        XCTAssertEqual(Preferences().effectiveRegionShortcut?.display, "⇧fn P")
        let data = Data(#"{"shortcut":{"keyCode":49,"command":false,"option":true,"control":true,"function":false,"label":"Space"},"defaultFPS":30,"multiWindow":true,"autoHide":true}"#.utf8)
        let settings = try JSONDecoder().decode(Preferences.self, from: data)
        XCTAssertFalse(settings.shortcut.shift)
        XCTAssertEqual(settings.shortcut.display, "⌃⌥Space")
        XCTAssertEqual(settings.defaultFPS, 30)
        XCTAssertTrue(settings.multiWindow)
        XCTAssertTrue(settings.autoHide)
        XCTAssertTrue(settings.showHoverHints)
        XCTAssertNil(settings.regionShortcut)
    }

    func testCustomRegionShortcutOverridesAutomaticVariant() {
        var settings = Preferences()
        settings.regionShortcut = Shortcut(keyCode: 15, command: true, function: false, label: "R")
        XCTAssertEqual(settings.effectiveRegionShortcut?.display, "⌘R")
        settings.shortcut.shift = true
        XCTAssertEqual(settings.effectiveRegionShortcut?.display, "⌘R")
    }

    func testShortcutConflictsUsePhysicalKeysAndCheckDerivedRegion() {
        var settings = Preferences()
        var candidate = settings.shortcut
        candidate.label = "Different keyboard layout"
        XCTAssertNotNil(settings.shortcutConflict(candidate, for: .region))
        XCTAssertNotNil(settings.shortcutConflict(settings.effectiveRegionShortcut!, for: .closeAll))
        settings.closeAllShortcut = Shortcut(keyCode: 34, command: true, function: false, shift: true, label: "I")
        XCTAssertNotNil(settings.shortcutConflict(Shortcut(keyCode: 34, command: true, function: false, label: "I"), for: .capture))
        XCTAssertNil(settings.shortcutConflict(Shortcut(keyCode: 15, command: true, function: false, label: "R"), for: .capture))
    }

    func testTriggerModifierAndPreviewPersistWithLegacyDefaults() throws {
        var settings = Preferences()
        settings.triggerModifier = .option
        settings.quickLook = false
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.triggerModifier, .option)
        XCTAssertFalse(decoded.quickLook)
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.triggerModifier, .function)
        XCTAssertTrue(legacy.quickLook)
    }

    func testFunctionKeyUsedInShortcutDoesNotHidePanel() {
        var gesture = FunctionKeyGesture()
        XCTAssertFalse(gesture.flagsChanged(function: true, otherModifiers: false, at: 0))
        gesture.consume()
        XCTAssertFalse(gesture.flagsChanged(function: false, otherModifiers: false, at: 0.1))
        XCTAssertFalse(gesture.flagsChanged(function: true, otherModifiers: false, at: 1))
        XCTAssertTrue(gesture.flagsChanged(function: false, otherModifiers: false, at: 1.1))
    }

    func testOtherModifiersAndLongHoldDoNotCountAsTap() {
        var gesture = FunctionKeyGesture()
        XCTAssertFalse(gesture.flagsChanged(function: true, otherModifiers: false, at: 0))
        XCTAssertFalse(gesture.flagsChanged(function: true, otherModifiers: true, at: 0.1))
        XCTAssertFalse(gesture.flagsChanged(function: false, otherModifiers: false, at: 0.2))
        XCTAssertFalse(gesture.flagsChanged(function: true, otherModifiers: false, at: 1))
        XCTAssertFalse(gesture.flagsChanged(function: false, otherModifiers: false, at: 2))
    }

    func testOnlyTwoTapsWithinIntervalTriggerAnAction() {
        var taps = ModifierTapSequence(interval: 0.3)
        XCTAssertFalse(taps.tap(at: 1))
        XCTAssertFalse(taps.tap(at: 3))
        XCTAssertFalse(taps.tap(at: 3.31))
        XCTAssertTrue(taps.tap(at: 3.5))
        XCTAssertFalse(taps.tap(at: 3.6))
    }

    func testCancellingTapWhenStartingShortcut() {
        var taps = ModifierTapSequence()
        XCTAssertFalse(taps.tap(at: 0))
        taps.reset()
        XCTAssertFalse(taps.tap(at: 0.1))
    }

    func testDisablingAutoHideWhilePointerStillInsideRestoresCapture() {
        var state = PanelVisibility()
        state.updatePointer(inside: true, autoHide: true)
        XCTAssertTrue(state.automaticallyHidden)
        XCTAssertFalse(state.shouldCapture)
        state.updatePointer(inside: true, autoHide: false)
        XCTAssertFalse(state.automaticallyHidden)
        XCTAssertTrue(state.shouldCapture)
    }

    func testLeavingTransparentAutoHideRestoresCapture() {
        var state = PanelVisibility()
        state.updatePointer(inside: true, autoHide: true)
        XCTAssertFalse(state.shouldCapture)
        state.updatePointer(inside: false, autoHide: true)
        XCTAssertFalse(state.automaticallyHidden)
        XCTAssertTrue(state.shouldCapture)
    }

    func testVisibleAutoHideKeepsCaptureAndHonorsPauseAndSleep() {
        var state = PanelVisibility()
        state.autoHideOpacity = 0.28
        state.updatePointer(inside: true, autoHide: true)
        XCTAssertTrue(state.automaticallyHidden)
        XCTAssertTrue(state.shouldCapture)
        state.autoHideOpacity = 0
        XCTAssertFalse(state.shouldCapture)
        state.autoHideOpacity = 1
        XCTAssertTrue(state.shouldCapture)
        state.paused = true
        XCTAssertFalse(state.shouldCapture)
        state.paused = false
        state.systemSleeping = true
        XCTAssertFalse(state.shouldCapture)
        state.systemSleeping = false
        state.displaySleeping = true
        XCTAssertFalse(state.shouldCapture)
        state.displaySleeping = false
        XCTAssertTrue(state.shouldCapture)
    }

    func testLeavingDoesNotResumeExplicitlyPausedCapture() {
        var state = PanelVisibility()
        state.paused = true
        state.updatePointer(inside: true, autoHide: true)
        state.updatePointer(inside: false, autoHide: true)
        XCTAssertFalse(state.shouldCapture)
        state.paused = false
        XCTAssertTrue(state.shouldCapture)
    }

    func testScreenWakeDoesNotOverrideSystemSleep() {
        var state = PanelVisibility()
        state.systemSleeping = true
        state.displaySleeping = true
        state.displaySleeping = false
        XCTAssertFalse(state.shouldCapture)
        state.systemSleeping = false
        XCTAssertTrue(state.shouldCapture)
    }

    func testDraggingAndMenusSuppressAutomaticHiding() {
        var state = PanelVisibility()
        state.interacting = true
        state.updatePointer(inside: true, autoHide: true)
        XCTAssertTrue(state.shouldCapture)
        state.interacting = false
        state.updatePointer(inside: true, autoHide: true)
        XCTAssertFalse(state.shouldCapture)
    }

    func testHoldingToggleKeysDoesNotCycleStateRepeatedly() {
        XCTAssertEqual(HoverAction.resolve(keyCode: 3, repeated: false), .frameRate)
        XCTAssertNil(HoverAction.resolve(keyCode: 3, repeated: true))
        XCTAssertNil(HoverAction.resolve(keyCode: 2, repeated: true))
        XCTAssertNil(HoverAction.resolve(keyCode: 51, repeated: true))
        XCTAssertEqual(HoverAction.resolve(keyCode: 24, repeated: true), .zoomIn)
        XCTAssertEqual(HoverAction.resolve(keyCode: 29, repeated: false), .resetZoom)
        XCTAssertEqual(HoverAction.resolve(keyCode: 82, repeated: false), .resetZoom)
        XCTAssertNil(HoverAction.resolve(keyCode: 29, repeated: true))
        XCTAssertEqual(HoverAction.resolve(keyCode: 123, repeated: true), .seekBackward)
        XCTAssertEqual(HoverAction.resolve(keyCode: 124, repeated: true), .seekForward)
    }

    func testTallRegionStaysOnDisplayWithoutToolbarOffset() {
        let visible = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let frame = PanelGeometry.fittedFrame(CGRect(x: -200, y: 800, width: 400, height: 200), aspectRatio: 0.1, visibleFrame: visible)
        XCTAssertTrue(visible.contains(frame))
        XCTAssertEqual(frame.width / frame.height, 0.1, accuracy: 0.000001)
        XCTAssertLessThanOrEqual(frame.height, 1080)
    }

    func testAllPanelAnchorsCascadeWithinTheSelectedDisplay() {
        for screen in [CGRect(x: -1600, y: 480, width: 1440, height: 900),
                       CGRect(x: 100, y: -800, width: 640, height: 400)] {
            for anchor in ZoomAnchor.allCases {
                for ratio in [0.25, 1, 16.0 / 9, 4] {
                    for index in 0..<10 {
                        let frame = PanelGeometry.initialFrame(preferredWidth: 360, aspectRatio: ratio,
                                                               visibleFrame: screen, anchor: anchor, offset: index)
                        XCTAssertTrue(screen.contains(frame), "Offscreen panel at \(anchor) offset \(index)")
                        XCTAssertEqual(frame.width / frame.height, ratio, accuracy: 0.0001)
                    }
                }
            }
        }
    }

    func testRegionZoomDoesNotChangeAspectRatioAtEitherLimit() {
        let original = Viewport(rect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.1))
        for factor in [0.0001, 0.5, 1.2, 10, 1000] {
            let zoomed = original.zoomed(by: factor)
            XCTAssertEqual(zoomed.rect.width / zoomed.rect.height, 6, accuracy: 0.000001)
            XCTAssertGreaterThanOrEqual(min(zoomed.rect.width, zoomed.rect.height), 1.0 / 32)
            XCTAssertLessThanOrEqual(max(zoomed.rect.width, zoomed.rect.height), 1)
        }
    }
}
