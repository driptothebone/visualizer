# visualizer 1.5.36

First public release for macOS 14 or later, on Apple silicon and Intel. The app and DMG are Developer ID signed, notarized by Apple and stapled. See the [User Guide](USER_GUIDE.md#install-and-open) to get started.

- Hermes context bars use the configured context limit that applies to the session or the matching window Hermes resolved for the model and route, falling back to a built-in route-aware limit for certain GPT models. If capacity is unknown, the row can show measured tokens without a percentage, bar or capacity alert.
- Period-scoped subagent history reads up to 5,000 session groups per profile. A `+` on the count indicates that history is capped, not complete.
