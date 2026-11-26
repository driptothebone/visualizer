# Subscription limits and account readings

A capacity reading is the provider's account allowance: how much is used and when it resets. It is separate from session tokens, costs and wallet balances.

Limit and balance collection starts when visualizer launches. Closing the dashboard, hiding a provider, collapsing its section or having no live conversations does not stop configured quota or balance readers. Each source owns its cache/failure status; a failed optional source does not stop other readers. Successful Codex account reads poll at five minutes and failed/missing observations retry after thirty seconds; cached account/rollout windows expire after ten minutes or reset. GLM/Kimi and balance services keep their own attempt throttles and consent requirements. No model call is made to fill a missing limit.

## Where each reading comes from

| Provider | Source | Setup |
| --- | --- | --- |
| Claude | Local status-line snapshots and a bounded account-usage reader | Existing Claude setup; see [missing readings](USER_GUIDE.md#limits-and-missing-readings) |
| Codex / ChatGPT | Native read-only account reader across discovered standalone Codex, Hermes global/profile/rotation, profile-local Codex and OpenCode OAuth sign-ins; rollout readings supplement it | Existing valid sign-in |
| GLM Coding Plan | OpenCode's existing plan key, read-only quota request | Off until explicitly enabled; experimental undocumented endpoint |
| Kimi Code | OpenCode's existing plan key, read-only usage request | Off until explicitly enabled |

The GLM and Kimi readers do not create separate execution sessions. Activity remains attributed to the tool that ran it, such as OpenCode or Hermes.

**Credential boundary.** The GLM and Kimi readers each read only the plan key OpenCode already stores for that provider, only after you enable it, and send it only to that provider's fixed first-party endpoint from a bounded, isolated helper process. visualizer never logs, stores or exports that key. This boundary covers those two readers only; it does not extend to any other connector. Other account readers (Claude, DeepSeek, OpenRouter and Nous Portal) are described in [Provider setup](API-KEYS.md) and [Privacy](../PRIVACY.md).

## Codex app-server experiment

The experimental app-server connector is not available in this release. Its runtime settings are disabled, so no Codex child runs for this connector. Visualizer uses the native reader described above instead.

The previous experiment showed why starting the app-server is different from a native read: it can let Codex renew its own expired login and rewrite its own auth file. In that experiment, Codex's `auth.json` **was rewritten once** by Codex itself. Visualizer does not ask Codex to renew its login or write the file.

## Read the state

- **Fresh:** a usable recent provider reading.
- **Stale/out of date:** an older reading; do not treat it as current.
- **Disabled:** the optional reader is off.
- **Unavailable/refused/unsupported:** no usable reading, with a reason.

A provider may report only one window. A missing second window is not 0%. Two tools using the same proven subscription do not create two independent allowances. Distinct Codex accounts have separate labelled rows; duplicate stores are one account, not extra quota. A newer observed window supersedes an older window, and a failed request never refreshes its timestamp. Settings → Diagnostics shows safe source health; the local Tool folders panel shows paths separately.

## Source and tests

The connector contracts live in `Sources/ClaudeVisualizerCore/SubscriptionConnectorModels.swift`, `CodexAppServerProtocol.swift`, `BoundedStdioChild.swift`, `GLMQuotaRules.swift` and `KimiQuotaRules.swift`. App wiring lives in `Services/CodexAppServerConnector.swift` and `SubscriptionConnectorCoordinator.swift` under `visualizer/visualizer/ClaudeVisualizer/`.

Claude's account reader is in `ClaudeQuotaScanService.swift` and `ClaudeReadOnlyUsageProbe.swift`; it does not renew credentials itself. Connector regression tests use fixtures and bounded child-process tests. Real account checks require the user's approval; do not inspect or print credentials as a diagnostic.

See [Provider setup](API-KEYS.md), [`visualizer limits` and `visualizer balances`](CLI.md#read) and [Privacy](../PRIVACY.md).
