import ClaudeVisualizerCore
import Foundation

// F-124 (s129) — OpenRouter account balance (management key in the login
// keychain, through CachedSecretStore) and per-key spend for the Hermes
// profiles that route through OpenRouter (their own keys, read from each
// profile's `.env`). No key ever reaches a log, the disk, state.json, the
// peer, the web dashboard or the read-only API — only the account BALANCE
// is exported, like DeepSeek's.

private func s129orExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private let s129orRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func s129orSource(_ relative: String) -> String {
    guard let text = try? sourceText(contentsOf: s129orRoot.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private func s129orBody(_ source: String, from start: String, to end: String) -> String {
    source.components(separatedBy: start).dropFirst().first?
        .components(separatedBy: end).first ?? ""
}

func runS129OpenRouterTests() {
    testS129OpenRouterKeyResponseDecodes()
    testS129OpenRouterBalanceIsCreditsMinusUsage()
    testS129OpenRouterRefreshIsThrottled()
    testS129HermesDotenvKeyReading()
    testS129PeerOpenRouterBalanceIsDisplayOnly()
    testS129ManagementKeyGoesThroughTheCachedStore()
    testS129NoOpenRouterKeyLeavesTheProcess()
    testS129OpenRouterRowSitsWithTheAPIAccounts()
}

private let s129orNow = Date(timeIntervalSince1970: 1_790_000_000)

private func testS129OpenRouterKeyResponseDecodes() {
    // The documented example (openrouter.ai/docs, GET /api/v1/key), plus the
    // extra fields the schema lists. `label` is a masked copy of the key.
    let documented = """
    {"data":{"label":"sk-or-v1-au7...890","limit":100,"limit_remaining":74.5,"limit_reset":"monthly",
     "include_byok_in_limit":false,"usage":25.5,"usage_daily":1.25,"usage_weekly":7.5,"usage_monthly":25.5,
     "byok_usage":0,"byok_usage_daily":0,"byok_usage_weekly":0,"byok_usage_monthly":0,"is_free_tier":false,
     "free_model_daily_requests":{"used":0,"limit":50,"remaining":50}}}
    """
    guard let usage = try? OpenRouterAccountParser.parseKey(Data(documented.utf8), observedAt: s129orNow) else {
        s129orExpect(false, "the documented /api/v1/key response decodes")
        return
    }
    s129orExpect(usage.usageDaily == Decimal(string: "1.25") && usage.usageWeekly == Decimal(string: "7.5")
                    && usage.usageMonthly == Decimal(string: "25.5") && usage.usageTotal == Decimal(string: "25.5"),
                 "today/week/month/total spend decode as exact decimals")
    s129orExpect(usage.limit == 100 && usage.limitRemaining == Decimal(string: "74.5") && usage.limitReset == "monthly",
                 "a key's limit, remaining and reset period decode")
    s129orExpect(usage.observedAt == s129orNow, "the reading is stamped when it was taken")

    let unlimited = """
    {"data":{"label":"x","limit":null,"limit_remaining":null,"limit_reset":null,
     "usage":0,"usage_daily":0,"usage_weekly":0,"usage_monthly":0}}
    """
    let open = try? OpenRouterAccountParser.parseKey(Data(unlimited.utf8), observedAt: s129orNow)
    s129orExpect(open != nil && open?.limit == nil && open?.limitRemaining == nil && open?.limitReset == nil,
                 "a key with no limit decodes with nil limit fields")

    let overspent = """
    {"data":{"limit":10,"limit_remaining":-0.4,"limit_reset":"Weekly!",
     "usage":10.4,"usage_daily":10.4,"usage_weekly":10.4,"usage_monthly":10.4}}
    """
    let over = try? OpenRouterAccountParser.parseKey(Data(overspent.utf8), observedAt: s129orNow)
    s129orExpect(over?.limitRemaining == Decimal(string: "-0.4"), "a slightly overspent key keeps its negative remainder")
    s129orExpect(over != nil && over?.limitReset == nil, "an unexpected reset label is dropped, not displayed")

    for (bad, why) in [
        ("{\"data\":{\"usage\":1}}", "missing period fields"),
        ("{\"data\":{\"usage\":-1,\"usage_daily\":0,\"usage_weekly\":0,\"usage_monthly\":0}}", "negative spend"),
        ("{\"data\":{\"usage\":\"1\",\"usage_daily\":0,\"usage_weekly\":0,\"usage_monthly\":0}}", "a string amount"),
        ("{\"data\":{\"usage\":1e12,\"usage_daily\":0,\"usage_weekly\":0,\"usage_monthly\":0}}", "an absurd amount"),
        ("{\"error\":{\"code\":401,\"message\":\"No auth credentials found\"}}", "an error body"),
        ("not json", "garbage"),
    ] {
        s129orExpect((try? OpenRouterAccountParser.parseKey(Data(bad.utf8), observedAt: s129orNow)) == nil,
                     "a malformed key response is refused (\(why))")
    }

    let core = s129orSource("Sources/ClaudeVisualizerCore/OpenRouterAccount.swift")
    s129orExpect(!core.contains("case label"), "the masked key in `data.label` is never decoded")
}

private func testS129OpenRouterBalanceIsCreditsMinusUsage() {
    let documented = #"{"data":{"total_credits":100.5,"total_usage":25.75}}"#
    let credits = try? OpenRouterAccountParser.parseCredits(Data(documented.utf8), observedAt: s129orNow)
    s129orExpect(credits?.balance == Decimal(string: "74.75"), "balance = total_credits − total_usage, exactly")
    s129orExpect(credits?.totalCredits == Decimal(string: "100.5") && credits?.totalUsage == Decimal(string: "25.75"),
                 "the two totals it came from are kept for the Settings tooltip")

    let overdrawn = #"{"data":{"total_credits":10,"total_usage":10.2}}"#
    s129orExpect((try? OpenRouterAccountParser.parseCredits(Data(overdrawn.utf8), observedAt: s129orNow))?.balance
                    == Decimal(string: "-0.2"),
                 "usage slightly past the credits reads as a small negative balance, not an error")
    s129orExpect((try? OpenRouterAccountParser.parseCredits(Data(#"{"data":{"total_credits":5}}"#.utf8), observedAt: s129orNow)) == nil,
                 "a credits response missing total_usage is refused")
    s129orExpect((try? OpenRouterAccountParser.parseCredits(Data(#"{"data":{"total_credits":-5,"total_usage":0}}"#.utf8), observedAt: s129orNow)) == nil,
                 "negative credits are refused")

    let service = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/OpenRouterAccountService.swift")
    s129orExpect(service.contains("catch FetchError.http(let status, _) where status == 403")
                    && service.contains("throw FetchError.notManagementKey"),
                 "a 403 from /credits says the pasted key is not a management key")
    s129orExpect(service.contains("URL(string: \"https://openrouter.ai/api/v1/key\")")
                    && service.contains("URL(string: \"https://openrouter.ai/api/v1/credits\")")
                    && service.contains("url.host == \"openrouter.ai\""),
                 "both reads go to fixed https://openrouter.ai endpoints only")
    s129orExpect(service.contains("NoRedirectDelegate.shared") && service.contains("URLSessionConfiguration.ephemeral")
                    && service.contains("responseLimit"),
                 "no redirects (the bearer key cannot be bounced elsewhere), no cookie/cache store, bounded body")
}

private func testS129OpenRouterRefreshIsThrottled() {
    let rule = OpenRouterRefreshRules.self
    let now = s129orNow
    s129orExpect(rule.staleAfter == 15 * 60 && rule.staleAfter == DeepSeekBalanceRefreshRules.staleAfter,
                 "OpenRouter reads on the DeepSeek wallet's 15-minute cadence")
    s129orExpect(rule.shouldRefreshAutomatically(credentialStored: true, isRefreshing: false, lastAttemptAt: nil, now: now),
                 "a key with no attempt yet is read")
    s129orExpect(!rule.shouldRefreshAutomatically(credentialStored: false, isRefreshing: false, lastAttemptAt: nil, now: now),
                 "no key, no read")
    s129orExpect(!rule.shouldRefreshAutomatically(credentialStored: true, isRefreshing: true, lastAttemptAt: nil, now: now),
                 "never a second read while one is in flight")
    s129orExpect(!rule.shouldRefreshAutomatically(credentialStored: true, isRefreshing: false,
                                                  lastAttemptAt: now.addingTimeInterval(-(15 * 60 - 1)), now: now),
                 "a failed read is not retried for 15 minutes (attempt-throttled, not success-throttled)")
    s129orExpect(rule.shouldRefreshAutomatically(credentialStored: true, isRefreshing: false,
                                                 lastAttemptAt: now.addingTimeInterval(-15 * 60), now: now),
                 "at 15 minutes it reads again")

    let service = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/OpenRouterAccountService.swift")
    let stale = s129orBody(service, from: "func refreshIfStale(now: Date = Date()) {", to: "private func invalidateInFlightRead()")
    s129orExpect(stale.components(separatedBy: "OpenRouterRefreshRules.shouldRefreshAutomatically(").count - 1 == 2
                    && stale.contains("lastAttemptAt: lastAttemptAt") && stale.contains("lastAttemptAt: keysLastAttemptAt"),
                 "the balance and the per-key spend each go through the tested throttle, on their own attempt clocks")
    let refreshKeys = s129orBody(service, from: "func refreshKeys() {", to: "Task {")
    s129orExpect(refreshKeys.contains("keysLastAttemptAt = Date()"), "a per-key read stamps its attempt before it runs")
    let refresh = s129orBody(service, from: "    func refresh() {", to: "isRefreshing = true")
    s129orExpect(refresh.contains("lastAttemptAt = Date()"), "a balance read stamps its attempt before it runs")
    s129orExpect(service.contains("guard readGeneration == generation else { return }")
                    && service.components(separatedBy: "invalidateInFlightRead()").count - 1 >= 3,
                 "saving/removing the management key drops an in-flight read of the old key")
}

private func testS129HermesDotenvKeyReading() {
    let name = HermesOpenRouterKeys.variableName
    s129orExpect(name == "OPENROUTER_API_KEY", "Hermes' own variable name")
    let env = """
    # OPENROUTER_API_KEY=sk-or-v1-commented-out-000
    OTHER_SECRET=do-not-read-me-0000
    OPENROUTER_API_KEY=sk-or-v1-first-aaaaaaaa
    export OPENROUTER_API_KEY = "sk-or-v1-second-bbbbbbbb"
    """
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: env) == "sk-or-v1-second-bbbbbbbb",
                 "the last assignment wins; `export`, spaces and double quotes are handled; comments ignored")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY='sk-or-v1-single-cc' # note\n")
                    == "sk-or-v1-single-cc", "single quotes")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY=sk-or-v1-plain-dddd # note\n")
                    == "sk-or-v1-plain-dddd", "an unquoted value's trailing comment is dropped")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY_OLD=sk-or-v1-other-eeee\n") == nil,
                 "a different variable with the same prefix is not the key")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY=\n") == nil,
                 "an empty value is no key")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY=\"sk-or-v1 has space\"\n") == nil,
                 "a value that cannot be a key is refused")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY=sk-or-v1-good-ffff\nOPENROUTER_API_KEY=\n") == nil,
                 "a later empty assignment clears the key, as in python-dotenv")
    s129orExpect(HermesOpenRouterKeys.envValue(named: name, in: "OPENROUTER_API_KEY=\"sk-or-v1-unterminated\n") == nil,
                 "an unterminated quote is refused")

    let grouped = HermesOpenRouterKeys.groupedByKey([
        (profile: "p01", key: "k-one-11111111"),
        (profile: "c001", key: "k-two-22222222"),
        (profile: "a01", key: "k-one-11111111"),
    ])
    s129orExpect(grouped.map(\.profiles) == [["a01", "p01"], ["c001"]],
                 "two profiles sharing one key are read once and shown together")
    s129orExpect(HermesOpenRouterKeys.displayName(forProfile: "p01") == "P01", "profile names read like the roster")

    // The app reads the key from the Hermes .env in exactly one place.
    let appRoot = s129orRoot.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer")
    let files = (FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
    for file in files where file.lastPathComponent != "OpenRouterAccountService.swift" {
        let text = (try? sourceText(contentsOf: file, encoding: .utf8)) ?? ""
        s129orExpect(!text.contains("envValue(named:") && !text.contains("OPENROUTER_API_KEY")
                        && !text.contains("HermesOpenRouterKeys.variableName"),
                     "\(file.lastPathComponent) must not read Hermes' OpenRouter keys")
    }
}

