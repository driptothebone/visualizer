# visualizer 1.5.37

Visualizer shows exact T3 Code thread names for matching sessions on Mac and Linux, including in Blob World. Titles remain available after T3 Code closes cleanly, including after Visualizer restarts. If a refresh fails, Visualizer keeps the last titles it successfully read in that run and tries again on the next poll. When no exact title is available, known T3-linked OpenCode sessions use a generic name rather than an old copy of the T3 title. T3 titles that look like file paths are not sent to the web dashboard or peers.

**Share session names** controls the Other machines peer connection (8078) and the legacy `/api/state` fallback (8077). Off keeps names generic, including for standalone OpenCode sessions. The built-in Web dashboard (`/api/dashboard-state` and `/state`) still shows local names to anyone allowed by its own network and key settings. Require a dashboard key on enabled networks if you do not want keyless visitors to see names. An older, separately installed Python dashboard shows generic names until you rerun `setup-peer-dashboard.sh` from the updated dashboard package.

Hermes sessions stay **Working** through command approvals instead of briefly showing **Available**.
