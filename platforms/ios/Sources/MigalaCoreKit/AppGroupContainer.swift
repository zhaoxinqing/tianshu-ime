import CoreFoundation
import Foundation

/// Lightweight cross-process Darwin notification helper (`CFNotificationCenterGetDarwinNotifyCenter`).
/// Delivers zero-payload kernel mach notifications in `< 2 ms` between `HostApp`, `KeyboardExtension`,
/// and `LiveActivity` without touching any network API.
public final class DarwinNotifier {
    public static let shared = DarwinNotifier()

    public static let prefsChanged = "org.zacard.migalaime.prefs.changed"
    public static let schemeChanged = "org.zacard.migalaime.scheme.changed"
    public static let userDictChanged = "org.zacard.migalaime.userdict.changed"
    public static let rerankerChanged = "org.zacard.migalaime.reranker.changed"
    public static let voiceModelChanged = "org.zacard.migalaime.voicemodel.changed"
    public static let voiceCommand = "org.zacard.migalaime.voice.cmd"
    public static let voiceStateChanged = "org.zacard.migalaime.voice.state"
    public static let voiceSegmentReady = "org.zacard.migalaime.voice.segment"

    private let lock = NSLock()
    private var handlers: [String: [UUID: @Sendable () -> Void]] = [:]
    private var registeredNames = Set<String>()

    private init() {}

