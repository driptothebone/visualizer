import Foundation

/// Result of splitting newly read JSONL bytes into complete lines plus carryover.
public struct IncrementalJSONLBuffer: Equatable {
    /// Complete newline-delimited records ready to parse.
    public let lines: [String]
    /// Incomplete final record to prefix to the next byte chunk.
    public let trailingFragment: String
    /// Raw bytes deferred from the end of the chunk because they form an
    /// incomplete UTF-8 sequence. Must be prepended to the next read's data.
    public let trailingBytes: Data

    /// Creates a split result from complete lines and an optional trailing fragment.
    public init(
        lines: [String],
        trailingFragment: String,
        trailingBytes: Data = Data()
    ) {
        self.lines = lines
        self.trailingFragment = trailingFragment
        self.trailingBytes = trailingBytes
    }

    /// Splits a newly read byte chunk without losing partially written records.
    ///
    /// - Parameters:
    ///   - newData: Raw bytes read since the previous parser offset.
    ///   - existingFragment: Prior incomplete line, if any.
    ///   - existingBytes: Raw UTF-8 bytes deferred from the previous call
    ///     (incomplete multi-byte sequence at the prior end of file).
    /// - Returns: Complete JSONL records, the next trailing string fragment,
    ///   and any incomplete UTF-8 bytes to defer to the next call. The result
    ///   is non-nil as long as we can decode anything at all; even when the
    ///   tail is a partial multi-byte character we just save those bytes for
    ///   next time instead of stalling the entire file.
    ///
    /// If the combined text ends with a newline, the trailing fragment is empty.
    /// If it does not, the final component is withheld until more bytes arrive.
    public static func split(
        newData: Data,
        trailingFragment existingFragment: String,
        trailingBytes existingBytes: Data = Data()
    ) -> IncrementalJSONLBuffer? {
        var combinedBytes = existingBytes
        combinedBytes.append(newData)

        // Peel off any incomplete UTF-8 sequence from the end so the rest
        // decodes cleanly. UTF-8 scalars are at most 4 bytes, so we never
        // need to peel more than 3.
        let (decodedSuffix, nextTrailingBytes) = decodeUTF8Prefix(combinedBytes)
        let combined = existingFragment + decodedSuffix

        guard !combined.isEmpty else {
            return IncrementalJSONLBuffer(
                lines: [],
                trailingFragment: "",
                trailingBytes: nextTrailingBytes
            )
        }

        var pieces = combined.components(separatedBy: "\n")
        let nextTrailingFragment: String

        if combined.hasSuffix("\n") {
            pieces.removeLast()
            nextTrailingFragment = ""
        } else {
            nextTrailingFragment = pieces.removeLast()
        }

        return IncrementalJSONLBuffer(
            lines: pieces,
            trailingFragment: nextTrailingFragment,
            trailingBytes: nextTrailingBytes
        )
    }

    /// Returns the longest UTF-8-valid prefix of `bytes` plus the trailing
    /// incomplete sequence (0-3 bytes) deferred for the next call. When the
    /// bytes form a truly invalid sequence beyond max-4-byte UTF-8, we fall
    /// back to lossy decoding so the reader cannot stall forever.
    private static func decodeUTF8Prefix(_ bytes: Data) -> (String, Data) {
        guard !bytes.isEmpty else { return ("", Data()) }
        // Try peeling 0, 1, 2, 3 bytes off the end. The shortest peel that
        // yields a valid UTF-8 decode wins.
        let maxPeel = min(3, bytes.count)
        for peel in 0...maxPeel {
            let endIndex = bytes.count - peel
            let prefix = bytes.prefix(endIndex)
            if let text = String(data: prefix, encoding: .utf8) {
                let suffix = peel == 0 ? Data() : Data(bytes.suffix(peel))
                return (text, suffix)
            }
        }
        // No peel produced valid UTF-8 — the bytes themselves are malformed
        // (not just incomplete). Lossy-decode so we don't stall; the affected
        // line will likely fail JSON parse and get skipped by the caller.
        return (String(decoding: bytes, as: UTF8.self), Data())
    }
}
