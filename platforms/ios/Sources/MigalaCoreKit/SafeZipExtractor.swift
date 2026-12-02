import Compression
import Foundation
import zlib

public enum SafeZipError: LocalizedError, Equatable {
    case invalidArchive(String)
    case unsafeEntryPath(String)
    case unsupportedEntry(String)
    case sizeLimitExceeded(String)
    case emptyEntry(String)
    case crcMismatch(String)
    case decompressionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArchive(let msg),
             .unsafeEntryPath(let msg),
             .unsupportedEntry(let msg),
             .sizeLimitExceeded(let msg),
             .emptyEntry(let msg),
             .crcMismatch(let msg),
             .decompressionFailed(let msg):
            return msg
        }
    }
}

/// Pure-Swift security-hardened ZIP extractor using Apple's built-in `Compression` + `zlib` CRC32.
/// Enforces identical security invariants to Android's `VoiceModels.unpack` & `TextRerankerModels.unpack`:
/// - Rejects `..` or absolute paths
/// - Rejects mixed flat + nested folder layouts or depth > 2
/// - Whitelists allowed filenames and per-file + total archive byte caps
/// - Verifies CRC-32 and uncompressed sizes
public enum SafeZipExtractor {
    public static func unpack(
        archiveURL: URL,
        destinationDir: URL,
        allowedFiles: [String: Int64],
        maxTotalBytes: Int64
    ) throws {
        // Memory-map the ZIP archive read-only so even a 200 MB SenseVoice ZIP uses near-zero dirty heap!
        let data = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        try unpack(data: data, destinationDir: destinationDir, allowedFiles: allowedFiles, maxTotalBytes: maxTotalBytes)
    }