private func testS129PeerOpenRouterBalanceIsDisplayOnly() {
    let observed = "2026-09-25T08:40:00Z"
    let json = """
    {"schemaVersion":1,"sessions":[],
     "balances":{"openrouter":{"observedAt":"\(observed)","amounts":[{"currency":"USD","total":"12.4"}]},
                 "deepseek":{"observedAt":"\(observed)","amounts":[{"currency":"USD","total":"7.88"}]}}}
    """
    guard let state = try? PeerState.decode(Data(json.utf8)) else {
        s129orExpect(false, "a peer export carrying balances.openrouter decodes")
        return
    }
    let balance = PeerRules.openRouterBalance(from: state.balances?["openrouter"], peerFreshness: .live)
    s129orExpect(balance?.balance == Decimal(string: "12.4") && balance?.totalCredits == nil,
                 "a Mac with no management key shows the live other Mac's OpenRouter balance")
    s129orExpect(PeerRules.openRouterBalance(from: state.balances?["openrouter"], peerFreshness: .stale) == nil,
                 "a frozen peer's balance is never shown")
    s129orExpect(PeerRules.deepSeekBalance(from: state.balances?["deepseek"], peerFreshness: .live)?.balances.first?.total
                    == Decimal(string: "7.88"), "DeepSeek's peer balance is untouched beside it")
    let negative = PeerBalance(observedAt: s129orNow, amounts: [.init(currency: "USD", total: "-0.2")])
    s129orExpect(PeerRules.openRouterBalance(from: negative, peerFreshness: .live)?.balance == Decimal(string: "-0.2"),
                 "a slightly negative balance survives the trip")
    let euro = PeerBalance(observedAt: s129orNow, amounts: [.init(currency: "EUR", total: "3")])
    s129orExpect(PeerRules.openRouterBalance(from: euro, peerFreshness: .live) == nil,
                 "OpenRouter balances are USD; anything else is not shown as one")
}

