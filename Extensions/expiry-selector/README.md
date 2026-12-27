# Account Priority for OpenChamber

Account Priority 0.6.2 considers only verified OpenAI accounts with usable five-hour (5H) and, where applicable, weekly (7D) quota. **Next eligible** and **Auto** use the same order:

1. **100% weekly quota left.** Prefer accounts with exactly 100% of their weekly quota left. Accounts without a weekly limit get no preference here.
2. **100% 5H quota left.** If the weekly check ties, prefer accounts with exactly 100% of their 5H quota left. Once a refresh shows 99% or less, the account loses this preference.
3. **Soonest 5H reset.** If both quota checks tie, prefer the earlier reset, even if that subscription expires later.
4. **Fewest whole days until subscription expiry.** Compare days only when the 5H reset times also match. For example, 18d 2h and 18d 23h both count as 18 days. Less than 24 hours counts as zero days.

The panel shows the 5H countdown in minutes. Selection uses the exact reset time. Hover over the countdown to see the date and time. If all four rules tie, the current eligible account stays selected. If it is outside the tie, the plugin uses account identity so the result stays the same if the list order changes.

Expired subscriptions, exhausted quota, and missing, stale or conflicting data cannot qualify an account. After a reset, CodexPlusBar must confirm fresh quota before Auto can select that account again. OpenCode still manages OAuth refresh.

## Cooldowns

Account Priority tracks explicit 5H and weekly limits separately. An account must clear every restriction before Auto can select it. A weekly limit can still block an account after its 5H reset.

An identified usage limit can end early when fresh quota data confirms a new period for that limit. It can also end after the same account completes a new primary request on the same model and CodexPlusBar then confirms usable quota. This requires OpenCode to identify which account served the request. A retry served by another account does not count. Account Priority sends no extra requests to test a cooldown.

**Upgrading from 0.6.0 or earlier:** A long provider quota timer in the original state file can now end early. The saved wait must be longer than five hours, at most seven days, and end on a whole second. A fresh reading at least five hours after the last failure must confirm all of the following:

- Both periods started more than 30 seconds after that failure and no later than the reading.
- Both have quota left. The weekly reading also shows some use (1–99% left).
- The new weekly reset is later than the old deadline.

The old format did not record which model failed. This rule uses evidence of account activity. Another model could have used that quota, so a model-specific limit can still reject a request. The selector keeps the timer and checks the evidence again each time. A new denial can block the account even while Auto is paused.

Identified rate limits and budget limits keep their deadlines. So do unclassified timers already saved by 0.6.1, which could include new budget limits. These timers need fresh positive quota at or after the deadline. Opening the preview leaves the file unchanged. The next save upgrades the format. Earlier versions cannot read the new format and will pause Auto.

## Build and verify

Requires Node 22+, npm, and the pinned development dependencies. From this repository:

```sh
npm --prefix Extensions/expiry-selector ci
npm --prefix Extensions/expiry-selector run typecheck
npm --prefix Extensions/expiry-selector run build
npm --prefix Extensions/expiry-selector test
npm --prefix Extensions/expiry-selector run verify:package
```

On a clean checkout, run `make test AGENT_NAME=expiry-selector` first. Swift contract tests generate the ignored cross-language export fixture. Runtime tests require an OpenChamber macOS bundle and run with synthetic credentials in isolated homes. Set `EXPIRY_TEST_OPENCHAMBER_APP=/absolute/path/OpenChamber.app` to validate a downloaded or future bundle without installing it. Packaged tests remap only the control-port constant in private plugin/service copies, retaining the occupied-port collision test while leaving the installed selector running and `dist/` unchanged.

If the test runtime reports `provider.no-route`, set `EXPIRY_TEST_MODEL` to an OpenAI model ID listed by that runtime. The tests send requests only to the local fake provider.

The built `dist/` folder is the extension. Do not install the source directory or `.runtime/` probes. Packaging verification must pass before installation.

