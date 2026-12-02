import CryptoKit
import Foundation

public enum LocalAssetError: LocalizedError, Equatable {
    case invalidScheme(String)
    case invalidBackup(String)
    case ioFailure(String)
    case validationStillRunning

    public var errorDescription: String? {
        switch self {
        case .invalidScheme(let msg), .invalidBackup(let msg), .ioFailure(let msg):
            return msg
        case .validationStillRunning:
            return "模型自检仍在进行中，请稍候重试"
        }
    }
}

/// Cross-platform 100% compatible local asset store for custom Shuangpin scheme JSON (`migala3.json`)
/// and personal UserDict backups (`.migala-userdict.tsv` with `# migala-sha256` verification).
public final class LocalAssetStore: @unchecked Sendable {
    public struct LoadedScheme: Equatable, Sendable {
        public let json: String
        public let name: String
        public let hints: SchemeKeyHints?
        public let usingFallback: Bool
    }

    private static let maxSchemeBytes = 64 * 1024
    private static let maxBackupBytes = 16 * 1024 * 1024
    private static let checksumName = "migala-sha256"
    private static let checksumComment = "# migala-sha256 "

    private let container: AppGroupContainer
    private let defaultSchemeJsonProvider: () throws -> String

    public init(container: AppGroupContainer, defaultSchemeJsonProvider: @escaping () throws -> String) {
        self.container = container
        self.defaultSchemeJsonProvider = defaultSchemeJsonProvider
    }

    public func currentScheme() throws -> LoadedScheme {
        let fm = FileManager.default
        if fm.fileExists(atPath: container.customSchemeURL.path) {
            do {
                let raw = try Self.readUtf8(url: container.customSchemeURL, maxBytes: Self.maxSchemeBytes)
                return try Self.parseAndValidateScheme(raw)
            } catch {
                // Damaged custom scheme falls back gracefully to default scheme without crashing IME
                let fallback = try defaultSchemeJsonProvider()
                return LoadedScheme(json: fallback, name: "天枢双拼（默认）", hints: nil, usingFallback: true)
            }
        }
        let fallback = try defaultSchemeJsonProvider()
        return LoadedScheme(json: fallback, name: "天枢双拼（默认）", hints: nil, usingFallback: false)
    }

    public func installScheme(from url: URL) throws -> LoadedScheme {
        let raw = try Self.readUtf8(url: url, maxBytes: Self.maxSchemeBytes)
        return try installScheme(json: raw)
    }

    public func installScheme(json: String) throws -> LoadedScheme {
        let parsed = try Self.parseAndValidateScheme(json)
        guard let data = parsed.json.data(using: .utf8) else {
            throw LocalAssetError.invalidScheme("Invalid UTF-8 scheme encoding")
        }
        try container.atomicWrite(data, to: container.customSchemeURL)
        DarwinNotifier.shared.post(DarwinNotifier.schemeChanged)
        return parsed
    }

    public func resetToDefaultScheme() throws {
        if FileManager.default.fileExists(atPath: container.customSchemeURL.path) {
            try FileManager.default.removeItem(at: container.customSchemeURL)
        }
        DarwinNotifier.shared.post(DarwinNotifier.schemeChanged)
    }

    public func backupUserDictionary() throws -> Data {
        guard let tsv = MigalaCoreBridge.backupUserDict(path: container.userDictURL.path) else {
            throw LocalAssetError.ioFailure("无法导出用户词库")
        }
        guard let newlineIdx = tsv.firstIndex(of: "\n") else {
            throw LocalAssetError.ioFailure("词库导出头部缺失")
        }
        let headerEnd = tsv.index(after: newlineIdx)
        let checksumLine = Self.checksumComment + Self.sha256Hex(tsv) + "\n"
        let combined = String(tsv[..<headerEnd]) + checksumLine + String(tsv[headerEnd...])
        guard let bytes = combined.data(using: .utf8), bytes.count <= Self.maxBackupBytes else {
            throw LocalAssetError.invalidBackup("词库备份体积超出上限")
        }
        return bytes
    }

