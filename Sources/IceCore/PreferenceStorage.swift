import Foundation

public struct PreferenceStorage {
    private let defaults: UserDefaults
    private let key = "IceScreen.preferences.v1"
    private let migrated = "IceScreen.interactionDefaults.v2"

    public init(defaults: UserDefaults) { self.defaults = defaults }

    public func load() throws -> Preferences {
        var value = Preferences()
        if let data = defaults.data(forKey: key) {
            value = try JSONDecoder().decode(Preferences.self, from: data)
        }
        let needsMigration = !defaults.bool(forKey: migrated)
        let oldDefault = Shortcut(keyCode: 49, option: true, control: true, function: false, label: "Space")
        let replaceShortcut = needsMigration && value.shortcut == oldDefault
        if replaceShortcut { value.shortcut = Shortcut() }
        value.normalize()
        if replaceShortcut { try save(value) }
        else if needsMigration { defaults.set(true, forKey: migrated) }
        return value
    }

    public func save(_ value: Preferences) throws {
        let data = try JSONEncoder().encode(value)
        defaults.set(data, forKey: key)
        if !defaults.bool(forKey: migrated) { defaults.set(true, forKey: migrated) }
    }
}
