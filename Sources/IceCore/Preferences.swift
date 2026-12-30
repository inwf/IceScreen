import Foundation

public struct Shortcut: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    public var command: Bool
    public var option: Bool
    public var control: Bool
    public var function: Bool
    public var shift: Bool
    public var label: String

    public init(keyCode: UInt16 = 35, command: Bool = false, option: Bool = false,
                control: Bool = false, function: Bool = true, shift: Bool = false, label: String = "P") {
        self.keyCode = keyCode; self.command = command; self.option = option
        self.control = control; self.function = function; self.label = label
        self.shift = shift
    }

    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + (function ? "fn " : "") + label
    }

    public var regionVariant: Shortcut? {
        var result = self
        if !shift { result.shift = true }
        else if !option { result.option = true }
        else if !control { result.control = true }
        else if !command { result.command = true }
        else if !function { result.function = true }
        else { return nil }
        return result
    }

    public func matches(keyCode: UInt16, command: Bool, option: Bool, control: Bool, function: Bool, shift: Bool) -> Bool {
        self.keyCode == keyCode && self.command == command && self.option == option && self.control == control
            && self.function == function && self.shift == shift
    }

    public func usesSameKeys(as other: Shortcut) -> Bool {
        matches(keyCode: other.keyCode, command: other.command, option: other.option,
                control: other.control, function: other.function, shift: other.shift)
    }

    private enum CodingKeys: String, CodingKey { case keyCode, command, option, control, function, shift, label }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try container.decode(UInt16.self, forKey: .keyCode)
        command = try container.decode(Bool.self, forKey: .command)
        option = try container.decode(Bool.self, forKey: .option)
        control = try container.decode(Bool.self, forKey: .control)
        function = try container.decode(Bool.self, forKey: .function)
        shift = try container.decodeIfPresent(Bool.self, forKey: .shift) ?? false
        label = try container.decode(String.self, forKey: .label)
    }
}

public enum SourceFocusBehavior: String, CaseIterable, Codable, Sendable {
    case keep, pause, close
}

public enum TriggerModifier: String, CaseIterable, Codable, Sendable {
    case function, shift, control, option, command
    public var display: String {
        switch self {
        case .function: return "fn"; case .shift: return "⇧"; case .control: return "⌃"
        case .option: return "⌥"; case .command: return "⌘"
        }
    }
}

public enum ShortcutAction: Sendable { case capture, region, closeAll }

public struct Preferences: Codable, Equatable, Sendable {
    public static let frameRates = [1, 5, 10, 15, 24, 30, 60]
    public var language: AppLanguage = .chinese
    public var multiWindow = false
    public var defaultFPS = 10
    public var appFrameRates: [String: Int] = [:]
    public var preferredWidth: Double = 360
    public var autoHide = false
    public var enhanceContrast = false
    public var contrastStrength: Double = 0.5
    public var sharpnessStrength: Double = 0.5
    public var idleDetection = false
    public var idleSeconds: Double = 20
    public var changeDetection = false
    public var changeSeconds: Double = 10
    public var sensitiveDetection = false
    public var detectionNotifications = true
    public var detectionCommand = ""
    public var detectionCommandTimeout: Double = 15
    public var shortcut = Shortcut()
    public var regionShortcut: Shortcut?
    public var closeAllShortcut: Shortcut?
    public var clickToFocus = true
    public var sourceFocusBehavior: SourceFocusBehavior = .keep
    public var showOnFullscreenSpaces = true
    public var quickRegionCapture = true
    public var smartRegionCapture = true
    public var cornerRadius: Double = 14
    public var showHoverHints = true
    public var panelPosition: ZoomAnchor = .bottomRight
    public var triggerModifier: TriggerModifier = .function
    public var quickCaptureModifiers: QuickCaptureModifiers = .function
    public var quickLook = true
    public var mediaControls = true
    public var mediaSeek = true
    public var mediaSpace = true
    public var dimOnHover = true
    public var hoverBlur: Double = 1
    public var panelOpacity: Double = 1
    public var autoHideOpacity: Double = 0
    public var showMenuBarIcon = true

    // Settings show transparency. Saved preferences and AppKit both use opacity (alpha).
    public var panelTransparency: Double {
        get { 1 - panelOpacity }
        set { panelOpacity = Self.clampedOpacity(1 - newValue, fallback: 1) }
    }