private func testS129ManagementKeyGoesThroughTheCachedStore() {
    let service = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/OpenRouterAccountService.swift")
    let keychain = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/LoginKeychainSecretItem.swift")

    s129orExpect(service.contains("private let credentials: CachedSecretStore")
                    && service.contains("CachedSecretStore(backend: OpenRouterManagementKeyStore.item())"),
                 "the management key is held through the once-per-process CachedSecretStore")
    s129orExpect(service.contains("static let service = \"com.driptothebone.visualizer.openrouter\"")
                    && service.contains("static let account = \"management-key\""),
                 "one fixed keychain item of its own, separate from DeepSeek's")
    s129orExpect(!service.contains("SecItem") && !service.contains("kSec") && !service.contains("readSecret("),
                 "the OpenRouter service never touches the keychain directly")
    s129orExpect(keychain.contains("kSecAttrAccessibleWhenUnlockedThisDeviceOnly")
                    && !keychain.contains("kSecAttrSynchronizable") && !keychain.contains("kSecAttrAccessGroup")
                    && !keychain.contains("kSecUseDataProtectionKeychain as String: true"),
                 "this-device-only, never synced, login keychain (an ad-hoc build can reach it)")

    let presence = s129orBody(service, from: "private func refreshCredentialState() {", to: "\n    }\n")
    s129orExpect(presence.contains("credentials.isStored()") && !presence.contains("secret()"),
                 "creating the coordinator (any dashboard or Settings view) checks presence without reading the key")
    let refresh = s129orBody(service, from: "    func refresh() {", to: "isRefreshing = true")
    s129orExpect(refresh.contains("try credentials.secret()"), "a balance read takes the key from the cache")
    s129orExpect(service.components(separatedBy: "credentials.secret()").count - 1 == 1,
                 "the balance read is the only place the management key's value is requested")
    let save = s129orBody(service, from: "func save(managementKey: String) -> Bool {", to: "func deleteCredential()")
    s129orExpect(save.contains("try credentials.save(trimmed)") && save.contains("refresh()"),
                 "saving caches the written key and reads the balance immediately (no read-back prompt)")

    // The same cache behaviour the DeepSeek key relies on, with the OpenRouter
    // item's own backend shape: presence never reads, one data read, a save
    // is served from memory.
    final class Backend: SecretItemBackend, @unchecked Sendable {
        var stored: String? = "mgmt-key-test-0000"
        var reads = 0
        func itemExists() throws -> Bool { stored != nil }
        func readSecret() throws -> String? { reads += 1; return stored }
        func writeSecret(_ value: String) throws { stored = value }
        func deleteSecret() throws { stored = nil }
    }
    let backend = Backend()
    let store = CachedSecretStore(backend: backend)
    _ = try? store.isStored()
    for _ in 0..<8 { _ = try? store.secret() }
    s129orExpect(backend.reads == 1, "eight 15-minute balance reads cost one keychain data read")
    try? store.save("mgmt-key-new-1111")
    s129orExpect((try? store.secret()) == "mgmt-key-new-1111" && backend.reads == 1,
                 "a freshly pasted key is used without reading it back")
}

