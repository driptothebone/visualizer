import Foundation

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
/// reads is exactly the situation it was built for.
public enum JSONLChunkReader {
    public static let defaultChunkBytes = 4 * 1024 * 1024

    public static func forEachChunk(
        _ handle: FileHandle,
        chunkBytes: Int = defaultChunkBytes,
        _ body: (Data) -> Bool
    ) {
        let size = max(1, chunkBytes)
        while true {
            let readSomething: Bool = drainingPool {
                let data = handle.readData(ofLength: size)
                guard !data.isEmpty else { return false }
                return body(data)
            }
            if !readSomething { return }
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