    public static func unpack(
        data: Data,
        destinationDir: URL,
        allowedFiles: [String: Int64],
        maxTotalBytes: Int64
    ) throws {
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        guard data.count >= 22 else {
            throw SafeZipError.invalidArchive("ZIP archive is truncated or empty")
        }

        let eocdOffset = try findEndOfCentralDirectory(in: data)
        let totalEntries = Int(readUInt16LE(data, at: eocdOffset + 10))
        let cdSize = Int(readUInt32LE(data, at: eocdOffset + 12))
        let cdOffset = Int(readUInt32LE(data, at: eocdOffset + 16))
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocdOffset else {
            throw SafeZipError.invalidArchive("Corrupted ZIP central directory bounds")
        }

        var seenNames = Set<String>()
        var totalWritten: Int64 = 0
        var topFolder: String?
        var sawFlat = false
        var cursor = cdOffset

        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdOffset + cdSize,
                  readUInt32LE(data, at: cursor) == 0x02014b50 else {
                throw SafeZipError.invalidArchive("Invalid ZIP central directory header signature")
            }
            let method = readUInt16LE(data, at: cursor + 10)
            let expectedCrc = readUInt32LE(data, at: cursor + 16)
            let compressedSize = Int64(readUInt32LE(data, at: cursor + 20))
            let uncompressedSize = Int64(readUInt32LE(data, at: cursor + 24))
            let nameLen = Int(readUInt16LE(data, at: cursor + 28))
            let extraLen = Int(readUInt16LE(data, at: cursor + 30))
            let commentLen = Int(readUInt16LE(data, at: cursor + 32))
            let localHeaderOffset = Int(readUInt32LE(data, at: cursor + 42))

            let headerEnd = cursor + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cdOffset + cdSize else {
                throw SafeZipError.invalidArchive("Truncated ZIP central directory entry")
            }
            let nameSlice = data.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen))
            guard let rawEntryName = String(data: nameSlice, encoding: .utf8) else {
                throw SafeZipError.invalidArchive("Non-UTF8 ZIP entry name")
            }
            cursor = headerEnd

            let normalized = rawEntryName.replacingOccurrences(of: "\\", with: "/")
            let segments = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if normalized.hasPrefix("/") || segments.contains("..") {
                throw SafeZipError.unsafeEntryPath("Unsafe ZIP entry path: \(rawEntryName)")
            }
            if normalized.hasSuffix("/") || normalized.hasPrefix("__MACOSX/") || normalized == ".DS_Store" || normalized.hasSuffix("/.DS_Store") {
                continue
            }

            let parts = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            let fileName: String
            switch parts.count {
            case 1:
                if topFolder != nil {
                    throw SafeZipError.unsafeEntryPath("Mixed root and nested ZIP entries")
                }
                sawFlat = true
                fileName = parts[0]
            case 2:
                if sawFlat {
                    throw SafeZipError.unsafeEntryPath("Mixed root and nested ZIP entries")
                }
                if topFolder == nil { topFolder = parts[0] }
                if topFolder != parts[0] {
                    throw SafeZipError.unsafeEntryPath("Multiple top-level folders in model ZIP")
                }
                fileName = parts[1]
            default:
                throw SafeZipError.unsafeEntryPath("Unsupported nested ZIP entry path: \(rawEntryName)")
            }

            guard let fileLimit = allowedFiles[fileName], seenNames.insert(fileName).inserted else {
                throw SafeZipError.unsupportedEntry("Unsupported or duplicate ZIP entry: \(fileName)")
            }
            if uncompressedSize <= 0 {
                throw SafeZipError.emptyEntry("Empty model entry: \(fileName)")
            }
            if uncompressedSize > fileLimit || totalWritten + uncompressedSize > maxTotalBytes {
                throw SafeZipError.sizeLimitExceeded("Archive exceeds size limit at \(fileName)")
            }

            guard localHeaderOffset + 30 <= data.count,
                  readUInt32LE(data, at: localHeaderOffset) == 0x04034b50 else {
                throw SafeZipError.invalidArchive("Invalid local file header for \(fileName)")
            }
            let localNameLen = Int(readUInt16LE(data, at: localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16LE(data, at: localHeaderOffset + 28))
            let payloadStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + Int(compressedSize)
            guard payloadStart >= 0, payloadEnd <= data.count else {
                throw SafeZipError.invalidArchive("Out-of-bounds payload for \(fileName)")
            }

            let outURL = destinationDir.appendingPathComponent(fileName)
            let written = try extractPayload(
                data: data,
                range: payloadStart..<payloadEnd,
                method: method,
                expectedSize: uncompressedSize,
                expectedCrc: expectedCrc,
                fileLimit: fileLimit,
                outURL: outURL,
                fileName: fileName
            )
            totalWritten += written
            if totalWritten > maxTotalBytes {
                throw SafeZipError.sizeLimitExceeded("Archive total exceeds \(maxTotalBytes) bytes")
            }
        }

        if seenNames.isEmpty {
            throw SafeZipError.invalidArchive("Archive contains no valid model files")
        }
    }

    private static func extractPayload(
        data: Data,
        range: Range<Int>,
        method: UInt16,
        expectedSize: Int64,
        expectedCrc: UInt32,
        fileLimit: Int64,
        outURL: URL,
        fileName: String
    ) throws -> Int64 {
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }

        var crc: uLong = crc32(0, nil, 0)
        var written: Int64 = 0

        switch method {
        case 0: // STORED
            let chunkSize = 64 * 1024
            var pos = range.lowerBound
            while pos < range.upperBound {
                let end = min(pos + chunkSize, range.upperBound)
                let slice = data.subdata(in: pos..<end)
                written += Int64(slice.count)
                if written > fileLimit {
                    throw SafeZipError.sizeLimitExceeded("Entry \(fileName) exceeded limit")
                }
                slice.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: Bytef.self).baseAddress {
                        crc = crc32(crc, base, uInt(slice.count))
                    }
                }
                try handle.write(contentsOf: slice)
                pos = end
            }

        case 8: // DEFLATE (raw RFC-1951 stream)
            var stream = z_stream()
            let initRc = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initRc == Z_OK else {
                throw SafeZipError.decompressionFailed("Failed to initialize inflate stream")
            }
            defer { inflateEnd(&stream) }

            let outChunkSize = 64 * 1024
            var outBuffer = [UInt8](repeating: 0, count: outChunkSize)

            try data.withUnsafeBytes { rawArchive in
                guard let archiveBase = rawArchive.bindMemory(to: Bytef.self).baseAddress else {
                    throw SafeZipError.invalidArchive("Unreadable archive buffer")
                }
                var inPtr = UnsafeMutablePointer<Bytef>(mutating: archiveBase.advanced(by: range.lowerBound))
                var remainingIn = range.count

                while true {
                    let feed = min(remainingIn, 64 * 1024)
                    stream.next_in = inPtr
                    stream.avail_in = uInt(feed)

                    repeat {
                        let produced: Int = try outBuffer.withUnsafeMutableBufferPointer { outBuf in
                            stream.next_out = outBuf.baseAddress
                            stream.avail_out = uInt(outChunkSize)
                            let rc = inflate(&stream, Z_NO_FLUSH)
                            if rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR {
                                throw SafeZipError.decompressionFailed("Deflate error \(rc) in \(fileName)")
                            }
                            return outChunkSize - Int(stream.avail_out)
                        }
                        if produced > 0 {
                            written += Int64(produced)
                            if written > fileLimit {
                                throw SafeZipError.sizeLimitExceeded("Inflated \(fileName) exceeded limit")
                            }
                            outBuffer.withUnsafeBufferPointer { outBuf in
                                crc = crc32(crc, outBuf.baseAddress, uInt(produced))
                            }
                            try handle.write(contentsOf: outBuffer.prefix(produced))
                        }
                    } while stream.avail_out == 0

                    let consumed = feed - Int(stream.avail_in)
                    inPtr = inPtr.advanced(by: consumed)
                    remainingIn -= consumed
                    if remainingIn == 0 && stream.avail_in == 0 {
                        break
                    }
                    if consumed == 0 && stream.avail_out == uInt(outChunkSize) {
                        break
                    }
                }
            }

        default:
            throw SafeZipError.invalidArchive("Unsupported ZIP compression method \(method) in \(fileName)")
        }

        if written <= 0 {
            throw SafeZipError.emptyEntry("Empty unpacked entry: \(fileName)")
        }
        if written != expectedSize {
            throw SafeZipError.invalidArchive("Size mismatch for \(fileName): expected \(expectedSize), got \(written)")
        }
        if UInt32(crc & 0xffff_ffff) != expectedCrc {
            throw SafeZipError.crcMismatch("CRC-32 mismatch for \(fileName)")
        }
        return written
    }

    private static func findEndOfCentralDirectory(in data: Data) throws -> Int {
        let minOffset = max(0, data.count - 65_557)
        var pos = data.count - 22
        while pos >= minOffset {
            if readUInt32LE(data, at: pos) == 0x06054b50 {
                return pos
            }
            pos -= 1
        }
        throw SafeZipError.invalidArchive("Missing ZIP End-of-Central-Directory signature")
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