private func testS129NoOpenRouterKeyLeavesTheProcess() {
    let service = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/OpenRouterAccountService.swift")
    for forbidden in ["print(", "NSLog", "os_log", "Logger(", "debugPrint", "dump(", "UserDefaults",
                      "write(to", "FileHandle(forWriting", "SecureAtomicFileWriter", "createFile("] {
        s129orExpect(!service.contains(forbidden),
                     "the OpenRouter service never logs or persists anything (\(forbidden))")
    }
    // Keys stay local variables: the only stored properties are the non-secret
    // results.
    let storedKeyProperty = service.range(
        of: #"(?m)^    (private\(set\) |private |static )*(var|let) [A-Za-z]*([Kk]ey|[Ss]ecret|[Tt]oken)[A-Za-z]*: String"#,
        options: .regularExpression
    )
    s129orExpect(storedKeyProperty == nil, "no property holds a key or token as a String")
    let spend = s129orBody(service, from: "struct KeySpendResult: Sendable {", to: "}")
    s129orExpect(!spend.contains("key:") && !spend.contains("let key"), "per-key results carry spend, never the key")
    s129orExpect(service.contains("request.setValue(\"Bearer \\(bearer)\", forHTTPHeaderField: \"Authorization\")"),
                 "the key goes into the Authorization header and nowhere else")

    // Export: only the balance, from the static last LOCAL reading.
    let exporter = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    let balances = s129orBody(exporter, from: "private func balancesExport(", to: "private func rateLimitsExport(")
    s129orExpect(balances.contains("result[\"openrouter\"]") && balances.contains("decimalText(openRouter.balance)"),
                 "state.json carries balances.openrouter as one USD amount")
    s129orExpect(!balances.contains("keySpends") && !balances.contains("usage") && !balances.contains("Key"),
                 "no key and no per-key spend is exported")
    s129orExpect(!exporter.contains("OpenRouterAccountCoordinator"), "the exporter never reaches the coordinator")
    let scanner = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    s129orExpect(scanner.contains("openRouterBalance: OpenRouterAccountCoordinator.latestLocalCredits")
                    && !scanner.contains("OpenRouterAccountCoordinator.shared"),
                 "exporting reads the static local reading — it never creates the coordinator or reads the keychain")
    s129orExpect(!scanner.contains("peerOpenRouterBalance") && !scanner.contains("PeerRules.openRouterBalance"),
                 "a balance adopted from the other Mac is never re-exported")

    // No other outward surface mentions OpenRouter keys or spend.
    for path in ["Sources/ClaudeVisualizerCore/ReadOnlyQueryService.swift",
                 "Sources/ClaudeVisualizerCore/PeerStateHTTPServer.swift",
                 "visualizer/visualizer/ClaudeVisualizer/Services/BlobWorldHTTPServer.swift",
                 "dashboard/server.py"] {
        let text = s129orSource(path)
        s129orExpect(!text.contains("OpenRouterAccount") && !text.contains("OPENROUTER_API_KEY")
                        && !text.contains("keySpends"),
                     "\(path) carries no OpenRouter key or per-key spend")
    }
}

