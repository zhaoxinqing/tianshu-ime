import CoreGraphics
import Foundation

public enum MigalaPanels {
    public static let chinese = "t9_cn"
    public static let fullPinyin = "qwerty_cn"
    public static let english = "qwerty_en"
    public static let number = "num_pad"
    public static let symbols = "symbol_basic"
    public static let edit = "edit_pad"
    public static let phrases = "quick_phrases"

    public static func isChinese(_ panel: String) -> Bool {
        panel == chinese || panel == fullPinyin
    }
}

public enum MigalaInputMode: Int32, CaseIterable, Codable, Sendable {
    case t9Shuangpin = 0
    case t9Quanpin = 1
    case qwertyQuanpin = 2
    case xiaohe = 3
    case ziranma = 4
    case microsoft = 5
    case sogou = 6
    case smartABC = 7
    case jiajia = 8
    case fourteenQuanpin = 12
    case fourteenXiaohe = 13
    case fourteenZiranma = 14
    case fourteenMicrosoft = 15
    case fourteenSogou = 16
    case fourteenSmartABC = 17
    case fourteenJiajia = 18

    public var isShuangpin26: Bool { (3...8).contains(rawValue) }
    public var isFourteen: Bool { (12...18).contains(rawValue) }
    public var isShuangpin14: Bool { (13...18).contains(rawValue) }
    public var isLetterShuangpin: Bool { isShuangpin26 || isShuangpin14 }
    public var baseProfile: Self { isShuangpin14 ? Self(rawValue: rawValue - 10) ?? .xiaohe : self }
    public var groups: [String] {
        ["QW", "ER", "TY", "UI", "OP", "AS", "DF", "GH", "JK",
         self == .fourteenMicrosoft || self == .fourteenSogou ? "L;" : "L", "ZX", "CV", "BN", "M"]
    }

    public func preciseLetter(on label: String, dx: CGFloat, dy: CGFloat) -> Character? {
        guard isFourteen, label.count == 2, groups.contains(label), abs(dx) >= 18, abs(dx) > abs(dy) * 1.3 else { return nil }
        return dx < 0 ? label.lowercased().first : label.lowercased().last
    }

    public var displayName: String {
        switch self {
        case .t9Shuangpin: return "九宫格天枢双拼"
        case .t9Quanpin: return "九宫格全拼"
        case .qwertyQuanpin: return "26键全拼"
        case .xiaohe: return "全键双拼 · 小鹤双拼"
        case .ziranma: return "全键双拼 · 自然码"
        case .microsoft: return "全键双拼 · 微软双拼"
        case .sogou: return "全键双拼 · 搜狗双拼"
        case .smartABC: return "全键双拼 · 智能 ABC"
        case .jiajia: return "全键双拼 · 拼音加加"
        case .fourteenQuanpin: return "14键全拼"
        default: return baseProfile.displayName.replacingOccurrences(of: "全键", with: "14键")
        }
    }

    public var shortLabel: String {
        switch self {
        case .t9Shuangpin: return "天枢双拼"
        case .t9Quanpin: return "九宫全拼"
        case .qwertyQuanpin: return "26全拼"
        case .xiaohe: return "小鹤"
        case .ziranma: return "自然码"
        case .microsoft: return "微软"
        case .sogou: return "搜狗"
        case .smartABC: return "ABC"
        case .jiajia: return "加加"
        case .fourteenQuanpin: return "14全拼"
        default: return "14" + baseProfile.shortLabel
        }
    }

    public var panelId: String {
        self == .qwertyQuanpin || isShuangpin26 || isFourteen ? MigalaPanels.fullPinyin : MigalaPanels.chinese
    }

    public static func fromCode(_ code: Int) -> MigalaInputMode {
        Int32(exactly: code).flatMap(Self.init(rawValue:)) ?? .t9Shuangpin
    }
}

public enum ImeThemePreset: String, CaseIterable, Codable, Sendable {
    case iosMinimal = "ios_minimal"
    case weChatClean = "wechat_clean"
    case pureLight = "pure_light"
    case morandiViolet = "morandi_violet"