    public func post(_ name: String) {
        // Dispatch local in-process observers immediately (critical for unit tests & single-process simulation)
        let localCallbacks: [@Sendable () -> Void] = lock.withLock {
            Array((handlers[name] ?? [:]).values)
        }
        for cb in localCallbacks {
            cb()
        }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    public func observe(_ name: String, callback: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        let shouldRegisterDarwin: Bool = lock.withLock {
            var bucket = handlers[name] ?? [:]
            bucket[token] = callback
            handlers[name] = bucket
            if registeredNames.contains(name) {
                return false
            }
            registeredNames.insert(name)
            return true
        }
        if shouldRegisterDarwin {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observer = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
            CFNotificationCenterAddObserver(
                center,
                observer,
                { _, observerPtr, cfName, _, _ in
                    guard let observerPtr, let cfName else { return }
                    let instance = Unmanaged<DarwinNotifier>.fromOpaque(observerPtr).takeUnretainedValue()
                    let channel = cfName.rawValue as String
                    instance.deliverExternal(channel)
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
        return token
    }

    public func removeObserver(name: String, token: UUID) {
        _ = lock.withLock {
            handlers[name]?.removeValue(forKey: token)
        }
    }

    private func deliverExternal(_ name: String) {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            Array((handlers[name] ?? [:]).values)
        }
        for cb in callbacks {
            cb()
        }
    }
}

/// Manages local-only storage inside the shared App Group container.
/// Adapts to team-prefixed and team-suffixed App Group identifiers after re-signing.
/// (e.g. `group.org.zacard.migalaime.<TEAM_HASH>`).
public final class AppGroupContainer: @unchecked Sendable {
    public static var appGroupId: String {
        resolveActiveGroup().id
    }

    public let rootURL: URL
    public let isSharedContainer: Bool

    public init(customRootURL: URL? = nil) {
        if let customRootURL {
            self.rootURL = customRootURL
            self.isSharedContainer = true
        } else if let groupURL = Self.resolveActiveGroup().url {
            self.rootURL = groupURL
            self.isSharedContainer = true
        } else {
            // Fallback when running without Full Access or unsigned Simulator test harness
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = appSupport.appendingPathComponent("MigalaLocalContainer", isDirectory: true)
            self.isSharedContainer = false
        }
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        excludeFromBackup(rootURL)
    }

    private static func candidateAppGroupIds() -> [String] {
        var list: [String] = []
        func add(_ raw: String?) {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !list.contains(s) else { return }
            list.append(s)
        }
        // 1. Exact App Group identifiers from the embedded provisioning profile.
        let provisioned = extractProvisionedGroupInfo()
        for gid in provisioned.groups {
            add(gid)
        }
        // 2. Synthesize team-prefixed and team-suffixed variants after the identifier is rewritten.
        if let team = provisioned.teamId, !team.isEmpty {
            add("group.\(team).org.zacard.migalaime")
            add("group.org.zacard.migalaime.\(team)")
        }
        // 3. Bundle ID derived candidates (e.g. `org.zacard.migalaime.<TEAM_HASH>`)
        if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            var hostBid = bid
            for extSuffix in [".keyboard", ".voicewidget"] {
                if hostBid.hasSuffix(extSuffix) {
                    hostBid = String(hostBid.dropLast(extSuffix.count))
                } else if hostBid.contains("\(extSuffix).") {
                    hostBid = hostBid.replacingOccurrences(of: "\(extSuffix).", with: ".")
                }
            }
            add("group.\(hostBid)")
            if let team = provisioned.teamId, !team.isEmpty {
                add("group.\(team).\(hostBid)")
            }
        }
        add(Bundle.main.object(forInfoDictionaryKey: "MigalaAppGroupIdentifier") as? String)
        add("group.org.zacard.migalaime")
        return list
    }

    private static func extractProvisionedGroupInfo() -> (groups: [String], teamId: String?) {
        let bundleURL = Bundle.main.bundleURL
        // Check both current bundle (`HostApp.app` or `.appex`) and parent `.app` when running inside `PlugIns/*.appex`
        let parentAppURL = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let provisionURLs = [
            bundleURL.appendingPathComponent("embedded.mobileprovision"),
            parentAppURL.appendingPathComponent("embedded.mobileprovision"),
        ]
        var foundGroups: [String] = []
        var foundTeam: String?
        let plistStartMarker = Data("<plist".utf8)
        let plistEndMarker = Data("</plist>".utf8)

        for url in provisionURLs {
            guard let raw = try? Data(contentsOf: url),
                  let startRange = raw.range(of: plistStartMarker),
                  let endRange = raw.range(of: plistEndMarker, in: startRange.lowerBound..<raw.endIndex) else {
                continue
            }
            let xmlSlice = raw.subdata(in: startRange.lowerBound..<endRange.upperBound)
            guard let plist = (try? PropertyListSerialization.propertyList(from: xmlSlice, options: [], format: nil)) as? [String: Any] else {
                continue
            }
            if let entitlements = plist["Entitlements"] as? [String: Any] {
                if let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                    for g in groups where !g.isEmpty && !foundGroups.contains(g) {
                        foundGroups.append(g)
                    }
                }
                if foundTeam == nil, let team = entitlements["com.apple.developer.team-identifier"] as? String, !team.isEmpty {
                    foundTeam = team
                }
            }
            if foundTeam == nil, let prefixes = plist["ApplicationIdentifierPrefix"] as? [String], let first = prefixes.first, !first.isEmpty {
                foundTeam = first
            }
        }
        return (foundGroups, foundTeam)
    }

    fileprivate static func resolveActiveGroup() -> (id: String, url: URL?) {
        let candidates = candidateAppGroupIds()
        #if os(iOS)
        for gid in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid) {
                return (gid, url)
            }
        }
        #endif
        let fallbackId = candidates.first ?? "group.org.zacard.migalaime"
        return (fallbackId, FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: fallbackId))
    }

    public var dictsDir: URL { subdir("dicts") }
    public var sysDictURL: URL { dictsDir.appendingPathComponent("sys_dict.bin") }
    public var userDictURL: URL { rootURL.appendingPathComponent("user_dict.sqlite3") }
    public var customSchemeURL: URL { rootURL.appendingPathComponent("custom-scheme.json") }
    public var bundledSchemeFallbackURL: URL { rootURL.appendingPathComponent("migala3.default.json") }
    public var voiceModelsRoot: URL { subdir("voice-models") }
    public var textRerankerModelsRoot: URL { subdir("text-reranker-models") }
    public var voiceIpcDir: URL { subdir("voice-ipc") }
    public var voiceBootstrapReadyURL: URL { voiceIpcDir.appendingPathComponent("bootstrap_ready.flag") }
    public var voicePermissionsReadyURL: URL { voiceIpcDir.appendingPathComponent("permissions_ready.flag") }

    public var isVoiceBootstrapReady: Bool {
        FileManager.default.fileExists(atPath: voiceBootstrapReadyURL.path)
    }

    public func markVoiceBootstrapReady() {
        try? atomicWrite(Data("1".utf8), to: voiceBootstrapReadyURL)
    }

    public var isVoicePermissionsAuthorized: Bool {
        FileManager.default.fileExists(atPath: voicePermissionsReadyURL.path)
    }

    public func markVoicePermissionsAuthorized() {
        try? atomicWrite(Data("1".utf8), to: voicePermissionsReadyURL)
    }

    /// Atomically installs `sys_dict.bin` from app/extension bundle if missing or size differs,
    /// preserving inode immutability for live `mmap` readers via atomic rename.
    @discardableResult
    public func ensureStaticAssetsInstalled(bundledDictURL: URL?, bundledSchemeURL: URL?) throws -> URL {
        let fm = FileManager.default
        if let bundledSchemeURL, fm.fileExists(atPath: bundledSchemeURL.path), !fm.fileExists(atPath: bundledSchemeFallbackURL.path) {
            try atomicCopy(from: bundledSchemeURL, to: bundledSchemeFallbackURL)
        }
        if let bundledDictURL, fm.fileExists(atPath: bundledDictURL.path) {
            let needInstall: Bool
            if !fm.fileExists(atPath: sysDictURL.path) {
                needInstall = true
            } else {
                let srcSize = (try? fm.attributesOfItem(atPath: bundledDictURL.path)[.size] as? UInt64) ?? 0
                let dstSize = (try? fm.attributesOfItem(atPath: sysDictURL.path)[.size] as? UInt64) ?? 0
                if srcSize > 0 && srcSize != dstSize {
                    needInstall = true
                } else {
                    needInstall = Self.readDictHeaderTag(bundledDictURL) != Self.readDictHeaderTag(sysDictURL)
                }
            }
            if needInstall {
                try atomicCopy(from: bundledDictURL, to: sysDictURL)
            }
        }
        return sysDictURL
    }

    private static func readDictHeaderTag(_ url: URL) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        return try? fh.read(upToCount: 64)
    }

    public func atomicWrite(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let staged = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: staged, options: .atomic)
        _ = try? FileManager.default.replaceItemAt(destination, withItemAt: staged)
        if FileManager.default.fileExists(atPath: staged.path) {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staged, to: destination)
        }
    }

    private func atomicCopy(from source: URL, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let staged = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try FileManager.default.copyItem(at: source, to: staged)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
    }

    private func subdir(_ name: String) -> URL {
        let url = rootURL.appendingPathComponent(name, isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            excludeFromBackup(url)
        }
        return url
    }

    private func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }
}

