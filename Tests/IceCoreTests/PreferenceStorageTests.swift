import XCTest
@testable import IceCore

final class PreferenceStorageTests: XCTestCase {
    private let suite = "org.icescreen.tests.preferences.\(UUID().uuidString)"
    private let key = "IceScreen.preferences.v1"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testInvalidFieldsDoNotEraseUserValues() throws {
        let raw = Data(#"""
        {"language":"en", "triggerModifier":"shift", "quickCaptureModifiers":1234,
         "sourceFocusBehavior":"future", "panelOpacity":"opaque", "cornerRadius":200,
         "shortcut":{"keyCode":999999}, "closeAllShortcut":false, "autoHide":true,
         "detectionCommand":"echo 中文", "appFrameRates":{"valid":24,"wrongType":"1","wrongValue":8}}
        """#.utf8)
        defaults.set(raw, forKey: key)
        let value = try PreferenceStorage(defaults: defaults).load()
        XCTAssertEqual(value.language, .english)
        XCTAssertEqual(value.quickCaptureModifiers, .shift)
        XCTAssertEqual(value.sourceFocusBehavior, .keep)
        XCTAssertEqual(value.panelOpacity, 1)
        XCTAssertEqual(value.cornerRadius, 30)
        XCTAssertEqual(value.shortcut, Shortcut())
        XCTAssertNil(value.closeAllShortcut)
        XCTAssertTrue(value.autoHide)
        XCTAssertEqual(value.detectionCommand, "echo 中文")
        XCTAssertEqual(value.appFrameRates, ["valid": 24])
        XCTAssertEqual(defaults.data(forKey: key), raw)
    }

    func testTruncatedDataAndEncodingFailurePreserveLastSavedBytes() throws {
        let raw = Data("{".utf8)
        defaults.set(raw, forKey: key)
        let storage = PreferenceStorage(defaults: defaults)
        XCTAssertThrowsError(try storage.load())
        XCTAssertEqual(defaults.data(forKey: key), raw)
        try storage.save(Preferences())
        var invalid = Preferences()
        invalid.preferredWidth = .infinity
        XCTAssertThrowsError(try storage.save(invalid))
        XCTAssertEqual(try storage.load(), Preferences())
    }

    func testShortcutMigrationRunsOnceAndPreservesLaterExplicitChoice() throws {
        var legacy = Preferences()
        legacy.shortcut = Shortcut(keyCode: 49, option: true, control: true, function: false, label: "Space")
        defaults.set(try JSONEncoder().encode(legacy), forKey: key)
        let storage = PreferenceStorage(defaults: defaults)
        XCTAssertEqual(try storage.load().shortcut, Shortcut())
        try storage.save(legacy)
        XCTAssertEqual(try storage.load(), legacy)
    }

    private func loadDamaged(_ preferences: Preferences, field: String) throws -> Preferences {
        XCTAssertNil(preferences.shortcutConflict(preferences.shortcut, for: .capture))
        let data = try JSONEncoder().encode(preferences)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object[field] = false
        let damaged = try JSONSerialization.data(withJSONObject: object)
        defaults.set(damaged, forKey: key)
        let result = try PreferenceStorage(defaults: defaults).load()
        XCTAssertEqual(defaults.data(forKey: key), damaged)
        XCTAssertNil(result.shortcutConflict(result.shortcut, for: .capture))
        return result
    }

    func testDamagedCaptureKeyCannotTurnCaptureIntoCloseAll() throws {
        var saved = Preferences()
        saved.shortcut = Shortcut(keyCode: 40, label: "K")
        saved.closeAllShortcut = Shortcut()
        saved.regionShortcut = Shortcut(keyCode: 15, label: "R")
        let restored = try loadDamaged(saved, field: "shortcut")
        XCTAssertEqual(restored.shortcut, Shortcut())
        XCTAssertEqual(restored.regionShortcut, saved.regionShortcut)
        XCTAssertNil(restored.closeAllShortcut)
    }

    func testDamagedRegionKeyCannotTurnAutomaticRegionCaptureIntoCloseAll() throws {
        var saved = Preferences()
        saved.regionShortcut = Shortcut(keyCode: 15, label: "R")
        saved.closeAllShortcut = saved.shortcut.regionVariant
        let restored = try loadDamaged(saved, field: "regionShortcut")
        XCTAssertEqual(restored.effectiveRegionShortcut, saved.shortcut.regionVariant)
        XCTAssertNil(restored.closeAllShortcut)
    }

    func testMigrationRepairsChainedConflictsBeforeSaving() throws {
        var saved = Preferences()
        saved.shortcut = Shortcut(keyCode: 49, option: true, control: true, function: false, label: "Space")
        saved.regionShortcut = Shortcut(label: "Different label")
        saved.closeAllShortcut = Shortcut().regionVariant
        defaults.set(try JSONEncoder().encode(saved), forKey: key)
        let restored = try PreferenceStorage(defaults: defaults).load()
        XCTAssertEqual(restored.shortcut, Shortcut())
        XCTAssertNil(restored.regionShortcut)
        XCTAssertEqual(restored.effectiveRegionShortcut, Shortcut().regionVariant)
        XCTAssertNil(restored.closeAllShortcut)
        let persisted = try JSONDecoder().decode(Preferences.self, from: XCTUnwrap(defaults.data(forKey: key)))
        XCTAssertEqual(persisted, restored)
    }

    func testEditingCommandAndShortcutsDoesNotInvalidatePanelAppearance() {
        let old = Preferences()
        var edited = old
        edited.detectionCommand = "echo test"
        edited.preferredWidth = 450
        edited.shortcut.keyCode = 36
        edited.showMenuBarIcon = false
        edited.appFrameRates["test"] = 60
        XCTAssertFalse(edited.needsPanelUpdate(from: old))
        edited.language = .english
        XCTAssertTrue(edited.needsPanelUpdate(from: old))
        edited.language = old.language
        edited.hoverBlur = 0.3
        XCTAssertTrue(edited.needsPanelUpdate(from: old))
    }
}
