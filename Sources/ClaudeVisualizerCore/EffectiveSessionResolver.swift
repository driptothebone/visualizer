import Foundation

/// Pure resolver deciding which JSONL transcript represents a parent Claude
/// session when multiple JSONLs exist in the same project directory.
///
/// Background: a `~/.claude/sessions/<pid>.json` file may keep pointing at an
/// older `sessionId` while Claude rotates to a newer transcript in the same
/// CWD (session 14/29 history). The resolver picks the newest acceptable
/// transcript. Critically, it must NOT swap the parent's identity over to a
/// transcript owned by a different live process (a headless `claude -p`
/// subprocess registers its own `<pid>.json`); doing so would make the
/// parent vanish via the dedupe pass that prefers `isDirectMatch=true`
/// candidates.
public enum EffectiveSessionResolver {
    // T3 starts separate runs in the same directory. A more recent file
    // there is no evidence that a T3 run changed its session ID (#221).
    static let t3Entrypoint = "t3-code"

    public struct Candidate: Equatable {
        public let sessionId: String
        public let modDate: Date
        /// `nil` means the resolver could not extract `entrypoint` from the
        /// candidate's JSONL header (small file or buried past scan window).
        public let entrypoint: String?

        public init(sessionId: String, modDate: Date, entrypoint: String?) {
            self.sessionId = sessionId
            self.modDate = modDate
            self.entrypoint = entrypoint
        }
    }

    public struct Input {
        public let parentSessionId: String
        public let parentEntrypoint: String?
        public let parentModDate: Date?
        public let candidates: [Candidate]
        /// Set of sessionIds owned by *other* live, registered Claude
        /// processes (i.e. their `<pid>.json` exists and the PID is alive).
        /// Candidates in this set are sibling sessions, not transcript
        /// rotations — must not be absorbed.
        public let registeredOtherSessionIds: Set<String>
        public let now: Date

        public init(
            parentSessionId: String,
            parentEntrypoint: String?,
            parentModDate: Date?,
            candidates: [Candidate],
            registeredOtherSessionIds: Set<String>,
            now: Date = Date()
        ) {
            self.parentSessionId = parentSessionId
            self.parentEntrypoint = parentEntrypoint
            self.parentModDate = parentModDate
            self.candidates = candidates
            self.registeredOtherSessionIds = registeredOtherSessionIds
            self.now = now
        }
    }

    public enum Resolution: Equatable {
        case keepParent
        case swapTo(sessionId: String)
    }

    public static func resolve(_ input: Input) -> Resolution {
        // The session registration can omit the launcher even when the
        // registered transcript identifies it.
        guard input.parentEntrypoint != t3Entrypoint,
              !input.candidates.contains(where: { $0.sessionId == input.parentSessionId && $0.entrypoint == t3Entrypoint })
        else { return .keepParent }

        let baseCutoff = input.now.addingTimeInterval(-DomainTiming.SessionResolution.transcriptCandidateWindow)
        let effectiveCutoff = min(baseCutoff, input.parentModDate ?? baseCutoff)

        // Treat nil parent entrypoint the same as "cli" — historically the
        // nil-fallthrough at the old call site allowed any candidate to
        // hijack a parent whose session.json predated the entrypoint field.
        let parentLooksInteractive = (input.parentEntrypoint == "cli" || input.parentEntrypoint == nil)

        let filtered = input.candidates
            .filter { $0.modDate > effectiveCutoff }
            .filter { !input.registeredOtherSessionIds.contains($0.sessionId) }
            .filter { candidate in
                // A T3 run keeps its identity even after its process exits.
                if candidate.entrypoint == t3Entrypoint { return false }
                if parentLooksInteractive {
                    return candidate.entrypoint == "cli"
                }
                return true
            }
            .sorted { $0.modDate > $1.modDate }

        guard let newest = filtered.first,
              newest.sessionId != input.parentSessionId,
              newest.modDate > (input.parentModDate ?? .distantPast) else {
            return .keepParent
        }
        return .swapTo(sessionId: newest.sessionId)
    }
}
