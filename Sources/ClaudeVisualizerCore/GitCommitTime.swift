import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// #195: the committer time of a Git commit, read from the repository's
/// files: loose objects, and pack files through their version 2 index
/// (offset and ref deltas included), in the repository's own object folder
/// and the ones `objects/info/alternates` names. SHA-1 and SHA-256 object
/// ids. No Git process runs (on a Mac without the developer tools, starting
/// `git` opens an install prompt), and nothing is written.
///
/// Repository files are untrusted input: every read is bounded (object size,
/// delta depth, number and size of packs and indexes, alternates, and the
/// work one `Reader` may do), every offset is checked against the file it
/// reads, the commit read must hash to the id asked for (so corruption that
/// still inflates, in the object or a delta base, is caught), and anything
/// over a bound, unreadable or malformed is nil: not a time, never a guess
/// and never a crash.
enum GitCommitTime {
    /// An inflated object (a commit, a delta or a delta's base) larger than
    /// this is not read.
    static let maximumObjectBytes = 1 << 20
    static let maximumDeltaDepth = 64
    static let maximumPacks = 256
    static let maximumIndexBytes: Int64 = 512 << 20
    static let maximumPackBytes: Int64 = 64 << 30
    static let maximumObjectDirectories = 16
    static let maximumAlternatesDepth = 4
    static let maximumAlternatesBytes = 64 << 10

    /// What one reader may do: objects read and bytes inflated.
    struct Budget {
        var objects = 65_536
        var bytes = 256 << 20
    }

    /// Reads commits of one repository (its Git common dir) under one budget.
    /// A reader serves one look at the repository (it is made afresh for
    /// each, so nothing it learned outlives that look) and keeps each
    /// answer by object id meanwhile.
    final class Reader {
        let commonDirectory: String
        private var budget: Budget
        private var directories: [String]?
        private var packs: [String: [Pack]] = [:]
        private var bases: [String: (type: Int, data: Data)] = [:]
        private var times: [String: Int64?] = [:]

        init(commonDirectory: String, budget: Budget = Budget()) {
            self.commonDirectory = commonDirectory
            self.budget = budget
        }

        deinit {
            for list in packs.values { for pack in list { pack.close() } }
        }

        /// The committer time (seconds since 1970) of commit `oid`, nil when
        /// it cannot be read within the bounds or is not a commit.
        func committerTime(_ oid: String) -> Int64? {
            if let known = times[oid] { return known }
            guard let id = GitCommitTime.objectID(oid) else { return nil }
            var time: Int64?
            if let object = object(id, depth: 0), object.type == 1, GitCommitTime.hashes(object.data, to: id) {
                time = GitCommitTime.committerTime(ofCommit: object.data)
            }
            times[oid] = time
            return time
        }

        /// The object folders to search: the repository's own, then its
        /// alternates (and theirs), each once.
        private func objectDirectories() -> [String] {
            if let directories { return directories }
            var found: [String] = []
            var seen: Set<String> = []
            func add(_ path: String, depth: Int) {
                guard found.count < GitCommitTime.maximumObjectDirectories,
                      let real = T3WorktreeEvidence.realPath(path), !seen.contains(real),
                      GitCommitTime.isDirectory(real) else { return }
                seen.insert(real)
                found.append(real)
                guard depth < GitCommitTime.maximumAlternatesDepth,
                      let data = GitCommitTime.readFile(real + "/info/alternates", maximumBytes: GitCommitTime.maximumAlternatesBytes)
                else { return }
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    let entry = line.trimmingCharacters(in: .whitespaces)
                    // A quoted path is left out: missing evidence, never a guess.
                    guard !entry.isEmpty, !entry.hasPrefix("#"), !entry.hasPrefix("\"") else { continue }
                    add(entry.hasPrefix("/") ? entry : real + "/" + entry, depth: depth + 1)
                }
            }
            add(commonDirectory + "/objects", depth: 0)
            directories = found
            return found
        }

        private func spend(objects: Int = 1, bytes: Int = 0) -> Bool {
            budget.objects -= objects
            budget.bytes -= bytes
            return budget.objects >= 0 && budget.bytes >= 0
        }