public final class ImePreferences: @unchecked Sendable {
    private let defaults: UserDefaults
    private let notifyDarwin: Bool

    public init(defaults: UserDefaults? = nil, notifyDarwin: Bool = true) {
        if let defaults {
            self.defaults = defaults
        } else {
            let group = AppGroupContainer.resolveActiveGroup()
            self.defaults = group.url == nil ? .standard : (UserDefaults(suiteName: group.id) ?? .standard)
        }
        self.notifyDarwin = notifyDarwin
    }

    public func settings() -> KeyboardSettings {
        let mode: MigalaInputMode
        if defaults.object(forKey: Keys.chineseMode) != nil {
            mode = MigalaInputMode.fromCode(defaults.integer(forKey: Keys.chineseMode))
        } else if defaults.bool(forKey: Keys.fullPinyin) {
            mode = .qwertyQuanpin
        } else {
            mode = .t9Shuangpin
        }
        let showHints = defaults.object(forKey: Keys.showKeyHints) as? Bool ?? true
        let haptics = defaults.object(forKey: Keys.haptics) as? Bool ?? true
        let strength = defaults.object(forKey: Keys.hapticStrength) as? Int ?? 2
        let height = defaults.object(forKey: Keys.heightPercent) as? Int ?? 100
        let rerank = defaults.object(forKey: Keys.neuralRerank) as? Bool ?? true
        let theme = ImeThemePreset.fromId(defaults.string(forKey: Keys.themePreset))
        let oneHanded = OneHandedMode.fromCode(defaults.integer(forKey: Keys.oneHanded))
        let fuzzy = UInt32(bitPattern: Int32(truncatingIfNeeded: defaults.integer(forKey: Keys.fuzzyFlags)))
        let phrases = parsePhrases(defaults.string(forKey: Keys.quickPhrases))
        let standby = VoiceStandbyPolicy(rawValue: defaults.string(forKey: Keys.voiceStandby) ?? "") ?? .onDemandOnly
        let voicePref = VoiceEnginePreference(rawValue: defaults.string(forKey: Keys.voiceEngine) ?? "") ?? .autoPreferSenseVoice

        return KeyboardSettings(
            showKeyHints: showHints,
            haptics: haptics,
            hapticStrength: strength,
            heightPercent: height,
            chineseMode: mode,
            neuralRerankEnabled: rerank,
            themePreset: theme,
            oneHanded: oneHanded,
            fuzzyFlags: fuzzy,
            quickPhrases: phrases,
            voiceStandbyPolicy: standby,
            voiceEnginePreference: voicePref,
            nextWordPredictionEnabled: defaults.object(forKey: Keys.nextWordPrediction) as? Bool ?? true,
            shuangpinHints: defaults.object(forKey: Keys.shuangpinHints) as? Bool ?? true,
            wholeFinals: defaults.object(forKey: Keys.wholeFinals) as? Bool ?? false,
            finalHighlight: (defaults.object(forKey: Keys.finalHighlight) as? String).flatMap(FinalHighlight.init(rawValue:)) ?? .theme
        )
    }

