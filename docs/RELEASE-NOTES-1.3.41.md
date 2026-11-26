# visualizer 1.3.41

Changes since 1.3.40 (see the [1.3.40 notes](RELEASE-NOTES-1.3.40.md) for grouped Codex helpers).

## French

- **visualizer now speaks French** when your Mac's language is French (including regional French such as French (Switzerland)). Every other language keeps English. There is no in-app language switch; change the Mac's language and relaunch.
- Provider, model and brand names, commands, file paths and the agent command-line output stay in English on purpose.

## Fixes

- **Access keys are stronger:** new keys are 256-bit and safe to paste into a URL.
- **Agent Access examples work as shown,** with sample answers beside them.
- **Unknown usage sources are refused** with a list of the valid ones, instead of being silently accepted.
- **Cost labels are honest:** estimates from local logs are labelled as estimates, and provider bills as the provider's own figures.
- **Settings matches the other tic-tools apps:** the Dashboard footer and independent Dock and menu-bar switches are back.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
