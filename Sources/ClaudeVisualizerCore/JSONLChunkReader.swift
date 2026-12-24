import Foundation

/// The parser owns the counters and its truncation policy. All three live
/// readers keep the same cursor and unfinished UTF-8 record between polls.
protocol IncrementalJSONLState: AnyObject {
    var byteOffset: Int { get set }
    var trailingFragment: String { get set }
    var trailingBytes: Data { get set }
    func reset()
}

/// Reads a JSONL file from the handle's current position to end of file in
/// BOUNDED chunks (F-111, s126).
///
/// The parsers used to call `readDataToEndOfFile()`. A whole-file parse of a
/// large transcript (Codex rollouts reach 80+ MB, Claude transcripts 100+ MB)
/// then held the raw bytes, their combined copy, the decoded string, the joined
/// string and every split line at once — about five copies of the file — and
/// the enclosing autorelease pool kept the bridged temporaries alive until the
/// whole parse ended. That was the ~560-660 MiB launch peak: the bootstrap
/// parses every transcript of the last two weeks from byte 0. Chunked, the
/// transient cost is a few multiples of `chunkBytes` regardless of file size.
///
/// `body` returns false to stop (the old single read's early `return`), so a
/// chunk that cannot be consumed never lets the file handle run ahead of the
/// saved byte offset.
///
/// Callers keep their existing per-read logic inside `body` unchanged:
/// `IncrementalJSONLBuffer.split` already carries a partial line (and a partial
/// UTF-8 sequence) from one read to the next, so splitting one file into many
/// reads is exactly the situation it was built for. The live readers and
/// ledger can instead feed bytes directly to their JSON decoders.
public enum JSONLChunkReader {
    public static let defaultChunkBytes = 4 * 1024 * 1024

    public static func forEachChunk(
        _ handle: FileHandle,
        chunkBytes: Int = defaultChunkBytes,
        maximumBytes: Int = .max,
        isCancelled: () -> Bool = { false },
        _ body: (Data) -> Bool
    ) {
        let size = max(1, chunkBytes)
        var remaining = maximumBytes
        while remaining > 0, !isCancelled() {
            let readSomething: Bool = drainingPool {
                guard let data = try? handle.read(upToCount: min(remaining, size)), !data.isEmpty else { return false }
                remaining -= data.count
                return body(data)
            }
            if !readSomething { return }
        }
    }

    /// A failed stat or seek leaves the cursor alone. Only a real truncation
    /// resets a parser. Stop at the size sampled for this poll even if the
    /// writer keeps appending. On cancellation resume at the next chunk.
    static func forEachObject(at path: String, state: IncrementalJSONLState,
                              isCancelled: () -> Bool, _ body: ([String: Any]) -> Void) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else { return }
        if state.byteOffset > size { state.reset() }
        guard state.byteOffset >= 0, state.byteOffset < size,
              let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: UInt64(state.byteOffset)) } catch { return }
        var pending = Data(state.trailingFragment.utf8)
        pending.append(state.trailingBytes)
        forEachChunk(handle, maximumBytes: size - state.byteOffset, isCancelled: isCancelled) { data in
            forEachLine(in: data, pending: &pending) { line in
                guard !line.isEmpty else { return }
                // Avoid converting every image and tool output to String and
                // back just to trim whitespace. Preserve the earlier recovery
                // for malformed UTF-8 and non-JSON whitespace on bad records.
                if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    body(object)
                } else {
                    let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    if !text.isEmpty, let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                        body(object)
                    }
                }
            }
            state.byteOffset += data.count
            return true
        }
        (state.trailingFragment, state.trailingBytes) = IncrementalJSONLBuffer.decodeUTF8Prefix(pending)
    }

    /// LF is a single byte and cannot appear inside a UTF-8 scalar. Pass
    /// complete records straight to the JSON decoder. Only an unfinished
    /// record needs a copy, even when it spans many chunks.
    static func forEachLine(in chunk: Data, pending: inout Data, _ body: (Data) -> Void) {
        chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var start = 0
            while start < raw.count, let lf = memchr(base + start, 0x0a, raw.count - start) {
                let end = base.distance(to: UnsafeRawPointer(lf))
                let line = chunk[(chunk.startIndex + start)..<(chunk.startIndex + end)]
                if pending.isEmpty {
                    body(line)
                } else {
                    pending.append(line)
                    body(pending)
                    pending = Data()
                }
                start = end + 1
            }
            if start < raw.count { pending.append(chunk[(chunk.startIndex + start)...]) }
        }
    }

    private static func drainingPool<T>(_ work: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: work)
        #else
        return work()
        #endif
    }
}
