# Keep the price list accurate

visualizer uses a built-in price list for Claude and OpenAI estimates and for supported API-price equivalents (Z.ai GLM, Kimi, DeepSeek, xAI Grok, Google Gemini and local Qwen models). Hermes and OpenCode can supply their own cost estimates. A local model without a known API equivalent remains unpriced.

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

**Add a dated row before the change date, not after it.** The app prices its own estimates when it reads usage, during the day, and keeps that number; a dated row added later does not reprice days already read. So when a provider announces a price change, promotion end or retirement with a date, add the dated row (and ship it) as soon as the date is public, so every day is read at its own rate. A change found only after its date leaves the days in between at the old rate; record that in the dated section below rather than rewriting stored history (decided in #14).

Do not turn a short promotion into a permanent list-price change. Do not guess a local-model identity from an ambiguous alias. API-equivalent entries for GLM, Kimi and DeepSeek need manual review too; the app's automatic health checks focus on Anthropic and OpenAI.

## How missing prices are filled

Analytics totals are **estimated from local session logs; your provider bill is authoritative**. A cost the source recorded always wins, including a recorded zero. When no amount was recorded, the current price list supplies an estimate at read time, using the rate that applied on the usage's own day when a price changed on a known date; stored usage, source revisions and imported history are never rewritten, so a newly added price can fill older gaps the next time history is published. Reports carry the price-list digest (`pricing.digest`) they used.

Every model stays its own series, including models with no price. A model that cannot be priced keeps its tokens and shows a named reason instead of an amount: missing model or route, ambiguous historical alias, no API equivalent, no verified rate, no billable token breakdown, or a dated rate that cannot be determined. Tool fees, priority tiers, regional premiums, discounts and provider billing adjustments are not reconstructed from token totals. A provider prefix in a model name does not prove which account paid; Nous Portal and OpenRouter routes keep their source-reported amounts and never borrow a direct-vendor price.

## 23 December 2026 pricing check

Standard rates in USD per million tokens. The cache-write column uses 30 minutes for OpenAI and 5 minutes for Anthropic when the source has no retention information.

| Model | Input | Cache read | Cache write | Output |
| --- | ---: | ---: | ---: | ---: |
| GPT-6.2 Sol | 2 | 0.10 | 2.50 | 10 |
| GPT-6 Sol | 2 | 0.20 | 2.50 | 10 |
| GPT-6.1 Terra | 1 | 0.05 | 1.25 | 5 |
| GPT-6.3 Astra | 8 | 0.40 | 10 | 40 |
| GPT-5.6 Sol and GPT-5.6 | 5 | 0.50 | 6.25 | 30 |
| Opus 5.5 and Opus 5.6 | 4 | 0.20 | 5 | 20 |
| Fable 5.2 | 8 | 0.20 | 10 | 40 |

OpenAI doubles input and cache prices and multiplies output by 1.5 above 272,000 prompt tokens per request. The official GPT-5.6 page points to GPT-5.6 Sol and lists $5 input and $30 output. The $4/$20 values in models.dev match the expired Sol promotion. The exact Sol identifier keeps its dated promotion through 30 November. The GPT-5.6 alias gains the verified $6.25 write rate. [OpenAI pricing](https://developers.openai.com/api/docs/pricing) · [GPT-6 Sol](https://developers.openai.com/api/docs/models/gpt-6-sol) · [GPT-5.6 Sol](https://developers.openai.com/api/docs/models/gpt-5.6-sol)

Opus 5.6 now resolves to its own entry. It was previously matched by Opus 5 at $5 input, $0.50 cache read, $6.25 cache write and $25 output. Opus 5.5 and 5.6 both list $8 for one-hour writes. Fable 5.2 lists $16. Analytics and Usage reports recompute old visualizer estimates for Opus 5.6, Fable 5.2 and Mythos 5.2 from their full recorded token counts. The Claude Code transcript reader always calculates the subscription equivalent itself, so this correction also works across machines. For Hermes, the sender applies the same correction before sharing a reading, while it still has the original pricing snapshot. The receiver preserves the supplied amount. Source amounts, mixed amounts, recorded zeroes and backup records stay intact. [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing)

Hermes model/day aggregates can exceed 272,000 prompt tokens without establishing any one request's tier. Usage reports now use the same published Standard base-rate comparison as Analytics for those facts. This also fills gaps on earlier days. The rollups rebuild from the original counts, leaving the underlying usage and source-reported money intact.

## 14 December 2026: GPT-6.3 Astra

Checked on 14 December 2026 against the [GPT-6.3 Astra model page](https://developers.openai.com/api/docs/models/gpt-6.3-astra) and [OpenAI pricing](https://developers.openai.com/api/docs/pricing). Standard text rates in USD per million tokens.

| Exact model / prompt | Before | Input | Cached input | Cache write (30 minutes) | Output |
| --- | --- | ---: | ---: | ---: | ---: |
| `gpt-6.3-astra`, ≤272,000 | unpriced | 8 | 0.40 | 10 | 40 |
| `gpt-6.3-astra`, >272,000 | unpriced | 16 | 0.80 | 20 | 60 |

The higher rates apply to the entire request. GPT-6.3 Astra and GPT-6.2 Astra have the same rates and separate exact entries. A provider prefix and letter case make no difference. The price threshold does not set a Codex or Hermes context limit. Token totals alone cannot establish Fast mode, background discounts or 12-hour cache retention.

### Other models checked on 14 December

- [OpenAI](https://developers.openai.com/api/docs/pricing#healthcare-model-configurations) lists promotional rates for the new Healthcare configurations through at least 31 December. They stay unpriced. No other Standard rate changed for the GPT-6 and GPT-5.6 entries checked.
- [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing) agrees with the existing entries for Opus 5.5, Sonnet 5.5, Haiku 5.5 (both sides of 100,000 prompt tokens), Fable 5.2 and Mythos 5.2.
- [Google Gemini pricing](https://ai.google.dev/gemini-api/docs/pricing) still matches the nine entries below. Gemini 3.8 Flash and 3.6 Flash stay unpriced during their promotions through 31 December. Google [announced on 11 December](https://aistudio.google.com/docs/changelog#12-11-2026) that [Gemini 4 cache writes](https://aistudio.google.com/docs/caching#gemini-4-caching-pricing-changes) will cost 1.25× input from **12 January 2027**. Keep the input rate for writes before then.

## 10 December 2026: Google Gemini

Checked on 10 December 2026 against Google's official [Gemini Developer API pricing](https://ai.google.dev/gemini-api/docs/pricing) (it redirects to the AI Studio pricing page). Standard paid tier, USD per million tokens:

| Exact model id | Input | Cached input | Output (incl. thinking) | Long context |
| --- | ---: | ---: | ---: | --- |
| `gemini-4-neon` | 3.00 | 0.15 | 15.00 | one rate across its 1,048,576-token context |
| `gemini-4-carbon` | 4.00 | 0.20 | 20.00 | none |
| `gemini-4-hydrogen` | 1.50 | 0.075 | 7.50 | none |
| `gemini-4-argon` | 4.00 | 0.20 | 20.00 | none; deprecated, routed to Carbon at the same rates |
| `gemini-3.1-pro-preview` | 2.00 | 0.20 | 12.00 | >200K prompt: 4.00 / 0.40 / 18.00 for the whole request |
| `gemini-3.5-flash-lite` | 0.30 | 0.03 | 2.50 | none |
| `gemini-3.1-flash-lite` | 0.25 | 0.025 | 1.50 | none |
| `gemini-3-flash-preview` | 0.50 | 0.05 | 3.00 | none |
| `gemini-2.5-flash-lite` | 0.10 | 0.01 | 0.40 | none |

- Gemini 4 caches implicitly only: no storage fee and no write surcharge, so the cache-write rate is the input rate (the Z.ai and DeepSeek convention).
- Not reconstructed: Batch, Flex and Priority tiers, explicit-cache storage, grounding fees, audio input rates and free-tier keys.
- `gemini-3.8-flash` and `gemini-3.6-flash` stay **unpriced**: the page lists a promotional rate through 31 December 2026 and a different list rate from 1 January 2027. Add them at the 2027 rate in January.
- Ids are exact. Antigravity's enumerated effort variants (`-extra-low`, `-low`, `-medium`, `-high`, `-tiered`) share their base model's price; any other suffix does not. Antigravity's routing ids (`gemini-pro-orchestrator-*`) stay unpriced: Google publishes no price or mapping for them.
- In the Mac app, **Usage reports → Models** adds the catalogue reason (`googleUnpricedReason` in `ModelPricingRegistry.swift`) after the general "no verified price" text for these IDs. The count covers only `rateMissing` records. Update the reason and its English and French translations when the list changes.
- **An API-price equivalent, never spend.** A Gemini API key can be on Google's free tier, and the Visualizer cannot tell a paid key from a free one. So a Gemini amount the Visualizer works out from this list is shown as an API-price equivalent, the way subscription usage is, and is never counted as pay-per-use spend or against a budget.
- Routes: the host decides, together with the provider that called it and the endpoint path. Two API-key routes on the `generativelanguage.googleapis.com` host are priced from this list, as an equivalent: a Hermes Gemini API key (`gemini` and its aliases `google`, `google-gemini`, `google-ai-studio`), and any provider on Google's OpenAI-compatible path (`/v1beta/openai`, for example a Hermes custom provider). Both keep the billing and the route id earlier releases stored (the provider's id, or the host's name for a provider called `custom`), so a budget saved on the route keeps matching. An amount Hermes itself reports for such a call keeps the meaning it had before, and no list-price equivalent is added beside it. The same host also serves plan sign-ins such as the Google AI Ultra plan (`google-ai-ultra`); those, and any other provider on the native path, stay **unknown** with no amount, never pay-per-use. Vertex AI (`aiplatform.googleapis.com`) has **no** price list, so it stays unpriced. Nous Portal and OpenRouter keep their own amounts and never borrow a Google price.
- A Google provider name with no host (OpenCode's `google`, a bare `gemini` or `vertex`) proves neither the endpoint nor the account, so it takes no Google price. Usage recorded before this change keeps its stored route and money; it is not repriced.
- Antigravity in T3 Code and the standalone CLI records no billing route. Keep these calls under unknown billing even when the model has a verified rate. Price each known Gemini call at its applicable list rate as an API-price equivalent only. A retry needs its own matching model evidence. Never infer billing from a profile’s current sign-in.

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

### Known limitation: estimates already stored

The ledger keeps its original estimates. The read-time correction above covers known flat-rate Claude models. Earlier estimates for GPT-5.6 Sol and Daybreak Blue days from 1 December can still use promotional rates (about 20–33% low). Kimi K3.1 Pro and GLM-5.3-FlashX days may still keep their sibling model's rate. To preserve past entries (#14), add a dated row as soon as a change is announced. OpenAI announced this end date by 20 November, so a row added then would have priced every December day at the list rate.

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
