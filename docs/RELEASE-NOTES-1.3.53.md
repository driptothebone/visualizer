# visualizer 1.3.53

## Hermes activity recovery

Fixes a case where a finished Hermes worker remained grey in Blob World because SQLite could not open its checkpointed WAL-mode database after the companion files disappeared.

- Normal reads still include the latest committed WAL activity.
- The recovery path reads an integrity-checked, private temporary copy only when no journal files are present. Changes to the source or a newly appearing journal discard that result.
- The source database is never repaired or marked immutable. Temporary copies are removed after the read; oversized or ambiguous inputs remain unavailable rather than guessing a status.

## Model pricing corrections

Updates source-verified cost estimates for Sonnet 5.5, adds Haiku 5.5 with both prompt-size tiers, and fills published OpenAI cache-write and long-context pricing gaps. GPT-5.6 Sol uses its explicitly labelled promotional rates, guaranteed at least through 21 November 2026; this is not an expiry date or an automatic price-reversion schedule.

Recorded amounts and token counts are preserved. Aggregated usage without enough per-request information remains unpriced when its context tier cannot be established. Exact-model rules are enforced by both in-memory and saved-price lookups. See [pricing maintenance](PRICING-MAINTENANCE.md) for rates and limitations.

## Release verification

Installer regression checks now follow the single pending-acceptance transaction and its explicit closeout, instead of expecting a permanent rollback collection. The behavioral installer fixtures are included in the regression entrypoint. Installation still requires separate approval of the exact candidate.

## Signing and updates

Publisher builds use the same self-signed certificate and are **not notarized**. Earlier **Always Allow** Keychain approval may still be tied to an older executable. Automatic reads remain non-interactive: a denied optional credential does not block startup, and this update neither resets credentials nor weakens their permissions.