        /// Object `id`, whole (deltas applied): its type (1 commit, 2 tree,
        /// 3 blob, 4 tag) and content.
        private func object(_ id: [UInt8], depth: Int) -> (type: Int, data: Data)? {
            guard depth <= GitCommitTime.maximumDeltaDepth, spend() else { return nil }
            let hex = GitCommitTime.hex(id)
            for directory in objectDirectories() {
                if let loose = loose(hex, in: directory) { return loose }
                for pack in packList(directory) {
                    if let offset = pack.offset(of: id) { return packed(pack, at: offset, depth: depth) }
                }
            }
            return nil
        }

        private func loose(_ hex: String, in directory: String) -> (type: Int, data: Data)? {
            let path = directory + "/" + hex.prefix(2) + "/" + hex.dropFirst(2)
            guard let compressed = GitCommitTime.readFile(path, maximumBytes: GitCommitTime.maximumObjectBytes + 4096),
                  let whole = GitCommitTime.inflate(compressed, limit: GitCommitTime.maximumObjectBytes + 64),
                  spend(objects: 0, bytes: whole.count),
                  let nul = whole.firstIndex(of: 0), nul - whole.startIndex <= 32 else { return nil }
            let header = String(decoding: whole[whole.startIndex..<nul], as: UTF8.self).split(separator: " ")
            guard header.count == 2, let size = Int(header[1]), size >= 0, size == whole.endIndex - nul - 1 else { return nil }
            let type: Int
            switch header[0] {
            case "commit": type = 1
            case "tree": type = 2
            case "blob": type = 3
            case "tag": type = 4
            default: return nil
            }
            return (type, Data(whole[(nul + 1)...]))
        }

        private func packList(_ directory: String) -> [Pack] {
            if let known = packs[directory] { return known }
            var list: [Pack] = []
            let folder = directory + "/pack"
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for name in names.sorted() where name.hasSuffix(".idx") && name.hasPrefix("pack-") {
                guard list.count < GitCommitTime.maximumPacks else { break }
                let base = folder + "/" + name.dropLast(4)
                if let pack = Pack(index: base + ".idx", pack: base + ".pack") { list.append(pack) }
            }
            packs[directory] = list
            return list
        }