    public func restoreUserDictionary(from url: URL) throws {
        let raw = try Self.readUtf8(url: url, maxBytes: Self.maxBackupBytes)
        try restoreUserDictionary(tsvText: raw)
    }

    public func restoreUserDictionary(tsvText: String) throws {
        try Self.verifyDictionaryChecksum(tsvText)
        guard MigalaCoreBridge.restoreUserDict(path: container.userDictURL.path, tsv: tsvText) else {
            throw LocalAssetError.invalidBackup("词库格式校验未通过或合并失败")
        }
        DarwinNotifier.shared.post(DarwinNotifier.userDictChanged)
    }

    // MARK: - Validation & Parsing Parity with Android `LocalAssets.kt`

    public static func parseAndValidateScheme(_ rawJson: String) throws -> LoadedScheme {
        let trimmedBom = rawJson.hasPrefix("\u{FEFF}") ? String(rawJson.dropFirst()) : rawJson
        guard MigalaCoreBridge.validateScheme(trimmedBom),
              let data = trimmedBom.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let initials = obj["initials"] as? [String: [String]],
              var finals = obj["finals"] as? [String: [String]],
              let zeroInitialKey = obj["zeroInitialKey"] as? String,
              let displayName = obj["displayName"] as? String else {
            throw LocalAssetError.invalidScheme("自定义双拼键位 JSON 校验失败")
        }

        // Legacy `0` finals migration to `8` (matching Android LocalAssetStore)
        let effectiveJson: String
        if let legacyZeroFinals = finals.removeValue(forKey: "0") {
            var eighth = finals["8"] ?? []
            eighth.append(contentsOf: legacyZeroFinals)
            finals["8"] = eighth
            obj["finals"] = finals
            guard let migratedData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let migratedStr = String(data: migratedData, encoding: .utf8),
                  MigalaCoreBridge.validateScheme(migratedStr) else {
                throw LocalAssetError.invalidScheme("旧版 0 键韵母迁移校验失败")
            }
            effectiveJson = migratedStr + "\n"
        } else {
            effectiveJson = trimmedBom
        }

        let rows: [SchemeKeyHints.Row] = (0..<10).map { digit in
            let key = String(digit)
            let rawInitials = initials[key] ?? []
            let leading = (key == zeroInitialKey) ? (["零"] + rawInitials) : rawInitials
            var seenFinals = Set<String>()
            var finalsDisplay: [String] = []
            for item in finals[key] ?? [] {
                let mapped: String
                switch item {
                case "v": mapped = "ü"
                case "ve", "ue": mapped = "üe"
                default: mapped = item
                }
                if seenFinals.insert(mapped).inserted {
                    finalsDisplay.append(mapped)
                }
            }
            return SchemeKeyHints.Row(
                initials: leading.joined(separator: " "),
                finals: finalsDisplay.joined(separator: " ")
            )
        }
        return LoadedScheme(json: effectiveJson, name: displayName, hints: SchemeKeyHints(digits: rows), usingFallback: false)
    }

    public static func verifyDictionaryChecksum(_ text: String) throws {
        let lines = text.components(separatedBy: "\n")
        var foundChecksumIndex: Int?
        for (idx, line) in lines.enumerated() {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed.hasPrefix("#") else { continue }
            let body = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            if body.lowercased().hasPrefix(checksumName) {
                if idx != 1 || foundChecksumIndex != nil || lines.count < 3 {
                    throw LocalAssetError.invalidBackup("校验和声明仅允许出现在第 2 行")
                }
                foundChecksumIndex = idx
            }
        }
        if foundChecksumIndex != nil {
            guard let firstNewline = text.firstIndex(of: "\n") else {
                throw LocalAssetError.invalidBackup("词库头部格式错误")
            }
            let line2Start = text.index(after: firstNewline)
            guard let line2End = text[line2Start...].firstIndex(of: "\n") else {
                throw LocalAssetError.invalidBackup("词库校验行未闭合")
            }
            let declaredLine = String(text[line2Start..<line2End])
            var payload = text
            payload.removeSubrange(line2Start...line2End)
            let expectedLine = checksumComment + sha256Hex(payload)
            if declaredLine != expectedLine {
                throw LocalAssetError.invalidBackup("词库 SHA-256 校验和不匹配，文件可能已损坏")
            }
        }
    }