    public func update(_ mutate: (inout KeyboardSettings) -> Void) {
        var current = settings()
        mutate(&current)
        save(current)
    }

    public func save(_ s: KeyboardSettings) {
        defaults.set(Int(s.chineseMode.rawValue), forKey: Keys.chineseMode)
        if s.chineseMode.isLetterShuangpin {
            defaults.set(Int(s.chineseMode.baseProfile.rawValue), forKey: Keys.lastShuangpin)
        }
        defaults.set(s.wholeFinals, forKey: Keys.wholeFinals)
        defaults.set(s.finalHighlight.rawValue, forKey: Keys.finalHighlight)
        defaults.set(s.shuangpinHints, forKey: Keys.shuangpinHints)
        defaults.set(s.chineseMode == .qwertyQuanpin, forKey: Keys.fullPinyin)
        defaults.set(s.showKeyHints, forKey: Keys.showKeyHints)
        defaults.set(s.haptics, forKey: Keys.haptics)
        defaults.set(min(max(s.hapticStrength, 1), 3), forKey: Keys.hapticStrength)
        defaults.set(min(max(s.heightPercent, 75), 130), forKey: Keys.heightPercent)
        defaults.set(s.neuralRerankEnabled, forKey: Keys.neuralRerank)
        defaults.set(s.nextWordPredictionEnabled, forKey: Keys.nextWordPrediction)
        defaults.set(s.themePreset.rawValue, forKey: Keys.themePreset)
        defaults.set(s.oneHanded.rawValue, forKey: Keys.oneHanded)
        defaults.set(Int(Int32(bitPattern: s.fuzzyFlags)), forKey: Keys.fuzzyFlags)
        defaults.set(s.voiceStandbyPolicy.rawValue, forKey: Keys.voiceStandby)
        defaults.set(s.voiceEnginePreference.rawValue, forKey: Keys.voiceEngine)
        let cleaned = s.quickPhrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(30)
        if let data = try? JSONEncoder().encode(Array(cleaned)), let str = String(data: data, encoding: .utf8) {
            defaults.set(str, forKey: Keys.quickPhrases)
        }
        if notifyDarwin {
            DarwinNotifier.shared.post(DarwinNotifier.prefsChanged)
        }
    }

    public func setChineseMode(_ mode: MigalaInputMode) {
        update { $0.chineseMode = mode }
    }

    public var lastShuangpin: MigalaInputMode {
        let mode = MigalaInputMode.fromCode(defaults.integer(forKey: Keys.lastShuangpin))
        return mode.isShuangpin26 ? mode : .xiaohe
    }

    public func setOneHanded(_ mode: OneHandedMode) {
        update { $0.oneHanded = mode }
    }

    private func parsePhrases(_ raw: String?) -> [String] {
        guard let raw, let data = raw.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return DefaultQuickPhrases
        }
        let cleaned = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? DefaultQuickPhrases : cleaned
    }

    private enum Keys {
        static let chineseMode = "chineseMode"
        static let lastShuangpin = "lastShuangpin"
        static let wholeFinals = "wholeFinals"
        static let finalHighlight = "finalHighlight"
        static let shuangpinHints = "shuangpinHints"
        static let fullPinyin = "fullPinyin"
        static let neuralRerank = "neuralRerankEnabled"
        static let nextWordPrediction = "nextWordPredictionEnabled"
        static let themePreset = "themePreset"
        static let oneHanded = "oneHandedMode"
        static let fuzzyFlags = "fuzzyFlags"
        static let quickPhrases = "quickPhrasesJson"
        static let showKeyHints = "showKeyHints"
        static let haptics = "haptics"
        static let hapticStrength = "hapticStrength"
        static let heightPercent = "heightPercent"
        static let voiceStandby = "voiceStandbyPolicy"
        static let voiceEngine = "voiceEnginePreference"
    }
}