CodexPlusBar 1.7.22 includes [Account Priority 0.6.2](https://github.com/withLinda/CodexPlusBar/releases/download/v1.7.22/expiry-selector.zip). Recovery of original long quota timers requires **0.6.2 or later**. Pause Auto before updating. Extract the ZIP, install the `expiry-selector/` folder in OpenChamber, and reload the extension. Check the version in `expiry-selector/package.json`. If you use a shared OpenCode service, finish active requests and pending approvals before running `/reload` in OpenCode. `SHA256SUMS` in the same release covers both the ZIP and DMG.

`make cloud-dmg` rebuilds and verifies this extension and prepares all three release assets. To prepare assets from an already notarized DMG, run `make release-assets RELEASE_DMG=/path/to/CodexPlusBar.dmg RELEASE_ASSETS=/path/to/new/github`. This installs the locked dependencies and builds from the current source checkout. See the [release runbook](../../docs/releases/cloudkit-dmg-runbook.md#github-release-assets).

The historical acceptance archive was `output/expiry-selector-0.1.0.zip`; `docs/acceptance-2026-11-09.md` records that artifact's checksum and review boundaries.

## Supported boundary

- **Capability-based compatibility, with no OpenCode version pin.** OpenChamber 2.7.0+ extension API 1 is required. Auto checks the native account APIs, successful registration of all five request/retry hooks, and the lifecycle event subscription in every attached location. Compatible future releases need no extension update merely because their version changed. Missing APIs, failed hooks, or a lost event subscription block Auto with a specific reason; breaking API behavior can still require an extension update. See [runtime evidence](docs/runtime-compatibility.md) for releases actually tested.
- Native `chatgpt-browser` and `chatgpt-headless` OAuth connections with matching access-token and account metadata identities. No independent OAuth storage or refresh implementation.
- Native selection is global across locations. The plugin checks account priority before a prompt and on primary retry. Sessions can share an account, and the ranking may not apply to every automatic follow-up or tool call.
- Retries use the account observed on the actual primary HTTP/WS request. Title and other background work never spend another account's quota retry budget. Unrecognized failures retain native retry handling.
- Recheck rereads published observations and native inventory. Refresh CodexPlusBar for new usage/expiry evidence. Publisher heartbeat older than 90 seconds, usage older than 15 minutes, and entitlement older than 24 hours are ineligible.
- If no candidate qualifies, the current native account remains selected and native error handling continues.

## Install and operate (requires user authorization)

1. Record the selected native account and the current OpenChamber native limit-switch/fallback settings.
2. Install the verified `dist/` folder (or the extracted `expiry-selector/` release folder) through **Settings → Extensions**. Approve its plugin and local service capabilities. On a shared local OpenCode service, open **Settings → Extensions → Account Priority** and choose **Add to global config**. The similarly named button in General is for OpenChamber’s own plugin. First installation starts paused; an existing Auto preference can resume when the plugin loads.
3. Open **Account Priority**. Confirm paused status and the expected accounts. If the panel reports an older plugin, pause Auto and [check the shared OpenCode configuration](https://github.com/withLinda/CodexPlusBar#account-priority-troubleshooting). The panel keeps **Enable Auto** and **Resume Auto** disabled until the plugin confirms the new rule.
4. Disable competing native limit switching/fallback intentionally. Auto requires the `openchamber-limit-failover` plugin to be absent in every attached location, including when another provider's settings keep it loaded. This extension never changes those settings.
5. Enable Auto only after confirming the mapping. Controls wait for acknowledgement; a timed-out control is unconfirmed, not proof it failed. Retry the same operation's acknowledgement.

Before native **Use**, click **Pause Auto**, wait for acknowledgement, then use the native control. Resume explicitly when ready. CodexPlusBar's manual switch/check/repair operations obtain an acknowledged maintenance hold and leave Auto paused. A hold does not stop OpenCode's own OAuth refreshes or model requests. Background sync defers removals whenever a selector owns selection or cannot be verified.

## Unload and rollback

Pause and wait for acknowledgement. If you added Account Priority to the shared service’s global config, remove that plugin entry on the **Plugins** page as well: turning off the OpenChamber extension alone leaves the global plugin enabled. Then disable/remove the extension through Settings. Restore the prior native selected account and prior limit-switch/fallback settings using native controls. Verify a normal request. Do not remove credentials or profiles. Re-enable only when requested.

The panel's service is a status/control bridge. Closing it or a service crash does not stop the plugin's coordinator. Unloading the plugin drains pending native work before releasing its listener. The fixed control port is `127.0.0.1:53971`; a collision blocks Auto rather than choosing another port. If the panel still says **Unavailable** after adding the plugin to global config and reconnecting, finish active responses and restart the shared service once with the same CLI that started it. Reopen the panel and verify **Native active**. See the [shared-service troubleshooting steps](https://github.com/withLinda/CodexPlusBar#install-or-update-the-extension-zip).

Private files: `~/.codexplusbar-selector/runtime.json` (live epoch/bearer; removed on clean shutdown), `state.json` (paused/Auto preference, cooldowns, bounded redacted history). Both are 0600 inside a 0700 directory. Preferences/history may remain after removal. No OAuth credentials are kept there.

For a crashed maintenance client, Auto stays paused. First confirm all CodexPlusBar maintenance operations have ended, then disable the extension and wait for its listener to close. Back up `state.json` privately; change only `maintenanceRecovery` to `false` and keep `desiredMode` as `paused`, retaining all cooldowns/history and 0600 permissions. Re-enable, inspect paused status, and Resume explicitly. Do not edit a running owner's files or delete cooldown evidence to recover a hold.

Published observations: `~/Library/Application Support/CodexPlusBar/Exports/openchamber-selector-v1.json`. This file contains sanitized identity/account mapping and quota/entitlement evidence, never tokens, cookies, or prompts.

## Acceptance status

For 0.4.0, we checked the paused preview on a shared OpenCode 2.6.6 service with OpenChamber 2.11.0. We tested Auto with synthetic accounts in an isolated OpenCode 2.6.6 service. See `docs/runtime-compatibility.md` and `docs/acceptance-2026-11-09.md` for earlier versions and their test coverage.
