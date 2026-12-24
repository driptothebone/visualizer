# Optional provider connections

Basic session monitoring needs no key entered in visualizer. Configured account/balance readers run while the app is open, even with no live sessions or visible provider card; hiding a card is not consent withdrawal. In **Settings → Providers**, **Local activity** counts sessions independently of **Account readings**. Open a row with a chevron to manage that feature. Do not paste a key into a chat, issue or command line.

**Provider keys are not access keys.** A provider key on this page lets visualizer read your own account at that provider; it is saved in this Mac's login Keychain and sent only to that provider. An **access key** is different: you create it in **Settings → Connections → Access keys** so another device (a phone, your other machines) may use this Mac's web dashboard or Other machines sharing. See [Access keys](USER_GUIDE.md#access-keys). The two are stored, listed and removed separately, and neither can stand in for the other. The command-line tool reads a provider key only from standard input (`visualizer providers key set`); see [CLI](CLI.md#providers).

## DeepSeek wallet

1. Create a suitable API key in your DeepSeek account. Prefer a dedicated key with the least access the provider offers.
2. In visualizer, open **DeepSeek**, enter the key and choose **Save key**.
3. Use **Refresh** to read the prepaid wallet balance. This is an account balance, not a subscription allowance or a per-session bill.
4. **Remove key** removes visualizer's saved copy. Revoke it at the provider too if you no longer need it.

The key is stored in this Mac's login Keychain. The check uses `GET https://api.deepseek.com/user/balance` with a Bearer credential.

## OpenRouter balance and key spend

1. Create a **management key** in your OpenRouter account for account credit readings. A normal model key is not a substitute for this connection.
2. Open **OpenRouter** in visualizer, save the management key and use **Refresh**.
3. **Remove key** removes visualizer's management key from the login Keychain; revocation is separate in OpenRouter.

The balance request uses `GET https://openrouter.ai/api/v1/credits`. Separately, existing `OPENROUTER_API_KEY` values in Hermes profile `.env` files can supply per-key spend through `GET https://openrouter.ai/api/v1/key`. Those keys stay in Hermes; removing the management key does not remove them or stop those profile-key checks. Both requests use a Bearer credential.

## GLM Coding Plan and Kimi Code limits

These readers start off. They use keys already configured in OpenCode; visualizer has no separate key-entry field for them.

1. Configure the appropriate plan in OpenCode: `zai-coding-plan` for GLM or `kimi-code-plan-global` for Kimi.
2. In visualizer's provider page, open **Details**, read the disclosure and enable the limit reader.
3. Turn the reader off there to stop visualizer reading the key and making requests. Remove the actual key through OpenCode if needed; that may also affect your coding tool.

GLM uses the internal, undocumented `https://api.z.ai/api/monitor/usage/quota/limit` endpoint with the raw key in the Authorization header. It is experimental and may stop working. Kimi uses `https://api.kimi.com/coding/v1/usages` with a Bearer credential. Each makes at most one bounded request every 15 minutes while enabled. Neither is a wallet balance.

## Nous Portal

A model API key cannot read the Portal balance. Use a separate account sign-in:

1. Open **Nous Portal**. If the sign-in is unchecked, choose **Check now** first. To sign in, expand **Sign in**, copy the command and run it in Terminal:

   ```sh
   HERMES_HOME="$HOME/Library/Application Support/visualizer/nous-login" hermes auth add nous --type oauth
   ```

2. Complete the browser approval, then click **Check now**.
3. If unavailable, read the sign-in status rather than treating it as a zero balance.

Hermes must already be installed. It handles account requests and token renewal in this separate home; visualizer does not use an agent profile for this sign-in. Per-profile spend comes from local usage history. The sign-in is stored in that dedicated folder, not the login Keychain. There is no Remove button for it: to remove it, quit visualizer and remove only that dedicated folder after checking the path. Do not delete an agent's Hermes home.

Usage-window plans also show the allowances Hermes reports under **Nous Portal** in provider limits: each window's used percentage, reset time (or unknown), a top-tier-model note where applicable, and a paused notice. These are separate from dollar credits and local spend. Stock Hermes versions without usage-window data keep the credits-only view; visualizer requires no Hermes changes. A failed refresh retains the last observation with its age and “current unknown”, never a fresh allowance. A successful empty read removes old gauges. These observations are not restored across app restarts because this reader has no verified account identity for safe matching.

**Settings → Providers → Nous Portal → Limit bars** controls these rows on native and web dashboards. Hidden current rows reappear at 80% used; historical rows do not override the choice. Optional Other machines sharing exports only the bounded gauge fields and observation status, never featured-model picks or top-up settings. Accounts without identity proof remain separate per Mac. The CLI's existing provider/balance commands remain balance-focused; gauge detail is available in dashboard state, not a new CLI command.

## Permissions and privacy

Only keys entered directly for DeepSeek and OpenRouter management are saved as visualizer provider keys in this Mac's login Keychain. The outgoing Other machines key uses a separate item. OpenCode keys remain in OpenCode, Hermes keys remain in Hermes, and the Nous sign-in remains in its dedicated home.

A saved Keychain item can trust one exact build. It may need approval once when moving from a self-signed release to a Developer ID build. **Automatic reads never prompt**: visualizer suppresses authentication UI and reports approval-needed/unavailable rather than blocking startup, deleting the item or weakening access controls. An earlier **Always Allow** is not a guarantee for the next build. Approve only the installed visualizer for the indicated item in **Keychain Access**, then choose [Retry](USER_GUIDE.md#provider-balance-keys-after-an-update) on the DeepSeek or OpenRouter page in **Settings → Providers**. For a machine key, open **Settings → Connections**, select the machine by name and choose [Retry saved key](OTHER-MACHINES.md#restore-access-to-a-saved-key). Each retry reads the saved item again without a prompt. Neither action grants access or changes the key. Saving the key again is the other way out: in **Settings → Providers**, open the DeepSeek or OpenRouter page, expand **Replace key**, paste the key and click **Save key**. For a machine key, open **Settings → Connections**, select the machine by name, expand **Key created on that machine**, paste the key and click **Save key**. visualizer then removes the old item and saves the key as a new one created by the installed copy, which can read it now and after a restart. Explicit saving, replacing or removing a key may require macOS authorization or unlocking. Do not grant all applications access or remove a key just to clear the status. Claude's separate bounded account helper can read Claude Code's own Keychain item and may cause its own macOS access request; that is not this saved-key backend. See [macOS approvals](../README.md#approvals-macos-asks-you-for).

These requests send a credential to its provider. They do not send prompts or transcripts as part of the balance/limit check. A read-only request does not guarantee the credential itself has read-only permissions. Hermes controls the Nous sign-in's network requests.

Claude and Codex can also use existing tool account information; see [Capacity readers](CAPACITY-CONNECTOR.md). For all data and network details, see [Privacy](../PRIVACY.md).