    private static func readUtf8(url: URL, maxBytes: Int) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= maxBytes else {
            throw LocalAssetError.ioFailure("文件为空或超过允许体积上限")
        }
        guard let str = String(data: data, encoding: .utf8) else {
            throw LocalAssetError.ioFailure("文件不是合法的 UTF-8 编码")
        }
        return str.hasPrefix("\u{FEFF}") ? String(str.dropFirst()) : str
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Offline Voice Model Store (`SenseVoice-Small int8` & `Whisper` + `silero_vad.onnx`)

public final class VoiceModelStore: @unchecked Sendable {
    public struct Model: Equatable, Sendable {
        public let id: String
        public let family: String
        public let directory: URL
        public let sizeBytes: Int64

        public init(id: String, family: String, directory: URL, sizeBytes: Int64 = 0) {
            self.id = id
            self.family = family
            self.directory = directory
            self.sizeBytes = sizeBytes
        }
    }

    private static let maxArchiveBytes: Int64 = 900 * 1024 * 1024
    private static let allowedFiles: [String: Int64] = [
        "model.int8.onnx": maxArchiveBytes,
        "encoder.int8.onnx": maxArchiveBytes,
        "decoder.int8.onnx": maxArchiveBytes,
        "tokens.txt": 8 * 1024 * 1024,
        "silero_vad.onnx": 8 * 1024 * 1024,
    ]
    private static let uuidRegex = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")

