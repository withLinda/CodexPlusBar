# Account Priority for OpenChamber

Selects among identity-matched OpenAI accounts with usable five-hour and applicable seven-day quota, in this order:

1. **100% weekly (7D) quota remaining first**, regardless of remaining subscription days, so using the account can start its weekly reset countdown. If several qualify, the earliest verified subscription expiry wins.
2. **Otherwise, earliest verified subscription expiry** among accounts with usable quota.

Weekly quota must be explicitly available and exactly 100% to receive first priority; a not-applicable weekly window receives no boost. Fresh observations below 100% return the account to normal expiry ordering. Equal expiry within the same priority tier keeps the eligible current account, then uses stable identity order. Unknown, stale, exhausted, expired, or conflicting evidence cannot qualify an automatic replacement, including an account reporting 100% weekly quota.

Expiry means the subscription countdown shown in CodexPlusBar, such as **Expires in 16d 6h**. A healthy account with 30 days left and 100% weekly quota is preferred over one with 17 days left and partially used weekly quota. When neither has 100% weekly quota, the 17-day account wins. The panel shows days/hours remaining; hover for the exact expiry date. OAuth token expiry and quota reset timers do not determine priority.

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

The built `dist/` folder is the extension. Do not install the source directory or `.runtime/` probes. Packaging verification must pass before installation.

Every CodexPlusBar release includes [the current extension ZIP](https://github.com/withLinda/CodexPlusBar/releases/latest/download/expiry-selector.zip). Extract it and select its `expiry-selector/` folder when installing. The archive contains only the eight verified distribution files; its `package.json` records the extension version. `SHA256SUMS` in the same release covers both the ZIP and DMG.

`make cloud-dmg` rebuilds and verifies this extension and prepares all three release assets. To prepare assets from an already notarized DMG, run `make release-assets RELEASE_DMG=/path/to/CodexPlusBar.dmg RELEASE_ASSETS=/path/to/new/github`. This installs the locked dependencies and builds from the current source checkout. See the [release runbook](../../docs/releases/cloudkit-dmg-runbook.md#github-release-assets).

The historical acceptance archive was `output/expiry-selector-0.1.0.zip`; `docs/acceptance-2026-11-09.md` records that artifact's checksum and review boundaries.

## Supported boundary

- **Capability-based compatibility, with no OpenCode version pin.** OpenChamber 2.7.0+ extension API 1 is required. Auto checks the native account APIs, successful registration of all five request/retry hooks, and the lifecycle event subscription in every attached location. Compatible future releases need no extension update merely because their version changed. Missing APIs, failed hooks, or a lost event subscription block Auto with a specific reason; breaking API behavior can still require an extension update. See [runtime evidence](docs/runtime-compatibility.md) for releases actually tested.
- Native `chatgpt-browser` and `chatgpt-headless` OAuth connections with matching access-token and account metadata identities. No independent OAuth storage or refresh implementation.
- Native selection is global across locations. Prompt admission and primary retry are guarded; this does not promise per-session account isolation or exact expiry ordering for every synthetic/tool continuation.
- Retries use the account observed on the actual primary HTTP/WS request. Title and other background work never spend another account's quota retry budget. Unrecognized failures retain native retry handling.
- Recheck rereads published observations and native inventory. Refresh CodexPlusBar for new usage/expiry evidence. Publisher heartbeat older than 90 seconds, usage older than 15 minutes, and entitlement older than 24 hours are ineligible.
- If no candidate qualifies, the current native account remains selected and native error handling continues.

## Install and operate (requires user authorization)

1. Record the selected native account and the current OpenChamber native limit-switch/fallback settings.
2. Install the verified `dist/` folder (or the extracted `expiry-selector/` release folder) through **Settings → Extensions**. Approve its plugin and local service capabilities. On a shared local OpenCode service, open **Settings → Extensions → Account Priority** and choose **Add to global config**. The similarly named button in General is for OpenChamber’s own plugin. First installation starts paused; an existing Auto preference can resume when the plugin loads.
3. Open **Account Priority**. Confirm paused status and the expected identity-linked accounts and observation freshness.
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

The built package has isolated native-runtime acceptance evidence, including host delivery/removal, concurrent prompts, actual-request quota attribution, HTTP/WS coherence, process restart, delayed refresh, and service crash. See `docs/runtime-compatibility.md` for exact coverage and `docs/acceptance-2026-11-09.md` for final checks and self-review. Live installation, live account switching, native settings changes, and live rollback have **not** been authorized or performed for this extension.