    public var displayName: String {
        switch self {
        case .iosMinimal: return "iOS 原生极简"
        case .weChatClean: return "清润浅灰"
        case .pureLight: return "极简纯白"
        case .morandiViolet: return "莫兰迪星语"
        }
    }

    public static func fromId(_ id: String?) -> ImeThemePreset {
        guard let id else { return .iosMinimal }
        return ImeThemePreset(rawValue: id) ?? .iosMinimal
    }
}

public struct ImeThemeTokens: Equatable, Codable, Sendable {
    public let background: String
    public let foreground: String
    public let accent: String
    public let keyCornerRadiusPt: CGFloat
    public let keyShadowAlpha: CGFloat
    public let fontScale: CGFloat
    public let keyShadowColor: String

    public init(
        background: String,
        foreground: String,
        accent: String,
        keyCornerRadiusPt: CGFloat = 5.5,
        keyShadowAlpha: CGFloat = 1.0,
        fontScale: CGFloat = 1.0,
        keyShadowColor: String = "#898A8D"
    ) {
        self.background = background
        self.foreground = foreground
        self.accent = accent
        self.keyCornerRadiusPt = keyCornerRadiusPt
        self.keyShadowAlpha = keyShadowAlpha
        self.fontScale = fontScale
        self.keyShadowColor = keyShadowColor
    }