    public let root: URL
    private let lock = NSLock()
    private var pointerURL: URL { root.appendingPathComponent("active") }

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func active() -> Model? {
        lock.withLock {
            guard let id = try? String(contentsOf: pointerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            return readUnlocked(id: id)
        }
    }

    public func available() -> [Model] {
        lock.withLock {
            availableUnlocked()
        }
    }

    @discardableResult
    public func importArchive(at archiveURL: URL, validate: (URL) throws -> Void = { _ in }) throws -> Model {
        let scoped = archiveURL.startAccessingSecurityScopedResource()
        defer { if scoped { archiveURL.stopAccessingSecurityScopedResource() } }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let staging = root.appendingPathComponent("import-\(id)", isDirectory: true)
        let target = root.appendingPathComponent(id, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try SafeZipExtractor.unpack(
            archiveURL: archiveURL,
            destinationDir: staging,
            allowedFiles: Self.allowedFiles,
            maxTotalBytes: Self.maxArchiveBytes
        )
        _ = try Self.detectFamily(in: staging)
        try validate(staging)

        let model: Model = try lock.withLock {
            try FileManager.default.moveItem(at: staging, to: target)
            do {
                try setActiveUnlocked(id)
            } catch {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
            guard let installed = readUnlocked(id: id) else {
                throw LocalAssetError.ioFailure("模型目录落盘后校验失败")
            }
            return installed
        }
        DarwinNotifier.shared.post(DarwinNotifier.voiceModelChanged)
        return model
    }

    public func activate(id: String) throws {
        try lock.withLock {
            try setActiveUnlocked(id)
        }
        DarwinNotifier.shared.post(DarwinNotifier.voiceModelChanged)
    }

    public func remove(id: String) throws {
        let retired: URL = try lock.withLock {
            guard let model = readUnlocked(id: id) else {
                throw LocalAssetError.ioFailure("待删除的模型不存在")
            }
            let wasActive = (try? String(contentsOf: pointerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == id
            let retiredDir = root.appendingPathComponent("removed-\(id)", isDirectory: true)
            try FileManager.default.moveItem(at: model.directory, to: retiredDir)
            if wasActive {
                try restoreActiveUnlocked()
            }
            return retiredDir
        }
        try? FileManager.default.removeItem(at: retired)
        DarwinNotifier.shared.post(DarwinNotifier.voiceModelChanged)
    }

    public func recover() {
        lock.withLock {
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for entry in entries where entry.lastPathComponent.hasPrefix("import-") || entry.lastPathComponent.hasPrefix("removed-") {
                try? FileManager.default.removeItem(at: entry)
            }
            if let currentId = try? String(contentsOf: pointerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               readUnlocked(id: currentId) != nil {
                return
            }
            try? restoreActiveUnlocked()
        }
    }

    public static func detectFamily(in directory: URL) throws -> String {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
        var names = Set<String>()
        for item in items {
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true, (vals?.fileSize ?? 0) > 0 {
                names.insert(item.lastPathComponent)
            }
        }
        let common: Set<String> = ["tokens.txt", "silero_vad.onnx"]
        if names == common.union(["model.int8.onnx"]) {
            return "SenseVoice"
        }
        if names == common.union(["encoder.int8.onnx", "decoder.int8.onnx"]) {
            return "Whisper"
        }
        let foundList = names.sorted().joined(separator: ", ")
        throw LocalAssetError.ioFailure("语音模型 ZIP 文件不完整（已发现：[\(foundList)]；SenseVoice 需包含 model.int8.onnx、tokens.txt、silero_vad.onnx）")
    }

    private func availableUnlocked() -> [Model] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { readUnlocked(id: $0.lastPathComponent) }.sorted { $0.id < $1.id }
    }

    private func readUnlocked(id: String) -> Model? {
        let nsRange = NSRange(id.startIndex..<id.endIndex, in: id)
        guard Self.uuidRegex.firstMatch(in: id, range: nsRange) != nil else { return nil }
        let dir = root.appendingPathComponent(id, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let family = try? Self.detectFamily(in: dir) else {
            return nil
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bytes = files.reduce(Int64(0)) { acc, f in
            acc + Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return Model(id: id.lowercased(), family: family, directory: dir, sizeBytes: bytes)
    }

    private func setActiveUnlocked(_ id: String) throws {
        guard readUnlocked(id: id) != nil else {
            throw LocalAssetError.ioFailure("目标语音模型无效")
        }
        let tmp = root.appendingPathComponent(".active.\(UUID().uuidString).tmp")
        try Data(id.lowercased().utf8).write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: pointerURL.path) {
            _ = try FileManager.default.replaceItemAt(pointerURL, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: pointerURL)
        }
    }

    private func restoreActiveUnlocked() throws {
        let all = availableUnlocked()
        if let latest = all.last {
            try setActiveUnlocked(latest.id)
        } else if FileManager.default.fileExists(atPath: pointerURL.path) {
            try FileManager.default.removeItem(at: pointerURL)
        }
    }
}

// MARK: - Local Neural Text Reranker Model Store (`Qwen3-0.6B Distil Q4_0` / `GPT-2 INT8`)

public final class TextRerankerModelStore: @unchecked Sendable {
    public struct Model: Equatable, Sendable {
        public let id: String
        public let modelId: String
        public let name: String
        public let architecture: String
        public let sizeBytes: Int64
        public let directory: URL
    }

    private static let maxArchiveBytes: Int64 = 128 * 1024 * 1024
    private static let allowedFiles: [String: Int64] = [
        "manifest.json": 64 * 1024,
        "vocab.txt": 4 * 1024 * 1024,
        "model.int8.mglm": maxArchiveBytes,
        "model.q4.mglm": maxArchiveBytes,
    ]
    private static let uuidRegex = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")

    public let root: URL
    private let lock = NSLock()
    private var pointerURL: URL { root.appendingPathComponent("active") }

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func active() -> Model? {
        lock.withLock {
            guard let id = try? String(contentsOf: pointerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            return readUnlocked(id: id)
        }
    }

    @discardableResult
    public func importArchive(at archiveURL: URL, validate: (URL) throws -> Void = defaultValidate) throws -> Model {
        let scoped = archiveURL.startAccessingSecurityScopedResource()
        defer { if scoped { archiveURL.stopAccessingSecurityScopedResource() } }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let staging = root.appendingPathComponent("import-\(id)", isDirectory: true)
        let target = root.appendingPathComponent(id, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try SafeZipExtractor.unpack(
            archiveURL: archiveURL,
            destinationDir: staging,
            allowedFiles: Self.allowedFiles,
            maxTotalBytes: Self.maxArchiveBytes
        )
        _ = try Self.readManifest(in: staging)
        try validate(staging)

        let previous = active()
        let installed: Model = try lock.withLock {
            try FileManager.default.moveItem(at: staging, to: target)
            try setActiveUnlocked(id)
            guard let loaded = readUnlocked(id: id) else {
                throw LocalAssetError.ioFailure("文字重排模型激活失败")
            }
            return loaded
        }
        if let previous, previous.id != installed.id {
            try? FileManager.default.removeItem(at: previous.directory)
        }
        DarwinNotifier.shared.post(DarwinNotifier.rerankerChanged)
        return installed
    }

    @discardableResult
    public func removeActive() -> Bool {
        let removed: URL? = lock.withLock {
            guard let current = activeUnlocked() else { return nil }
            try? FileManager.default.removeItem(at: pointerURL)
            let retired = root.appendingPathComponent("removed-\(current.id)", isDirectory: true)
            try? FileManager.default.moveItem(at: current.directory, to: retired)
            return retired
        }
        if let removed {
            try? FileManager.default.removeItem(at: removed)
            DarwinNotifier.shared.post(DarwinNotifier.rerankerChanged)
            return true
        }
        return false
    }

    public static func defaultValidate(directory: URL) throws {
        let handle = MigalaCoreBridge.openReranker(modelDir: directory.path)
        guard handle != 0 else {
            throw LocalAssetError.ioFailure("无法加载文字重排模型权重")
        }
        defer { MigalaCoreBridge.destroyReranker(handle) }
        guard MigalaCoreBridge.selfTestReranker(handle) else {
            throw LocalAssetError.ioFailure("文字重排模型语义自检未通过")
        }
    }

    private func activeUnlocked() -> Model? {
        guard let id = try? String(contentsOf: pointerURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return readUnlocked(id: id)
    }

    private func readUnlocked(id: String) -> Model? {
        let nsRange = NSRange(id.startIndex..<id.endIndex, in: id)
        guard Self.uuidRegex.firstMatch(in: id, range: nsRange) != nil else { return nil }
        let dir = root.appendingPathComponent(id, isDirectory: true)
        guard let manifest = try? Self.readManifest(in: dir) else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let size = files.reduce(Int64(0)) { acc, f in
            acc + Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return Model(id: id.lowercased(), modelId: manifest.modelId, name: manifest.name, architecture: manifest.arch, sizeBytes: size, directory: dir)
    }

    private func setActiveUnlocked(_ id: String) throws {
        let tmp = root.appendingPathComponent(".active.\(UUID().uuidString).tmp")
        try Data(id.lowercased().utf8).write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: pointerURL.path) {
            _ = try FileManager.default.replaceItemAt(pointerURL, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: pointerURL)
        }
    }

    private static func readManifest(in directory: URL) throws -> (modelId: String, name: String, arch: String) {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
        var present = Set<String>()
        for item in items {
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true, (vals?.fileSize ?? 0) > 0 {
                present.insert(item.lastPathComponent)
            }
        }
        let hasWeight = present.contains("model.q4.mglm") || present.contains("model.int8.mglm")
        guard present.contains("manifest.json"), present.contains("vocab.txt"), hasWeight else {
            throw LocalAssetError.ioFailure("文字重排模型包缺失必需文件")
        }
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        guard let json = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any] else {
            throw LocalAssetError.ioFailure("manifest.json 解析失败")
        }
        let version = json["version"] as? Int ?? 0
        let arch = json["architecture"] as? String ?? ""
        let quant = json["quantization"] as? String ?? ""
        let modelId = (json["modelId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (json["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validV1 = version == 1 && arch == "gpt2-causal-int8" && quant == "int8" && present.contains("model.int8.mglm")
        let validV2 = version == 2 && (arch == "tianshu-qwen3-distil-q4" || arch == "gpt2-causal-q4") && quant == "q4_0" && present.contains("model.q4.mglm")
        guard (validV1 || validV2), !modelId.isEmpty, !name.isEmpty else {
            throw LocalAssetError.ioFailure("不支持的文字重排模型规格")
        }
        return (modelId, name, arch)
    }
}