    public var autoHideTransparency: Double {
        get { 1 - autoHideOpacity }
        set { autoHideOpacity = Self.clampedOpacity(1 - newValue, fallback: 0) }
    }

    private static func clampedOpacity(_ opacity: Double, fallback: Double) -> Double {
        opacity.isFinite ? min(1, max(0, opacity)) : fallback
    }

    public var effectiveRegionShortcut: Shortcut? { regionShortcut ?? shortcut.regionVariant }

    public init() {}

    private var regionConflictsWithCapture: Bool {
        effectiveRegionShortcut?.usesSameKeys(as: shortcut) == true
    }

    private var closeAllConflictsWithCapture: Bool {
        guard let closeAllShortcut else { return false }
        return shortcut.usesSameKeys(as: closeAllShortcut)
            || effectiveRegionShortcut?.usesSameKeys(as: closeAllShortcut) == true
    }

    public func shortcutConflict(_ candidate: Shortcut, for action: ShortcutAction) -> String? {
        var proposed = self
        switch action {
        case .capture: proposed.shortcut = candidate
        case .region: proposed.regionShortcut = candidate
        case .closeAll: proposed.closeAllShortcut = candidate
        }
        if proposed.regionConflictsWithCapture {
            return L10n.text("窗口捕获与区域捕获需要使用不同的快捷键。", "Window and region capture must use different shortcuts.")
        }
        if proposed.closeAllConflictsWithCapture {
            return L10n.text("关闭全部浮窗的快捷键与捕获快捷键冲突。", "The close-all shortcut conflicts with a capture shortcut.")
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case language
        case multiWindow, defaultFPS, appFrameRates, preferredWidth, autoHide, enhanceContrast, idleDetection, idleSeconds, shortcut
        case regionShortcut, closeAllShortcut, clickToFocus, sourceFocusBehavior, showOnFullscreenSpaces
        case quickRegionCapture, cornerRadius, showHoverHints, panelPosition, triggerModifier, quickCaptureModifiers, quickLook
        case changeDetection, changeSeconds, sensitiveDetection, detectionNotifications, detectionCommand, detectionCommandTimeout
        case dimOnHover, hoverBlur, panelOpacity, autoHideOpacity, showMenuBarIcon
        case contrastStrength, sharpnessStrength
        case smartRegionCapture
        case mediaControls, mediaSeek, mediaSpace
    }

    private struct SavedRate: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            value = try? decoder.singleValueContainer().decode(Int.self)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Old or malformed fields must not discard unrelated user settings.
        func read<T: Decodable>(_ key: CodingKeys, default fallback: T) -> T {
            (try? c.decode(T.self, forKey: key)) ?? fallback
        }
        language = read(.language, default: language)
        multiWindow = read(.multiWindow, default: multiWindow)
        defaultFPS = read(.defaultFPS, default: defaultFPS)
        if let rates = try? c.decode([String: SavedRate].self, forKey: .appFrameRates) {
            appFrameRates = rates.compactMapValues(\.value)
        }
        preferredWidth = read(.preferredWidth, default: preferredWidth)
        autoHide = read(.autoHide, default: autoHide)
        enhanceContrast = read(.enhanceContrast, default: enhanceContrast)
        contrastStrength = read(.contrastStrength, default: contrastStrength)
        sharpnessStrength = read(.sharpnessStrength, default: sharpnessStrength)
        idleDetection = read(.idleDetection, default: idleDetection)
        idleSeconds = read(.idleSeconds, default: idleSeconds)
        changeDetection = read(.changeDetection, default: changeDetection)
        changeSeconds = read(.changeSeconds, default: changeSeconds)
        sensitiveDetection = read(.sensitiveDetection, default: sensitiveDetection)
        detectionNotifications = read(.detectionNotifications, default: detectionNotifications)
        detectionCommand = read(.detectionCommand, default: detectionCommand)
        detectionCommandTimeout = read(.detectionCommandTimeout, default: detectionCommandTimeout)
        shortcut = read(.shortcut, default: shortcut)
        regionShortcut = try? c.decode(Shortcut.self, forKey: .regionShortcut)
        closeAllShortcut = try? c.decode(Shortcut.self, forKey: .closeAllShortcut)
        clickToFocus = read(.clickToFocus, default: clickToFocus)
        sourceFocusBehavior = read(.sourceFocusBehavior, default: sourceFocusBehavior)
        showOnFullscreenSpaces = read(.showOnFullscreenSpaces, default: showOnFullscreenSpaces)
        quickRegionCapture = read(.quickRegionCapture, default: quickRegionCapture)
        smartRegionCapture = read(.smartRegionCapture, default: smartRegionCapture)
        cornerRadius = read(.cornerRadius, default: cornerRadius)
        showHoverHints = read(.showHoverHints, default: showHoverHints)
        panelPosition = read(.panelPosition, default: panelPosition)
        triggerModifier = read(.triggerModifier, default: triggerModifier)
        quickCaptureModifiers = read(.quickCaptureModifiers, default: QuickCaptureModifiers(trigger: triggerModifier))
        quickLook = read(.quickLook, default: quickLook)
        mediaControls = read(.mediaControls, default: mediaControls)
        mediaSeek = read(.mediaSeek, default: mediaSeek)
        mediaSpace = read(.mediaSpace, default: mediaSpace)
        dimOnHover = read(.dimOnHover, default: dimOnHover)
        hoverBlur = read(.hoverBlur, default: hoverBlur)
        panelOpacity = read(.panelOpacity, default: panelOpacity)
        autoHideOpacity = read(.autoHideOpacity, default: autoHideOpacity)
        showMenuBarIcon = read(.showMenuBarIcon, default: showMenuBarIcon)
    }

