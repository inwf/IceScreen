#if os(macOS)
import Combine
import Foundation
import IceCore
import OSLog

@MainActor
final class SettingsStore: ObservableObject {
    private static let log = Logger(subsystem: "org.icescreen.app", category: "Settings")
    private let storage: PreferenceStorage

    @Published var value: Preferences {
        willSet { L10n.language = newValue.language }
        didSet {
            guard value != oldValue else { return }
            do { try storage.save(value) }
            catch { Self.log.error("Could not save settings. Keeping the last saved version.") }
        }
    }

    init(defaults: UserDefaults = .standard) {
        storage = PreferenceStorage(defaults: defaults)
        do { value = try storage.load() }
        catch {
            // Leave unreadable data untouched until the user changes a setting.
            Self.log.error("Could not read settings. Using defaults for this session.")
            value = Preferences()
        }
        L10n.language = value.language
    }
}
#endif