    public static func resolve(preset: ImeThemePreset, darkMode: Bool) -> ImeThemeTokens {
        switch preset {
        case .iosMinimal:
            return darkMode
                ? ImeThemeTokens(background: "#1C1C1E", foreground: "#FFFFFF", accent: "#0A84FF", keyCornerRadiusPt: 5.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#000000")
                : ImeThemeTokens(background: "#D1D4DB", foreground: "#000000", accent: "#007AFF", keyCornerRadiusPt: 5.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#898A8D")
        case .weChatClean:
            return darkMode
                ? ImeThemeTokens(background: "#191B1E", foreground: "#F2F4F7", accent: "#07C160", keyCornerRadiusPt: 6.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#0B0C0E")
                : ImeThemeTokens(background: "#ECEFF3", foreground: "#181B20", accent: "#07C160", keyCornerRadiusPt: 6.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#CFD5DF")
        case .pureLight:
            return darkMode
                ? ImeThemeTokens(background: "#121316", foreground: "#F5F6F9", accent: "#3B82F6", keyCornerRadiusPt: 6.0, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#08090B")
                : ImeThemeTokens(background: "#F4F5F8", foreground: "#111827", accent: "#2563EB", keyCornerRadiusPt: 6.0, keyShadowAlpha: 0.8, fontScale: 1, keyShadowColor: "#DCE0E8")
        case .morandiViolet:
            return darkMode
                ? ImeThemeTokens(background: "#1C1926", foreground: "#F5F3FF", accent: "#A78BFA", keyCornerRadiusPt: 6.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#0D0B14")
                : ImeThemeTokens(background: "#EAE6F3", foreground: "#1E1B2E", accent: "#7C3AED", keyCornerRadiusPt: 6.5, keyShadowAlpha: 1, fontScale: 1, keyShadowColor: "#C6BEDA")
        }
    }
}

public enum OneHandedMode: Int, CaseIterable, Codable, Sendable {
    case off = 0
    case left = 1
    case right = 2

    public var displayName: String {
        switch self {
        case .off: return "标准全宽"
        case .left: return "左手单手"
        case .right: return "右手单手"
        }
    }

    public func next() -> OneHandedMode {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }

    public static func fromCode(_ code: Int) -> OneHandedMode {
        OneHandedMode(rawValue: code) ?? .off
    }
}

/// Controls how long `HostApp`'s background audio session stays warm after voice input ends
/// so subsequent short-tap and Spacebar Push-to-Talk triggers respond in `< 5 ms` with zero jump.
public enum VoiceStandbyPolicy: String, CaseIterable, Codable, Sendable {
    case smart3Min = "smart_3m"
    case chat15Min = "chat_15m"
    case persistent = "persistent"
    case onDemandOnly = "on_demand"

    public var displayName: String {
        switch self {
        case .onDemandOnly: return "键盘内按需直录（推荐）"
        case .smart3Min: return "后台待命 3 分钟"
        case .chat15Min: return "后台待命 15 分钟"
        case .persistent: return "后台常驻待命（会持续显示系统麦克风指示）"
        }
    }

    public var idleSeconds: TimeInterval? {
        switch self {
        case .smart3Min: return 180
        case .chat15Min: return 900
        case .persistent: return nil
        case .onDemandOnly: return 2
        }
    }
}

public enum VoiceEnginePreference: String, CaseIterable, Codable, Sendable {
    case autoPreferSenseVoice = "auto"
    case sherpaOnly = "sherpa_only"
    case appleOnDeviceOnly = "apple_on_device"

    public var displayName: String {
        switch self {
        case .autoPreferSenseVoice: return "自动（默认使用系统离线语音，后台待命时优先使用已导入模型）"
        case .appleOnDeviceOnly: return "iOS 系统内置离线语音（推荐 · 键盘内按需直录）"
        case .sherpaOnly: return "仅使用已导入模型（需开启后台待命）"
        }
    }
}

public enum EditKind: String, CaseIterable, Codable, Sendable {
    case left, right, up, down, lineStart, lineEnd, selectAll, copy, cut, paste
}

public enum FuzzyFlags {
    public static let zZh: UInt32 = 1 << 0
    public static let cCh: UInt32 = 1 << 1
    public static let sSh: UInt32 = 1 << 2
    public static let nL: UInt32 = 1 << 3
    public static let fH: UInt32 = 1 << 4
    public static let rL: UInt32 = 1 << 5
    public static let inIng: UInt32 = 1 << 6
    public static let enEng: UInt32 = 1 << 7
    public static let anAng: UInt32 = 1 << 8
    public static let ianIang: UInt32 = 1 << 9
    public static let uanUang: UInt32 = 1 << 10

    public static let options: [(flag: UInt32, label: String)] = [
        (zZh, "z = zh（平翘舌）"),
        (cCh, "c = ch（平翘舌）"),
        (sSh, "s = sh（平翘舌）"),
        (nL, "n = l（鼻边音）"),
        (fH, "f = h（唇齿/舌根）"),
        (rL, "r = l"),
        (inIng, "in = ing（前后鼻音）"),
        (enEng, "en = eng（前后鼻音）"),
        (anAng, "an = ang（前后鼻音）"),
        (ianIang, "ian = iang"),
        (uanUang, "uan = uang"),
    ]
}

public let DefaultQuickPhrases: [String] = [
    "好的，收到，谢谢！",
    "我现在不太方便，稍后回复你。",
    "不好意思，让你久等了。",
    "我已经在路上了，马上到。",
    "麻烦发一下定位或具体地址。",
    "没问题，就按这个方案推进。",
]

public enum CandidateKind: String, Codable, Sendable {
    case wholeSentence = "WholeSentence"
    case word = "Word"
    case prefix = "Prefix"
    case character = "Character"
    case `extension` = "Extension"
}

public struct Candidate: Equatable, Codable, Sendable {
    public let text: String
    public let pinyin: String
    public let kind: CandidateKind
    public let consumedSyllables: Int
    public let pinned: Bool
    public let score: Float
    public let corrected: Bool
    public let userBoosted: Bool
    public let consumedUnits: Int?

    public init(
        text: String,
        pinyin: String,
        kind: CandidateKind,
        consumedSyllables: Int,
        pinned: Bool = false,
        score: Float = 0,
        corrected: Bool = false,
        userBoosted: Bool = false,
        consumedUnits: Int? = nil
    ) {
        self.text = text
        self.pinyin = pinyin
        self.kind = kind
        self.consumedSyllables = consumedSyllables
        self.pinned = pinned
        self.score = score
        self.corrected = corrected
        self.userBoosted = userBoosted
        self.consumedUnits = consumedUnits
    }

    public func withScore(_ newScore: Float) -> Candidate {
        Candidate(
            text: text,
            pinyin: pinyin,
            kind: kind,
            consumedSyllables: consumedSyllables,
            pinned: pinned,
            score: newScore,
            corrected: corrected,
            userBoosted: userBoosted,
            consumedUnits: consumedUnits
        )
    }
}

public struct PinyinChoice: Equatable, Hashable, Codable, Sendable {
    public let slot: Int
    public let spelling: String

    public init(slot: Int, spelling: String) {
        self.slot = slot
        self.spelling = spelling
    }
}

public struct Composition: Equatable, Sendable {
    public let preedit: String
    public let digits: [Int]
    public let locks: [Int: String]
    public let candidates: [Candidate]
    public let pinyinChoices: [PinyinChoice]
    public let syllableCount: Int
    public let boundaries: [Int]
    public let focusSlot: Int?
    public let rankingSlots: [Int]?

    public var active: Bool { !preedit.isEmpty }

    public func canMix(in mode: MigalaInputMode) -> Bool {
        guard active else { return true }
        let units = preedit.filter { $0 != "'" }.count
        guard let top = candidates.first, top.consumedUnits == units else { return false }
        // A whole span may still be a decoder completion, e.g. niha → ni hao.
        if mode.isLetterShuangpin || mode == .t9Shuangpin {
            return units == top.consumedSyllables * 2
        }
        return units == top.pinyin.filter { $0.isLetter }.count
    }

    public func utility(in mode: MigalaInputMode) -> UtilityKind {
        guard active else { return .comma }
        if mode.isFourteen { return .clear }
        if mode.isLetterShuangpin && preedit.filter({ $0 != "'" }).count % 2 == 1 { return .clear }
        return .split
    }

    public init(
        preedit: String = "",
        digits: [Int] = [],
        locks: [Int: String] = [:],
        candidates: [Candidate] = [],
        pinyinChoices: [PinyinChoice] = [],
        syllableCount: Int? = nil,
        boundaries: [Int] = [],
        focusSlot: Int? = nil,
        rankingSlots: [Int]? = nil
    ) {
        self.preedit = preedit
        self.digits = digits
        self.locks = locks
        self.candidates = candidates
        self.pinyinChoices = pinyinChoices
        self.syllableCount = syllableCount ?? ((digits.count + 1) / 2)
        self.boundaries = boundaries
        self.focusSlot = focusSlot
        self.rankingSlots = rankingSlots
    }
}

public struct SchemeKeyHints: Equatable, Codable, Sendable {
    public struct Row: Equatable, Codable, Sendable {
        public let initials: String
        public let finals: String

        public init(initials: String, finals: String) {
            self.initials = initials
            self.finals = finals
        }
    }

    public let digits: [Row]

    public init(digits: [Row]) {
        self.digits = digits
    }
}

public enum FinalHighlight: String, CaseIterable, Sendable {
    case theme, blue, teal, orange, purple, rose

    public var label: String {
        switch self {
        case .theme: return "跟随主题"
        case .blue: return "蓝"
        case .teal: return "青绿"
        case .orange: return "橙"
        case .purple: return "紫"
        case .rose: return "玫红"
        }
    }

    public func color(preset: ImeThemePreset, dark: Bool) -> String {
        switch self {
        case .theme:
            switch preset {
            case .weChatClean: return Self.teal.color(preset: preset, dark: dark)
            case .morandiViolet: return Self.purple.color(preset: preset, dark: dark)
            case .pureLight: return Self.blue.color(preset: preset, dark: dark)
            case .iosMinimal: return dark ? "#65D8FF" : "#0062CC"
            }
        case .blue: return dark ? "#92C9FF" : "#1658DA"
        case .teal: return dark ? "#64EBD3" : "#007567"
        case .orange: return dark ? "#FFBF79" : "#AC4800"
        case .purple: return dark ? "#D3B5FF" : "#7936CA"
        case .rose: return dark ? "#FFA9D4" : "#B11B60"
        }
    }
}

public struct KeyboardSettings: Equatable, Codable, Sendable {
    public var showKeyHints: Bool
    private var wholeFinalsOptIn: Bool?
    private var highlightName: String?
    public var wholeFinals: Bool {
        get { wholeFinalsOptIn == true }
        set { wholeFinalsOptIn = newValue ? true : nil }
    }
    public var finalHighlight: FinalHighlight {
        get { highlightName.flatMap(FinalHighlight.init(rawValue:)) ?? .theme }
        set { highlightName = newValue == .theme ? nil : newValue.rawValue }
    }
    private var shuangpinHintsOptOut: Bool?
    public var shuangpinHints: Bool {
        get { shuangpinHintsOptOut != true }
        set { shuangpinHintsOptOut = newValue ? nil : true }
    }
    public var haptics: Bool
    public var hapticStrength: Int
    public var heightPercent: Int
    public var chineseMode: MigalaInputMode
    public var neuralRerankEnabled: Bool
    // Missing from older encoded settings, so store only the explicit opt-out.
    private var nextWordPredictionOptOut: Bool?
    public var nextWordPredictionEnabled: Bool {
        get { nextWordPredictionOptOut != true }
        set { nextWordPredictionOptOut = newValue ? nil : true }
    }
    public var themePreset: ImeThemePreset
    public var oneHanded: OneHandedMode
    public var fuzzyFlags: UInt32
    public var quickPhrases: [String]
    public var voiceStandbyPolicy: VoiceStandbyPolicy
    public var voiceEnginePreference: VoiceEnginePreference

    public var fullPinyin: Bool { chineseMode == .qwertyQuanpin }

    public init(
        showKeyHints: Bool = true,
        haptics: Bool = true,
        hapticStrength: Int = 2,
        heightPercent: Int = 100,
        chineseMode: MigalaInputMode = .t9Shuangpin,
        neuralRerankEnabled: Bool = true,
        themePreset: ImeThemePreset = .iosMinimal,
        oneHanded: OneHandedMode = .off,
        fuzzyFlags: UInt32 = 0,
        quickPhrases: [String] = DefaultQuickPhrases,
        voiceStandbyPolicy: VoiceStandbyPolicy = .onDemandOnly,
        voiceEnginePreference: VoiceEnginePreference = .autoPreferSenseVoice,
        nextWordPredictionEnabled: Bool = true,
        shuangpinHints: Bool = true,
        wholeFinals: Bool = false,
        finalHighlight: FinalHighlight = .theme
    ) {
        self.showKeyHints = showKeyHints
        self.wholeFinalsOptIn = wholeFinals ? true : nil
        self.highlightName = finalHighlight == .theme ? nil : finalHighlight.rawValue
        self.shuangpinHintsOptOut = shuangpinHints ? nil : true
        self.haptics = haptics
        self.hapticStrength = min(max(hapticStrength, 1), 3)
        self.heightPercent = min(max(heightPercent, 75), 130)
        self.chineseMode = chineseMode
        self.neuralRerankEnabled = neuralRerankEnabled
        self.nextWordPredictionOptOut = nextWordPredictionEnabled ? nil : true
        self.themePreset = themePreset
        self.oneHanded = oneHanded
        self.fuzzyFlags = fuzzyFlags
        self.quickPhrases = quickPhrases.isEmpty ? DefaultQuickPhrases : quickPhrases
        self.voiceStandbyPolicy = voiceStandbyPolicy
        self.voiceEnginePreference = voiceEnginePreference
    }
}

public enum UtilityKind: Equatable, Sendable { case comma, period, clear, split }

public struct KeyboardUiState: Equatable, Sendable {
    // Last typing language, retained through number/edit/phrase panels.
    public var englishSymbols = false
    public var sessionId: Int64 = 0
    public var decoding = false
    public var inputVersion: Int64 = 0
    public var partialSelectionId: Int64 = 0
    public var predictionId: Int64 = 0
    public var notice = ""
    public var noticeId: Int64 = 0
    public var composition: Composition
    public var predictions: [String]
    public var settings: KeyboardSettings
    public var enterLabel: String
    public var allowChinese: Bool
    public var privateInput: Bool
    public var needsInputModeSwitchKey: Bool
    public var voiceStatus: String
    public var voiceSubtitle: String
    public var voiceEngineBadge: String
    public var voiceLevel: Int
    public var voiceRecording: Bool
    public var voiceError: Bool
    public var voiceNeedsBootstrap: Bool
    public var schemeHints: SchemeKeyHints?
    public var aiModelActive: Bool
    public var aiPromotedText: String?
    public var clipboardSuggestion: String?

    public init(
        composition: Composition = Composition(),
        predictions: [String] = [],
        settings: KeyboardSettings = KeyboardSettings(),
        enterLabel: String = "换行",
        allowChinese: Bool = true,
        privateInput: Bool = false,
        needsInputModeSwitchKey: Bool = false,
        voiceStatus: String = "",
        voiceSubtitle: String = "",
        voiceEngineBadge: String = "本地识别 · 不落盘",
        voiceLevel: Int = 0,
        voiceRecording: Bool = false,
        voiceError: Bool = false,
        voiceNeedsBootstrap: Bool = false,
        schemeHints: SchemeKeyHints? = nil,
        aiModelActive: Bool = false,
        aiPromotedText: String? = nil,
        clipboardSuggestion: String? = nil
    ) {
        self.composition = composition
        self.predictions = predictions
        self.settings = settings
        self.enterLabel = enterLabel
        self.allowChinese = allowChinese
        self.privateInput = privateInput
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.voiceStatus = voiceStatus
        self.voiceSubtitle = voiceSubtitle
        self.voiceEngineBadge = voiceEngineBadge
        self.voiceLevel = voiceLevel
        self.voiceRecording = voiceRecording
        self.voiceError = voiceError
        self.voiceNeedsBootstrap = voiceNeedsBootstrap
        self.schemeHints = schemeHints
        self.aiModelActive = aiModelActive
        self.aiPromotedText = aiPromotedText
        self.clipboardSuggestion = clipboardSuggestion
    }
}

public enum KeyboardAction: Equatable, Sendable {
    case pinyin(Character)
    case mixed(String)
    case utility(UtilityKind, Int64, MigalaInputMode)
    case setMode(MigalaInputMode)
    case setOneHanded(OneHandedMode)
    case openSettings
    case nextInputMode
    case dismissKeyboard
    case digit(Int)
    case text(String, cursorInsidePair: Bool = false)
    case select(index: Int, candidate: Candidate, version: Int64? = nil)
    case dismissPredictions(Int64)
    case selectPrediction(String)
    case lock(PinyinChoice)
    case focusSlot(Int)
    case pin(Candidate)
    case block(Candidate)
    case cursor(Int)
    case editCommand(EditKind)
    case pasteClipboard
    case dismissClipboard
    case switchPanel(String)
    case returnPanel
    case backspace
    case clear
    case enter
    case voice
    case voiceDown
    case voiceHold
    case voiceRelease
    case voiceCancel
    case voiceBootstrap
}

public struct EditorRoute: Equatable, Sendable {
    public let panel: String
    public let enterLabel: String
    public let allowChinese: Bool
    public let allowLearning: Bool
    public let privateInput: Bool

    public var allowEnglishSuggestions: Bool {
        !privateInput && panel != MigalaPanels.number
    }

    public init(
        panel: String = MigalaPanels.chinese,
        enterLabel: String = "换行",
        allowChinese: Bool = true,
        allowLearning: Bool = true,
        privateInput: Bool = false
    ) {
        self.panel = panel
        self.enterLabel = enterLabel
        self.allowChinese = allowChinese
        self.allowLearning = allowLearning
        self.privateInput = privateInput
    }
}