    public func fps(for bundleID: String) -> Int {
        let value = appFrameRates[bundleID] ?? defaultFPS
        return Self.frameRates.contains(value) ? value : 10
    }

    public func needsPanelUpdate(from old: Self) -> Bool {
        language != old.language || clickToFocus != old.clickToFocus || quickLook != old.quickLook
            || mediaControls != old.mediaControls || mediaSeek != old.mediaSeek
            || showOnFullscreenSpaces != old.showOnFullscreenSpaces || triggerModifier != old.triggerModifier
            || cornerRadius != old.cornerRadius || showHoverHints != old.showHoverHints
            || dimOnHover != old.dimOnHover || hoverBlur != old.hoverBlur
            || panelOpacity != old.panelOpacity || autoHideOpacity != old.autoHideOpacity
            || contrastStrength != old.contrastStrength || sharpnessStrength != old.sharpnessStrength
            || idleSeconds != old.idleSeconds || changeSeconds != old.changeSeconds
    }

    public mutating func normalize() {
        // Restoring the automatic region shortcut can introduce a second conflict.
        if regionConflictsWithCapture { regionShortcut = nil }
        if closeAllConflictsWithCapture { closeAllShortcut = nil }
        if !quickCaptureModifiers.isValid { quickCaptureModifiers = QuickCaptureModifiers(trigger: triggerModifier) }
        if !Self.frameRates.contains(defaultFPS) { defaultFPS = 10 }
        appFrameRates = appFrameRates.filter { Self.frameRates.contains($0.value) }
        preferredWidth = preferredWidth.isFinite ? min(1600, max(160, preferredWidth)) : 360
        idleSeconds = idleSeconds.isFinite ? min(600, max(5, idleSeconds)) : 20
        changeSeconds = changeSeconds.isFinite ? min(600, max(1, changeSeconds)) : 10
        detectionCommandTimeout = detectionCommandTimeout.isFinite ? min(300, max(1, detectionCommandTimeout)) : 15
        hoverBlur = hoverBlur.isFinite ? min(1, max(0, hoverBlur)) : 1
        contrastStrength = contrastStrength.isFinite ? min(1, max(0, contrastStrength)) : 0.5
        sharpnessStrength = sharpnessStrength.isFinite ? min(1, max(0, sharpnessStrength)) : 0.5
        panelOpacity = Self.clampedOpacity(panelOpacity, fallback: 1)
        autoHideOpacity = Self.clampedOpacity(autoHideOpacity, fallback: 0)
        cornerRadius = cornerRadius.isFinite ? min(30, max(0, cornerRadius)) : 14
    }
}
