# Keep the price list accurate

visualizer uses a built-in price list for Claude and OpenAI estimates and for supported API-price equivalents (Z.ai GLM, Kimi, DeepSeek, xAI Grok and local Qwen models). Hermes and OpenCode can supply their own cost estimates. A local model without a known API equivalent remains unpriced.

## For users

Open **Settings → Diagnostics → Price list checks**. A flag means a model is missing an exact entry or the comparison catalogue disagrees. It does not mean your provider charged the displayed amount.

The local check can use OpenCode's cached models.dev catalogue. Downloading that catalogue is a separate choice, limited to once every two weeks. Notifications are a separate control. These checks never change a price automatically.

## For contributors

1. Identify the model and billing route. Use `visualizer pricing` or user-provided model names; do not read credentials or make a paid model call.
2. Verify rates on the provider's official pricing page. Treat models.dev as a cross-check, not authority. Record the URL and date.
3. Update `Sources/ClaudeVisualizerCore/ModelPricingRegistry.swift` and its integer micro-USD copy in `PricingProvenance.swift` together. Keep specific matchers before broad ones.
4. Add an exact entry and pricing regression for the model. Preserve provider cache rules and any long-context thresholds/multipliers.
5. Update readable model names in `ModelDisplayName.swift` if needed.
6. Run `swift build` and `swift run --disable-sandbox RegressionTests`, then report the old/new rates and sources for review.

Do not turn a short promotion into a permanent list-price change. Do not guess a local-model identity from an ambiguous alias. API-equivalent entries for GLM, Kimi and DeepSeek need manual review too; the app's automatic health checks focus on Anthropic and OpenAI.

## How missing prices are filled

Analytics totals are **estimated from local session logs; your provider bill is authoritative**. A cost the source recorded always wins, including a recorded zero. When no amount was recorded, the current price list supplies an estimate at read time, using the rate that applied on the usage's own day when a price changed on a known date; stored usage, source revisions and imported history are never rewritten, so a newly added price can fill older gaps the next time history is published. Reports carry the price-list digest (`pricing.digest`) they used.

Every model stays its own series, including models with no price. A model that cannot be priced keeps its tokens and shows a named reason instead of an amount: missing model or route, ambiguous historical alias, no API equivalent, no verified rate, no billable token breakdown, or a request pricing tier that cannot be proven. Tool fees, priority tiers, regional premiums, discounts and provider billing adjustments are not reconstructed from token totals. A provider prefix in a model name does not prove which account paid; Nous Portal and OpenRouter routes keep their source-reported amounts and never borrow a direct-vendor price.

## 10 December 2026: GPT-5.6 Sol promotion end and four models

All rates checked on 10 December 2026 on the provider's official page; models.dev was used only as a cross-check and agreed wherever it lists the model. USD per million tokens.

### GPT-5.6 Sol and Daybreak Blue: a dated change

The [OpenAI pricing page](https://developers.openai.com/api/docs/pricing) said "GPT-5.6 Sol's promotional pricing is available until November 30, 2026" from at least 20 November 2026 until the morning (UTC) of 1 December 2026, when the Standard table switched to the list rates below. The archived copies of that page from 30 November and 1 December 2026 show the change; the current page and the [GPT-5.6 Sol model page](https://developers.openai.com/api/docs/models/gpt-5.6-sol) show the list rates. The [Daybreak Blue page](https://developers.openai.com/api/docs/models/gpt-daybreak-blue-latest) still maps `gpt-daybreak-blue-latest` to `gpt-5.6-sol`.

| `gpt-5.6-sol` and `gpt-daybreak-blue-latest` | Input | Cached input | Cache write (30 minutes) | Output |
| --- | ---: | ---: | ---: | ---: |
| Promotional, through 30 November 2026, ≤272,000 | 4 | 0.40 | 5 | 20 |
| Promotional, through 30 November 2026, >272,000 | 8 | 0.80 | 10 | 30 |
| List, from 1 December 2026, ≤272,000 | **5** | **0.50** | **6.25** | **30** |
| List, from 1 December 2026, >272,000 | **10** | **1.00** | **12.50** | **45** |

This is not an overwrite. Each price-list row may now carry a window of accounting-calendar days (`effectiveFromMs` / `effectiveUntilMs`, each the UTC midnight that stands for a day key; the end is exclusive). Usage is priced with the row whose window holds its own day in the app's accounting calendar, so 30 November keeps the promotional rate and 1 December gets the list rate, in every time zone setting. The promotional rows keep their identities (`openAI.gpt-5.6-sol.promotion-guaranteed-through-2026-11-21` and the Daybreak Blue snapshot identity) and now end on 1 December; the list rows are new identities starting that day. Undated lookups (live readouts, today's usage) use the list rate.

