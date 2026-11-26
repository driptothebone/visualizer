import Foundation

/// Mutable offset state for newline-delimited files that are polled repeatedly.
public struct IncrementalLineReaderState: Equatable {
    public var byteOffset: Int
    public var trailingFragment: String
    public var trailingBytes: Data

    public init(
        byteOffset: Int = 0,
        trailingFragment: String = "",
        trailingBytes: Data = Data()
    ) {
        self.byteOffset = byteOffset
        self.trailingFragment = trailingFragment
        self.trailingBytes = trailingBytes
    }
}

/// Pure reduction helper for polling text files by byte offset.
public enum IncrementalLineReader {
    public struct ReadPlan: Equatable {
        public let offset: Int
        public let state: IncrementalLineReaderState
        public let didReset: Bool

        public init(offset: Int, state: IncrementalLineReaderState, didReset: Bool) {
            self.offset = offset
            self.state = state
            self.didReset = didReset
        }
    }

    public struct ReadResult: Equatable {
        public let lines: [String]
        public let state: IncrementalLineReaderState
        public let didReset: Bool

        public init(lines: [String], state: IncrementalLineReaderState, didReset: Bool) {
            self.lines = lines
            self.state = state
            self.didReset = didReset
        }
    }

    /// Determines where the next read should start, resetting state if a file shrank.
    public static func plan(fileSize: Int, previous: IncrementalLineReaderState) -> ReadPlan {
        if previous.byteOffset > fileSize {
            return ReadPlan(offset: 0, state: IncrementalLineReaderState(), didReset: true)
        }
        return ReadPlan(offset: previous.byteOffset, state: previous, didReset: false)
    }

    /// Splits newly read bytes into complete lines and next offset state.
    public static func reduce(
        newData: Data,
        readOffset: Int,
        previous: IncrementalLineReaderState,
        didReset: Bool = false
    ) -> ReadResult? {
        guard let chunk = IncrementalJSONLBuffer.split(
            newData: newData,
            trailingFragment: previous.trailingFragment,
            trailingBytes: previous.trailingBytes
        ) else {
            return nil
        }

        return ReadResult(
            lines: chunk.lines,
            state: IncrementalLineReaderState(
                byteOffset: readOffset + newData.count,
                trailingFragment: chunk.trailingFragment,
                trailingBytes: chunk.trailingBytes
            ),
            didReset: didReset
        )
    }
}
