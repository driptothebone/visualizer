/// A local snapshot has two independent parts. Only session evidence enters
/// activity. Only the corresponding reader can supply an account state.
public enum ProviderDirectory {
    public enum Coverage: String, Sendable {
        case available, partial, unavailable
    }

    /// Exact recorded IDs only. Never split a route, consult a model name,
    /// or pass through a custom provider, even if it looks like a safe label.
    public enum Backend: String, Sendable {
        case anthropic, openai, google, deepseek, openrouter, nous, zai
        case openaiCodex = "openai-codex"
        case nousPortal = "nous-portal"
        case zaiCodingPlan = "zai-coding-plan"
        case kimiCoding = "kimi-coding"
        case kimiCodePlan = "kimi-code-plan-global"
        case unknown
    }

    public struct Observation: Hashable, Sendable {
        public let tool: SessionProvider
        public let backend: Backend

        public init(tool: SessionProvider, recordedBackend: String?) {
            self.tool = tool
            backend = recordedBackend.flatMap(Backend.init(rawValue:)) ?? .unknown
        }
    }

    public enum Feature: String, CaseIterable, Sendable {
        case claudeLimits, codexLimits, glmLimits, kimiLimits
        case nousPortal, deepSeekBalance, openRouterBalance
    }

    public enum Source: String, Sendable {
        case toolSignIn, codexRollout, openCodeKey, dedicatedHermesSignIn
        case savedAPIKey, savedManagementKey, none
    }

    /// Describes the last reader verdict, never a claim about a session's
    /// account. A saved key and a recorded limit do not establish a login.
    public enum State: String, Sendable {
        case unknown, unsupported, disabled, missing, unavailable
        case stored, signedIn, signedOut, expired, authenticationRequired
        case observed, stale

        public static func claude(_ health: ClaudeQuotaReadHealth?) -> Self {
            guard let health else { return .unknown }
            switch health.failureCode {
            case nil: return .observed
            case .absent: return .missing
            case .expired: return .expired
            case .http401: return .authenticationRequired
            default: return .unavailable
            }
        }

        public static func codex(_ accounts: [HermesCodexQuotaReader.AccountResult]) -> Self {
            // Several independent tool homes can be present. A single failure
            // cannot speak for them all, and failures can retain old readings.
            let states = Set(accounts.map { account -> Self in
                switch account.failure {
                case nil: return account.observation == nil ? .unknown : .observed
                case .signInRequired: return .authenticationRequired
                case .ambiguousAccount: return .unknown
                default: return .unavailable
                }
            })
            guard states.count == 1, let state = states.first else { return .unknown }
            return state
        }

        public static func openCode(_ toggles: SubscriptionConnectorToggles?,
                                    receipt: SubscriptionConnectorState?) -> Self {
            guard let toggles else { return .unknown }
            guard toggles.connectorEnabled && toggles.disclosureAccepted else { return .disabled }
            switch receipt {
            case .fresh, .partial: return .observed
            case .stale: return .stale
            case .authenticationRequired: return .authenticationRequired
            case .unsupported: return .unsupported
            case .failed, .unavailable: return .unavailable
            case .disabled, .starting, nil: return .unknown
            }
        }
    }

    public static func macAccounts(claude: State, codex: State, glm: State, kimi: State,
                                   nous: State, deepSeek: State, openRouter: State) -> [ProviderAccountRow] {
        [
            .init(.claudeLimits, .toolSignIn, claude),
            .init(.codexLimits, .toolSignIn, codex),
            .init(.glmLimits, .openCodeKey, glm),
            .init(.kimiLimits, .openCodeKey, kimi),
            .init(.nousPortal, .dedicatedHermesSignIn, nous),
            .init(.deepSeekBalance, .savedAPIKey, deepSeek),
            .init(.openRouterBalance, .savedManagementKey, openRouter)
        ]
    }

    public static func linuxAccounts(hasCodexLimits: Bool) -> [ProviderAccountRow] {
        Feature.allCases.map { feature in
            if feature == .codexLimits {
                return .init(feature, .codexRollout, hasCodexLimits ? .observed : .unknown)
            }
            return .init(feature, .none, .unsupported)
        }
    }
}
