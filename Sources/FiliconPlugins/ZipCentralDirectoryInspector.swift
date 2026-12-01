import FiliconZipValidation
import Foundation

/// Checks the records actually used by the system extractor as well as the
/// directory and verifies each payload without writing decompressed data.
enum ZipCentralDirectoryInspector {
    static func inspect(_ url: URL) throws -> (facts: PluginContentFacts, requiresUnzip: Bool) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 22 else { throw malformed("ZIP archive is truncated") }
        let start = max(0, data.count - 65_557)
        var eocd: Int?
        for offset in stride(from: data.count - 22, through: start, by: -1) {
            if u32(data, offset) == 0x0605_4b50 && offset + 22 + Int(u16(data, offset + 20)) == data.count {
                eocd = offset; break
            }
        }
        guard let eocd, u16(data, eocd + 4) == 0, u16(data, eocd + 6) == 0,
              u16(data, eocd + 8) == u16(data, eocd + 10) else { throw malformed("ZIP end record is invalid") }
        let count = Int(u16(data, eocd + 10))
        let centralSize = Int(u32(data, eocd + 12)), centralStart = Int(u32(data, eocd + 16))
        guard count != 0xffff, centralSize != Int(UInt32.max), centralStart != Int(UInt32.max),
              count <= pluginExpandedMaximumFileCount,
              centralStart <= eocd, centralSize == eocd - centralStart else { throw malformed("ZIP directory is invalid") }
        var cursor = centralStart, files = 0, names = Set<String>(), ranges: [Range<Int>] = []
        var compressed: Int64 = 0, expanded: Int64 = 0, requiresUnzip = false
        for _ in 0..<count {
            try Task.checkCancellation()
            guard cursor <= eocd - 46, u32(data, cursor) == 0x0201_4b50 else { throw malformed("ZIP directory is malformed") }
            let flags = u16(data, cursor + 8), method = u16(data, cursor + 10)
            guard flags & ~UInt16(0x080e) == 0, method == 0 || method == 8 else { throw malformed("ZIP feature is unsupported") }
            let crc = u32(data, cursor + 16), compressedSize = u32(data, cursor + 20), expandedSize = u32(data, cursor + 24)
            let nameSize = Int(u16(data, cursor + 28)), extraSize = Int(u16(data, cursor + 30)), commentSize = Int(u16(data, cursor + 32))
            let end = cursor + 46 + nameSize + extraSize + commentSize
            let local = Int(u32(data, cursor + 42))
            guard nameSize > 0, end <= eocd, compressedSize != UInt32.max, expandedSize != UInt32.max,
                  u16(data, cursor + 34) == 0, local < centralStart,
                  let name = String(data: data[(cursor + 46)..<(cursor + 46 + nameSize)], encoding: .utf8) else {
                throw malformed("ZIP directory entry is invalid")
            }
            let path = name.hasSuffix("/") ? String(name.dropLast()) : name
            guard !path.isEmpty else { throw malformed("ZIP path is empty") }
            let safe = try PluginSecurity.safeRelativePath(path)
            guard names.insert(safe.lowercased()).inserted else { throw malformed("duplicate archive path") }
            let mode = u32(data, cursor + 38) >> 16, kind = mode & 0o170000
            if kind == 0o120000 { throw PluginError.symbolicLinkNotAllowed(name) }
            guard kind == 0 || kind == 0o040000 || kind == 0o100000,
                  (kind != 0o040000 || name.hasSuffix("/")), (kind != 0o100000 || !name.hasSuffix("/")) else {
                throw malformed("special archive entries are not allowed")
            }
            try validateExtra(data, range: (cursor + 46 + nameSize)..<(cursor + 46 + nameSize + extraSize), name: name)
            guard local <= centralStart - 30, u32(data, local) == 0x0403_4b50,
                  u16(data, local + 6) == flags, u16(data, local + 8) == method else { throw malformed("ZIP local header differs from directory") }
            let localNameSize = Int(u16(data, local + 26)), localExtraSize = Int(u16(data, local + 28))
            let payload = local + 30 + localNameSize + localExtraSize
            guard payload <= centralStart, localNameSize == nameSize,
                  data[(local + 30)..<(local + 30 + localNameSize)] == data[(cursor + 46)..<(cursor + 46 + nameSize)],
                  Int(compressedSize) <= centralStart - payload else { throw malformed("ZIP local entry differs from directory") }
            try validateExtra(data, range: (local + 30 + localNameSize)..<payload, name: name)
            let localCRC = u32(data, local + 14), localCompressed = u32(data, local + 18), localExpanded = u32(data, local + 22)
            let descriptor = flags & 8 != 0
            guard (localCRC == crc || (descriptor && localCRC == 0)),
                  (localCompressed == compressedSize || (descriptor && localCompressed == 0)),
                  (localExpanded == expandedSize || (descriptor && localExpanded == 0)) else { throw malformed("ZIP sizes differ between headers") }
            var localEnd = payload + Int(compressedSize)
            if descriptor {
                var signed = false
                if localEnd <= centralStart - 16, u32(data, localEnd) == 0x0807_4b50,
                   u32(data, localEnd + 4) == crc, u32(data, localEnd + 8) == compressedSize,
                   u32(data, localEnd + 12) == expandedSize { localEnd += 4; signed = true }
                guard localEnd <= centralStart - 12, u32(data, localEnd) == crc,
                      u32(data, localEnd + 4) == compressedSize, u32(data, localEnd + 8) == expandedSize else {
                    throw malformed("ZIP data descriptor is invalid")
                }
                if !signed { requiresUnzip = true }
                localEnd += 12
            }
            if name.hasSuffix("/") {
                guard expandedSize == 0 else { throw malformed("ZIP directory contains data") }
            } else { files += 1 }
            compressed += Int64(compressedSize); expanded += Int64(expandedSize)
            try PluginSecurity.validateContentFacts(.init(fileCount: files, expandedBytes: expanded))
            let valid = data.withUnsafeBytes { raw in
                filicon_validate_zip_payload(raw.baseAddress!.advanced(by: payload).assumingMemoryBound(to: UInt8.self),
                                             Int(compressedSize), method, UInt64(expandedSize), crc) == 1
            }
            try Task.checkCancellation()
            guard valid else { throw malformed("ZIP payload does not match declared size or checksum") }
            ranges.append(local..<localEnd)
            cursor = end
        }
        guard cursor == eocd else { throw malformed("ZIP directory has unlisted data") }
        var localCursor = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound == localCursor else { throw malformed("ZIP has overlapping or unlisted entries") }
            localCursor = range.upperBound
        }
        guard localCursor == centralStart else { throw malformed("ZIP has unlisted local data") }
        let facts = PluginContentFacts(fileCount: files, expandedBytes: expanded, compressedBytes: max(1, compressed))
        try PluginSecurity.validateContentFacts(facts)
        return (facts, requiresUnzip)
    }

    private static func validateExtra(_ data: Data, range: Range<Int>, name: String) throws {
        var position = range.lowerBound
        while position < range.upperBound {
            guard position <= range.upperBound - 4 else { throw malformed("ZIP extra field is truncated") }
            let kind = u16(data, position), length = Int(u16(data, position + 2))
            position += 4
            guard length <= range.upperBound - position else { throw malformed("ZIP extra field is truncated") }
            if kind == 0x0001 || kind == 0x9901 { throw malformed("ZIP64 or encrypted entries are unsupported") }
            if kind == 0x7075 {
                guard length >= 5, data[position] == 1,
                      String(data: data[(position + 5)..<(position + length)], encoding: .utf8) == name else {
                    throw malformed("ZIP alternate path differs from its filename")
                }
            }
            position += length
        }
    }
    private static func malformed(_ reason: String) -> PluginError { .invalidManifest(reason) }
    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        guard offset >= 0, offset <= data.count - 2 else { return .max }
        return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }
    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset <= data.count - 4 else { return .max }
        return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}