        /// The object at `offset` in `pack`, deltas applied.
        private func packed(_ pack: Pack, at offset: Int64, depth: Int) -> (type: Int, data: Data)? {
            let cacheKey = pack.packPath + "\u{0}" + String(offset)
            if let known = bases[cacheKey] { return known }
            guard depth <= GitCommitTime.maximumDeltaDepth, let entry = pack.entry(at: offset),
                  entry.size <= GitCommitTime.maximumObjectBytes,
                  spend(bytes: entry.size),
                  let content = pack.inflate(at: entry.dataOffset, size: entry.size) else { return nil }
            var result: (type: Int, data: Data)?
            switch entry.type {
            case 1, 2, 3, 4:
                result = (entry.type, content)
            case 6:
                guard let baseOffset = entry.baseOffset, let base = packed(pack, at: baseOffset, depth: depth + 1),
                      let applied = GitCommitTime.applyDelta(content, to: base.data) else { return nil }
                result = (base.type, applied)
            case 7:
                guard let baseID = entry.baseID, let base = object(baseID, depth: depth + 1),
                      let applied = GitCommitTime.applyDelta(content, to: base.data) else { return nil }
                result = (base.type, applied)
            default:
                return nil
            }
            if let result, bases.count < 1024 { bases[cacheKey] = result }
            return result
        }
    }

    // MARK: Pack files

    /// One pack and its version 2 index, read with `pread` only where needed.
    final class Pack {
        let packPath: String
        private let indexFile: Int32
        private let packFile: Int32
        private let indexSize: Int64
        private let packSize: Int64
        private let count: Int
        private let hashLength: Int
        private var closed = false

        struct Entry {
            let type: Int
            let size: Int
            let dataOffset: Int64
            let baseOffset: Int64?
            let baseID: [UInt8]?
        }

        /// nil unless both files are regular, within the bounds, and the
        /// index and pack headers are well formed. The hash length is the
        /// one the index's size gives (20 or 32).
        init?(index: String, pack: String) {
            guard let indexFile = GitCommitTime.openRegular(index) else { return nil }
            guard let packFile = GitCommitTime.openRegular(pack) else { Darwin_close(indexFile); return nil }
            let indexSize = GitCommitTime.size(indexFile), packSize = GitCommitTime.size(packFile)
            guard indexSize >= 8 + 1024, indexSize <= GitCommitTime.maximumIndexBytes,
                  packSize >= 12 + 20, packSize <= GitCommitTime.maximumPackBytes,
                  let header = GitCommitTime.pread(indexFile, at: 0, count: 8 + 1024),
                  header.prefix(8) == Data([0xff, 0x74, 0x4f, 0x63, 0, 0, 0, 2]),
                  let packHeader = GitCommitTime.pread(packFile, at: 0, count: 12),
                  packHeader.prefix(4) == Data("PACK".utf8),
                  [2, 3].contains(GitCommitTime.uint32(packHeader, 4)) else {
                Darwin_close(indexFile); Darwin_close(packFile); return nil
            }
            let count = Int(GitCommitTime.uint32(header, 8 + 255 * 4))
            // Names, CRCs and offsets, plus two trailing checksums: the size
            // decides the hash length, and the large offsets must fit too.
            var length = 0
            for candidate in [20, 32] {
                let fixed = Int64(8 + 1024) + Int64(count) * Int64(candidate + 8) + Int64(2 * candidate)
                if indexSize >= fixed, (indexSize - fixed) % 8 == 0, (indexSize - fixed) / 8 <= Int64(count) {
                    length = candidate
                    break
                }
            }
            guard length != 0, count > 0, packSize >= 12 + Int64(length) else {
                Darwin_close(indexFile); Darwin_close(packFile); return nil
            }
            self.packPath = pack
            self.indexFile = indexFile
            self.packFile = packFile
            self.indexSize = indexSize
            self.packSize = packSize
            self.count = count
            self.hashLength = length
        }

        func close() {
            guard !closed else { return }
            closed = true
            Darwin_close(indexFile)
            Darwin_close(packFile)
        }

        deinit { close() }

        private var namesOffset: Int64 { 8 + 1024 }
        private var offsetsOffset: Int64 { namesOffset + Int64(count) * Int64(hashLength + 4) }
        private var largeOffsetsOffset: Int64 { offsetsOffset + Int64(count) * 4 }
        private var largeOffsetsEnd: Int64 { indexSize - Int64(2 * hashLength) }

        /// The pack offset of object `id`, from the index (binary search
        /// within its fan-out bucket).
        func offset(of id: [UInt8]) -> Int64? {
            guard id.count == hashLength, !closed else { return nil }
            let first = Int(id[0])
            var lo = 0
            if first > 0 {
                guard let lowData = GitCommitTime.pread(indexFile, at: 8 + Int64(first - 1) * 4, count: 4) else { return nil }
                lo = Int(GitCommitTime.uint32(lowData, 0))
            }
            guard let highData = GitCommitTime.pread(indexFile, at: 8 + Int64(first) * 4, count: 4) else { return nil }
            var hi = Int(GitCommitTime.uint32(highData, 0))
            guard lo <= hi, hi <= count else { return nil }
            let wanted = Data(id)
            var steps = 0
            while lo < hi {
                steps += 1
                guard steps <= 64 else { return nil }
                let mid = lo + (hi - lo) / 2
                guard let name = GitCommitTime.pread(indexFile, at: namesOffset + Int64(mid) * Int64(hashLength), count: hashLength) else { return nil }
                if name == wanted { return entryOffset(mid) }
                if name.lexicographicallyPrecedes(wanted) { lo = mid + 1 } else { hi = mid }
            }
            return nil
        }

        private func entryOffset(_ index: Int) -> Int64? {
            guard let raw = GitCommitTime.pread(indexFile, at: offsetsOffset + Int64(index) * 4, count: 4) else { return nil }
            let value = GitCommitTime.uint32(raw, 0)
            var offset: Int64
            if value & 0x8000_0000 == 0 {
                offset = Int64(value)
            } else {
                let large = largeOffsetsOffset + Int64(value & 0x7fff_ffff) * 8
                guard large + 8 <= largeOffsetsEnd, let bytes = GitCommitTime.pread(indexFile, at: large, count: 8) else { return nil }
                let high = Int64(GitCommitTime.uint32(bytes, 0)), low = Int64(GitCommitTime.uint32(bytes, 4))
                guard high < 0x8000_0000 else { return nil }
                offset = high << 32 | low
            }
            guard offset >= 12, offset < packSize - Int64(hashLength) else { return nil }
            return offset
        }

        /// The header of the entry at `offset`: its type, inflated size, where
        /// its data starts, and its delta base.
        func entry(at offset: Int64) -> Entry? {
            guard !closed, offset >= 12, offset < packSize - Int64(hashLength) else { return nil }
            let available = Int(min(Int64(16 + hashLength), packSize - Int64(hashLength) - offset))
            guard let bytes = GitCommitTime.pread(packFile, at: offset, count: available), !bytes.isEmpty else { return nil }
            var index = bytes.startIndex
            var byte = bytes[index]
            let type = Int((byte >> 4) & 7)
            var size = Int(byte & 0x0f)
            var shift = 4
            while byte & 0x80 != 0 {
                index += 1
                guard index < bytes.endIndex, shift <= 28 else { return nil }
                byte = bytes[index]
                size |= Int(byte & 0x7f) << shift
                shift += 7
            }
            index += 1
            var baseOffset: Int64?
            var baseID: [UInt8]?
            if type == 6 {
                guard index < bytes.endIndex else { return nil }
                byte = bytes[index]
                var distance = Int64(byte & 0x7f)
                var used = 1
                while byte & 0x80 != 0 {
                    index += 1
                    used += 1
                    guard index < bytes.endIndex, used <= 8 else { return nil }
                    byte = bytes[index]
                    distance = ((distance + 1) << 7) | Int64(byte & 0x7f)
                }
                index += 1
                guard distance > 0, distance < offset, offset - distance >= 12 else { return nil }
                baseOffset = offset - distance
            } else if type == 7 {
                guard index + hashLength <= bytes.endIndex else { return nil }
                baseID = Array(bytes[index..<(index + hashLength)])
                index += hashLength
            }
            let dataOffset = offset + Int64(index - bytes.startIndex)
            guard dataOffset < packSize - Int64(hashLength) else { return nil }
            return Entry(type: type, size: size, dataOffset: dataOffset, baseOffset: baseOffset, baseID: baseID)
        }

        /// The zlib stream at `offset`, inflated to exactly `size` bytes.
        func inflate(at offset: Int64, size: Int) -> Data? {
            // Deflate adds at most 5 bytes per 16 KiB block plus a header and
            // a checksum: the stream fits in this window.
            let window = Int64(size) + Int64(size / 1024) * 5 + 1024
            let count = Int(min(window, packSize - Int64(hashLength) - offset))
            guard count > 2, let compressed = GitCommitTime.pread(packFile, at: offset, count: count),
                  let data = GitCommitTime.inflate(compressed, limit: size), data.count == size else { return nil }
            return data
        }
    }

    // MARK: Parsing

    /// Whether a commit's content hashes to `id`: SHA-1 for a 20-byte id,
    /// SHA-256 for a 32-byte one, over `commit <size>` NUL and the content.
    static func hashes(_ content: Data, to id: [UInt8]) -> Bool {
        let object = Data("commit \(content.count)\u{0}".utf8) + content
        switch id.count {
        case 20: return Array(Insecure.SHA1.hash(data: object)) == id
        case 32: return Array(SHA256.hash(data: object)) == id
        default: return false
        }
    }

    /// The time of a commit's `committer` line (seconds since 1970).
    static func committerTime(ofCommit data: Data) -> Int64? {
        guard data.starts(with: Data("tree ".utf8)) else { return nil }
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0a) ?? data.endIndex
            if end == start { return nil }   // the header ended without a committer
            let line = data[start..<end]
            if line.starts(with: Data("committer ".utf8)) {
                guard let close = line.lastIndex(of: UInt8(ascii: ">")) else { return nil }
                let fields = String(decoding: line[(close + 1)...], as: UTF8.self).split(separator: " ")
                guard fields.count == 2, fields[0].count <= 18, fields[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                      let time = Int64(fields[0]) else { return nil }
                return time
            }
            start = end + 1
        }
        return nil
    }

    /// Git's delta: source size, result size, then copy and insert
    /// instructions, each checked against the base and the delta.
    static func applyDelta(_ delta: Data, to base: Data) -> Data? {
        let bytes = [UInt8](delta)
        var index = 0
        func size() -> Int? {
            var value = 0, shift = 0
            while true {
                guard index < bytes.count, shift <= 28 else { return nil }
                let byte = bytes[index]
                index += 1
                value |= Int(byte & 0x7f) << shift
                shift += 7
                if byte & 0x80 == 0 { return value }
            }
        }
        guard let sourceSize = size(), sourceSize == base.count, let resultSize = size(),
              resultSize <= maximumObjectBytes else { return nil }
        let source = [UInt8](base)
        var result: [UInt8] = []
        result.reserveCapacity(resultSize)
        while index < bytes.count {
            let op = bytes[index]
            index += 1
            if op & 0x80 != 0 {
                var offset = 0, length = 0
                for bit in 0..<4 where op & (1 << bit) != 0 {
                    guard index < bytes.count else { return nil }
                    offset |= Int(bytes[index]) << (8 * bit)
                    index += 1
                }
                for bit in 0..<3 where op & (1 << (4 + bit)) != 0 {
                    guard index < bytes.count else { return nil }
                    length |= Int(bytes[index]) << (8 * bit)
                    index += 1
                }
                if length == 0 { length = 0x10000 }
                guard offset + length <= source.count, result.count + length <= resultSize else { return nil }
                result.append(contentsOf: source[offset..<(offset + length)])
            } else if op != 0 {
                let length = Int(op)
                guard index + length <= bytes.count, result.count + length <= resultSize else { return nil }
                result.append(contentsOf: bytes[index..<(index + length)])
                index += length
            } else {
                return nil
            }
        }
        return result.count == resultSize ? Data(result) : nil
    }

    /// A zlib stream (header, deflate data, checksum), inflated under
    /// `limit`. Trailing bytes after the stream are ignored.
    static func inflate(_ data: Data, limit: Int) -> Data? {
        guard data.count > 2 else { return nil }
        let cmf = data[data.startIndex], flg = data[data.startIndex + 1]
        guard cmf & 0x0f == 8, cmf >> 4 <= 7, (Int(cmf) << 8 | Int(flg)) % 31 == 0, flg & 0x20 == 0 else { return nil }
        return try? PeerUsageExchange.inflate(Data(data.dropFirst(2)), limit: limit)
    }

    /// Lowercase hex of 20 or 32 bytes.
    static func objectID(_ hex: String) -> [UInt8]? {
        let utf8 = Array(hex.utf8)
        guard utf8.count == 40 || utf8.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < utf8.count {
            guard let high = nibble(utf8[i]), let low = nibble(utf8[i + 1]) else { return nil }
            bytes.append(high << 4 | low)
            i += 2
        }
        return bytes
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Files

    static func openRegular(_ path: String) -> Int32? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { Darwin_close(descriptor); return nil }
        return descriptor
    }

    static func size(_ descriptor: Int32) -> Int64 {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? Int64(info.st_size) : -1
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Exactly `count` bytes at `offset`, or nil.
    static func pread(_ descriptor: Int32, at offset: Int64, count: Int) -> Data? {
        guard count >= 0, count <= maximumObjectBytes * 2, offset >= 0 else { return nil }
        if count == 0 { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let read = buffer.withUnsafeMutableBytes { raw in
                Darwin_pread(descriptor, raw.baseAddress! + done, count - done, off_t(offset + Int64(done)))
            }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { return nil }
            done += read
        }
        return Data(buffer)
    }

    /// A whole regular file of at most `maximumBytes`, not through a link.
    static func readFile(_ path: String, maximumBytes: Int) -> Data? {
        guard let descriptor = openRegular(path) else { return nil }
        defer { Darwin_close(descriptor) }
        let length = size(descriptor)
        guard length >= 0, length <= Int64(maximumBytes) else { return nil }
        return pread(descriptor, at: 0, count: Int(length))
    }

    static func uint32(_ data: Data, _ at: Int) -> UInt32 {
        let i = data.startIndex + at
        return UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
    }
}

@inline(__always) private func Darwin_close(_ descriptor: Int32) { _ = close(descriptor) }
@inline(__always) private func Darwin_pread(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
    pread(descriptor, buffer, count, offset)
}