private func testS129OpenRouterRowSitsWithTheAPIAccounts() {
    let detail = s129orSource("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
    // s131 (owner): the API accounts share one "API balances" disclosure,
    // and that one group is what both layouts place.
    let group = s129orBody(detail, from: "private var apiBalancesGroup: some View {", to: "/// Subscriptions (a plan with limit windows)")
    s129orExpect(group.contains("openRouterAccountRow"), "the OpenRouter row sits in the API balances group")
    let limitsBlock = s129orBody(detail, from: "private func limitsBlock(", to: "private func limitsBlockSummary(")
    s129orExpect(limitsBlock.contains("apiBalancesGroup"), "limits-first: OpenRouter sits with the accounts")
    let otherPlans = s129orBody(detail, from: "private var connectorLimitsSection: some View {", to: "private func connectorObservations(")
    s129orExpect(otherPlans.contains("apiBalancesGroup"), "by-provider: OpenRouter sits under Other plans beside DeepSeek")

    let row = s129orBody(detail, from: "private var openRouterAccountRow: some View {", to: "private func openRouterKeyLine(")
    s129orExpect(row.contains("Text(\"OpenRouter\")") && row.contains("Text(\"API balance\")")
                    && row.contains("read \\(balance.observedAt"),
                 "the row reads like DeepSeek's: account name, then API balance … amount · read HH:MM")
    let refresh = s129orSource("visualizer/visualizer/ClaudeVisualizer/Services/QuotaCoordinator.swift")
    s129orExpect(!group.contains("openRouter.refreshIfStale()") && refresh.contains("OpenRouterAccountCoordinator.shared.refreshIfStale()"),
                 "the balance refreshes from the app-owned coordinator, independent of the group")
    s129orExpect(!row.contains("ProgressView") && !row.contains("rateLimitColor") && !row.contains("usageSeverity")
                    && !row.contains(".green") && !row.contains(".red") && !row.contains(".orange"),
                 "no bar and no status color: a prepaid balance has no ceiling")
    s129orExpect(detail.contains("openRouterKeyIsStoredHere ? openRouter.credits : peerOpenRouterBalance"),
                 "this Mac's own balance wins whenever it holds a management key")

    // #65: the key controls moved to Settings › Providers › OpenRouter.
    let settings = s129orSource("visualizer/visualizer/ClaudeVisualizer/Views/ProviderSettingsView.swift")
    s129orExpect(settings.contains("placeholder: \"OpenRouter management key\"")
                    && settings.contains("SecureField(") && settings.contains("text: $keyDraft)")
                    && settings.contains("actions.saveKey = { openRouter.save(managementKey: $0) }"),
                 "Settings › Providers › OpenRouter has a secure field to paste the management key")
    s129orExpect(settings.contains("if actions.saveKey(keyDraft) { keyDraft = \"\" }"), "the field is cleared once the key is saved")
}