A model with dated rows is never priced by a broader matcher or a catch-all. When the day cannot be proven (no day, or a weekly total for the week of 30 November to 6 December that spans both rates) the usage stays unpriced with its tokens, as with any other unproven rate. Recorded amounts still win, and gateways (Nous Portal, OpenRouter) still never borrow a vendor price.

### Four models that were priced by the wrong entry or not at all

| Exact model | Input | Cache read | Cache write | Output | Context | Official source | Before |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- |
| `claude-mythos-5-2` | 8 | 0.20 | 10 (5 minutes); 16 (1 hour) | 40 | 1M | [Mythos 5.2 overview](https://platform.claude.com/docs/en/models/mythos-5-2/overview), [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing) | Mythos 5 rates (10 / 1.00 / 12.50 / 50) |
| `kimi-k3.1-pro` | 2.00 | 0.20 | 2.00 (5 minutes) | 10.00 | 1,048,576 | [Kimi pricing](https://platform.kimi.ai/docs/pricing/chat) | Kimi K3 rates (3 / 0.30 / 3 / 15) |
| `glm-5.4` | 1.40 | 0.26 | input rate | 4.40 | 1M | [Z.ai pricing](https://docs.z.ai/guides/overview/pricing) | unpriced |
| `glm-5.3-flashx` | 0.37 | 0.075 | input rate | 1.25 | 1M | [Z.ai pricing](https://docs.z.ai/guides/overview/pricing) | GLM-5.3-Flash rates |

Each is an exact identifier (optionally provider-namespaced, case-insensitive) placed before the broader matcher that used to catch it; lookalikes and unknown suffixes keep their old entries. Mythos 5.2's cache reads are 0.025× input, like Fable 5.2. Z.ai lists cache storage as limited-time free; cache writes are priced at the input rate, as for the other GLM entries. Kimi and GLM are API-price equivalents, as before.

### Estimates already stored when the price list changes

The app stores its own list-price estimate with the price list (pricing snapshot) it used, and it keeps that number. Claude Code and Codex add each new read to the day's stored estimate, so without a correction a day stored under an older list kept the older rate after an upgrade (for example 1 December Sol usage recorded by 1.5.38 at the promotional rate, or Mythos 5.2 at the Mythos 5 rate).

On the first writable open under a new price list, the app checks each estimate that this computer's own lanes stored under another list. Records from another computer (a copied ledger, the live link, another computer's backup) are never checked here and keep that computer's numbers, as live peers do. For each (price list, pricing lane, model, day) it compares the old row with the current row; if every priced field is the same, the fact is left exactly as stored. If the row changed, the app replays its own formula on the stored counts under the old row. If that reproduces the stored amount, the same usage is priced under the current row, which is what a fresh import writes. If it does not (a Codex day with a request above 272K tokens, whose long-context share is per request and not stored), the stored estimate is removed and the day shows the existing "context tier unknown" estimate (or its exact price when the day holds a single request), never a guessed split. Later reads never add onto a removed estimate. Source-reported amounts, including zero, are never changed, and counts never change. Each hour of a corrected day is checked the same way on its own counts: an hour whose stored estimate reproduces under the old row gets the current-row amount, and any other hour loses its estimate, so that part of the day shows under "Hour not recorded". Hours are never spread by weight. A record that cannot be resolved is left as stored and counted; it never stops the check. The check runs once per price list in one transaction; a read-only view shows what is stored until the next writable open. Importing a backup clears the check in the same transaction, so the next writable open checks the restored records. A dropped folder's history is re-planned from its files under the current list.

## 29 October 2026: GPT-6.1 Terra and unpriced models

Re-verified on 30 October 2026 against the official [OpenAI pricing table](https://developers.openai.com/api/docs/pricing), using both Short and Long (>272K input tokens) selections. The marketing pricing page was bot-blocked; the developer reference was reachable. USD per million tokens:

| Exact model / prompt | Input | Cached input | Output | Cache write (30 minutes) |
| --- | ---: | ---: | ---: | ---: |
| `gpt-6.1-terra`, ≤272,000 | 1 | 0.05 | 5 | 1.25 |
| `gpt-6.1-terra`, >272,000 | 2 | 0.10 | 7.50 | 2.50 |

The higher-tier 30-minute cache-write rate is explicitly published, not inferred. No model context limit is invented. Unknown
per-request size follows the existing explicitly labelled nominal-base-rate
projection convention; it is not an actual-charge estimate.

`codex-auto-review` and other unregistered OpenAI identifiers retain tokens and a
`rateMissing` reason, never a generic OpenAI price. Price-health checks include
`codex-*` identifiers. Daybreak Blue is **already priced** using its separate
dated GPT-5.6 Sol mapping below; it is not fallback-priced.

## 26 October 2026: Daybreak Blue alias

OpenAI's [Daybreak Blue model page](https://developers.openai.com/api/docs/models/gpt-daybreak-blue-latest)
identifies the deprecated `gpt-daybreak-blue-latest` alias with default snapshot `gpt-5.6-sol`.
The [snapshot model page](https://developers.openai.com/api/docs/models/gpt-5.6-sol) and
[pricing page](https://developers.openai.com/api/docs/pricing) establish its current USD/MTok rates:
input **4**, cached input **0.40**, scalar cache writes **5**, output **20**.
Prompts strictly above **272,000** tokens use input/cache rates times two and output times 1.5.
The snapshot's promotional price is guaranteed at least through **21 November 2026**, not scheduled to expire then.
(Update: the promotion ended on 30 November 2026; see 10 December 2026 above.)

The alias has its own dated, snapshot-specific provenance identity; it does not
rename source model IDs, relabel older snapshot identities or rewrite stored money.
Only the exact alias (optionally provider-namespaced, case-insensitive) earns this entry;
Red, an omitted `-latest`, prefixed lookalikes and unknown suffixes do not.
The advertised **1,050,000** model context is catalogue metadata, not proof of a
particular route's effective capacity. An observed/runtime-declared context limit
retains precedence, including a smaller window. No Hermes settings are changed.

## 15 October 2026 pricing corrections

Verified against [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing.md), the [Haiku 5.5 overview](https://platform.claude.com/docs/en/models/haiku-5-5/overview.md), and [OpenAI standard pricing](https://developers.openai.com/api/docs/pricing.md). USD per million tokens:

| Model | Input | Cache read | Cache write (5m) | Output |
| --- | ---: | ---: | ---: | ---: |
| Sonnet 5.5 | 2 | **0.10** (was 0.20) | 2.50 | 10 |
| Haiku 5.5, prompt ≤100,000 | 0.10 | 0.01 | 0.125 | 0.50 |
| Haiku 5.5, prompt >100,000 | 0.50 | 0.05 | 0.625 | 2.50 |
| GPT-5.6 Sol, **promotional** short tier | 4 | 0.40 | 5 | 20 |
| GPT-5.6 Sol, **promotional** >272,000 tier | 8 | 0.80 | 10 | 30 |

Sonnet 5.5's published 1-hour write rate remains **4**. Haiku 5.5's explicit 1-hour write rates are **0.20** up to 100,000 prompt tokens and **1** above that boundary. Both are available as optional registry metadata, with a tier-aware write-rate accessor. Existing scalar Claude cost and ledger write estimates use the **5-minute basis**; logs without TTL do not establish a 1-hour write. No TTL is invented or ledger schema migrated. Haiku 5.5's official context window is **1M**.

OpenAI cache-write rates added: GPT-6 Astra **12.50**, GPT-6 Sol **2.50**, GPT-6 Luna **0.125**, GPT-5.6 Terra **2.50**, GPT-5.6 Luna **0.25**. Their existing >272,000 prompt rules remain input/cache ×2, output ×1.5. GPT-6.1 Sol's **2.50** write rate is unchanged. Exact full GPT-5.4 and GPT-5.5 now carry the same >272,000 multipliers; mini/nano, unknown suffixes and arbitrary fallbacks do not acquire those tiers.

### Sol promotion is not an expiration schedule

Update, 10 December 2026: OpenAI then published an end date (30 November 2026). The promotional row now ends on that day and list rates apply from 1 December 2026; see the section at the top. The rest of this subsection is the record of 15 October 2026.

OpenAI guarantees GPT-5.6 Sol promotional pricing **at least through 21 November 2026**. This is not a known end date. Registry promotion metadata records that minimum guarantee; the provenance identity is `openAI.gpt-5.6-sol.promotion-guaranteed-through-2026-11-21`. `effectiveUntilMs` stays nil. There is no automatic reversion after that date: a future change requires a new verified source. Only the exact `gpt-5.6-sol` identifier (optionally provider-namespaced) receives this promotion; the previous `gpt-5.6-codex` and `gpt-5.6` alias mapping retains **5 / 0.50 / 30**, with no verified write rate. Historical snapshots with the old entry identity are not relabelled promotional.

### Request tiers and stored money

Ledger ingestion estimates use recorded provenance thresholds/multipliers and exact integer rate arithmetic, rounding once per fact. Prompt size is **disjoint input + cache read + cache write**; cached tokens are not subtracted again. At exactly 100,000 (Haiku) or 272,000 (OpenAI), the short tier applies. A larger cumulative prompt across multiple or unknown requests cannot prove the per-request tier: the exact ingestion/spend helper still refuses an estimate with `requestTierMissing`. xAI's existing **≥200,000** boundary is preserved.

The separate read-time **Total at API prices** projection restores those otherwise priceable aggregates at published base rates and appends `pricingEstimate_contextTierUnknown`. This is a nominal API-equivalent comparison, not evidence that every request used the short tier, nor an actual/pay-per-use charge. A valued aggregate is no longer an excluded pricing gap; genuinely missing model/route/rate/token evidence remains unavailable. Provider gateway boundaries and exact known single-request tiers remain unchanged. Recorded/source-provided amounts, including zero, remain authoritative; immutable raw facts, cursors and stored money are not rewritten. Day-only corrections stay in the hourly remainder rather than being spread across hours.

Focused headless regression command (use the storage guard and an approved scratch build path):

```sh
VISUALIZER_PRICING_CORRECTIONS_FOCUSED_TESTS=1 swift run --disable-sandbox RegressionTests
```

This selector covers boundary rates, cache writes and explicit 1-hour metadata, exact matching, registry/provenance parity and digests, promotion identity versus historical snapshots, aggregate-tier ambiguity, and recorded-money protection. It does not build, install or exercise the GUI.

## Recorded price checks

2 October 2026, from official pages; USD per million tokens, input / cached input / output:

| Entry | Rates | Source and scope |
| --- | --- | --- |
| GLM-4.6 | 0.60 / 0.11 / 2.20 | https://docs.z.ai/guides/overview/pricing ; cache write uses the input rate |
| Grok-4.3 | 1.25 / 0.20 / 2.50 | https://docs.x.ai/developers/pricing ; all rates double at 200K or more prompt tokens per request |
| Qwen3.8 Flash | 0.113 / 0.014 / 0.382 | https://www.alibabacloud.com/help/en/model-studio/qwen3-8-flash ; Frankfurt global list rate, explicit cache creation 0.177 |
| Qwen3.6 35B A3B | 0.05 / 0.05 / 0.70 | https://openrouter.ai/qwen/qwen3.6-35b-a3b ; listed input/output rate, no assumed cache discount |

The Qwen entries are **API equivalents for locally run models**, never vendor charges. Flash-Next uses the closest Flash API SKU. Qwen3.6 prices cached and cache-write input at the undiscounted input rate, because the listing does not establish a common cache rate across its providers. When cumulative Grok prompt counts reach 200K across several or unknown requests, the request tier cannot be proven, so those rows stay unpriced with that reason.

A pricing check does not install or publish a release. Use [Release process](RELEASE-PROCESS.md) only when that work is separately authorized. The meaning of costs is explained in [Usage reports](USAGE-REPORTS.md).
