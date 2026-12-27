# CodexPlusBar

Use CodexPlusBar to switch accounts in ChatGPT, Codex, and OpenChamber on your Mac. Save each account’s sign-in so you can switch without signing in again. Compare the remaining quota for each account before you switch. Each browser account uses a separate Chrome profile.

**[Download the Mac app (.dmg)](https://github.com/withLinda/CodexPlusBar/releases/latest/download/CodexPlusBar.dmg)** · [Download Account Priority for OpenChamber (.zip)](https://github.com/withLinda/CodexPlusBar/releases/latest/download/expiry-selector.zip) · [Get started](#get-started) · [Release notes and checksums](https://github.com/withLinda/CodexPlusBar/releases/latest)

**Requirements:** Use a Mac with Apple silicon or an Intel processor and macOS 14 or later. For browser sign-in, install [Google Chrome](https://www.google.com/chrome/).

![Profile Manager shows the remaining quota and the switch controls for a sample account.](docs/screenshots/1.6.1/profile-manager.png)

The screenshots show sample accounts in CodexPlusBar 1.6.1 and Account Priority 0.1.0.

## Get started

[Install the Mac app](#install-from-the-dmg) → [Add a profile](#add-your-first-account) → [Save the app sign-in](#set-up-app-switching).

### Install from the DMG

1. [Download the signed and notarized CodexPlusBar 1.7.22 DMG (build 45)](https://github.com/withLinda/CodexPlusBar/releases/download/v1.7.22/CodexPlusBar.dmg). The same download works on Apple silicon and Intel Macs.
2. If CodexPlusBar is open, quit the app. To quit without the menu bar icon, press **⌘Q** in the CodexPlusBar window. You can open this window from **Applications**.
3. Open `CodexPlusBar.dmg` in Finder.
4. Drag **CodexPlusBar.app** onto the **Applications** shortcut. If Finder asks you to replace an existing copy, select **Replace**.
5. Eject the DMG.
6. Open **CodexPlusBar** from **Applications**. If macOS asks for confirmation, let it open the app. The CodexPlusBar icon appears in the menu bar.
7. To check the update, select **CodexPlusBar.app** in **Applications** and press **⌘I**. The version should be **1.7.22**.

In Profile Manager, **Refresh all** checks up to five profiles at once. Startup and automatic refresh still check up to three. See [how Refresh all works in 1.7.21](docs/changes/1.7.21-refresh-all.md).

The update keeps your profiles and saved sign-ins. If you update from a version before 1.6.2, the app keeps your old Claude records. These records stay hidden and inactive.

**For the cooldown fix, [install or update Account Priority](#install-or-update-the-extension-zip) separately.** The DMG updates only the Mac app. The extension now tracks five-hour and weekly limits separately. See [how cooldown recovery works in 1.7.22](docs/changes/1.7.22-account-priority-cooldowns.md).

**Optional: Check the downloads.** The [1.7.22 release](https://github.com/withLinda/CodexPlusBar/releases/tag/v1.7.22) includes the DMG, the [Account Priority 0.6.2 ZIP](https://github.com/withLinda/CodexPlusBar/releases/download/v1.7.22/expiry-selector.zip), and [SHA256SUMS](https://github.com/withLinda/CodexPlusBar/releases/download/v1.7.22/SHA256SUMS).

1. Put all three files in the same folder.
2. In Terminal, run this command from that folder:

   ```bash
   shasum -a 256 -c SHA256SUMS
   ```

3. Make sure the result shows `OK` for both `CodexPlusBar.dmg` and `expiry-selector.zip`.

### Add your first account

1. In the menu bar, select the CodexPlusBar icon.
2. Select **Manage profiles**.
3. Select **Add profile**. New profiles use Codex.
4. In **Profile details**, enter a label for the account.
5. Select **Open Codex**.
6. Sign in to the account in the Chrome window that opens.
7. Return to CodexPlusBar. To get the current quota, select **Check now**.

Repeat these steps for each account. CodexPlusBar does not need an API key to check quota. A browser sign-in is separate from a desktop app sign-in.

## Switch between your saved accounts

### Set up app switching

1. For OpenChamber 2.9.1, first [connect OpenChamber to the shared service](#connect-openchamber-to-the-shared-service).
2. Sign in to the account in the app you want to switch: ChatGPT / Codex or OpenChamber.
3. In CodexPlusBar, select the profile for that account.
4. In the row for the app, select **Save current sign-in**.

Repeat steps 2 through 4 for each account and each app. For OpenChamber, CodexPlusBar also gives the verified account the name of the profile. This changes the account row. The provider heading stays **OpenAI**.

| App | How to switch |
| --- | --- |
| ChatGPT / Codex desktop | Finish your work in the desktop app. The switch closes the app. In CodexPlusBar, select the saved profile. Select **Switch and open**. CodexPlusBar checks the sign-in and reopens the app with that account. Wait for confirmation. |
| OpenChamber | Keep OpenChamber open on this Mac. In CodexPlusBar, select the saved profile. Select **Switch**. Wait for confirmation. |
| Codex in Chrome | In CodexPlusBar, select the profile. Select **Open Codex**. Codex opens in the Chrome profile for that account. |

### Connect OpenChamber to the shared service

In this configuration, OpenChamber and the OpenCode command-line interface (CLI) use the same service on your Mac. The examples below use this earlier tested setup:

| Component | Tested version |
| --- | --- |
| CodexPlusBar | 1.7.16 (build 39) |
| OpenChamber | 2.9.1 |
| Standalone OpenCode CLI | 2.5.1 |
| Account Priority (optional) | 0.3.0 |

**Install the CLI.** The CodexPlusBar DMG does not contain OpenCode.

1. From the [OpenCode 2.5.1 release](https://github.com/anomalyco/opencode/releases/tag/v2.5.1), download the macOS ZIP for your processor.
2. Extract `opencode` into a permanent folder. The examples use `~/.local/opt/opencode/2.5.1/opencode`. If your path is different, use your path in each command.
3. In Terminal, check the CLI version:

   ```bash
   "$HOME/.local/opt/opencode/2.5.1/opencode" --version
   ```

   Make sure the result shows `2.5.1`. This command checks the file, not the running service.

**Start or update the service.** Use only the command for your case.

- **First installation:** Start the service.

  ```bash
  "$HOME/.local/opt/opencode/2.5.1/opencode" service start
  ```

- **Update of a running service:** Wait for active responses to finish. Then restart the service with the new CLI. Installation alone does not change the running version.

  ```bash
  "$HOME/.local/opt/opencode/2.5.1/opencode" service restart
  ```

**Connect OpenChamber.**

1. Wait for the command to show a local URL.
2. In OpenChamber, open **Settings → General → OpenCode Server**.
3. Turn on **Use shared OpenCode service**. Automatic selection can connect to a running service.
4. If you set **OpenCode binary path** manually, select the same `opencode` file. Select **Save + reload**.

**Check the connection.** Keep OpenChamber open. These commands use `jq` to show the fields you need.

1. Check the OpenChamber connection. If OpenChamber uses a different local port, replace `57123` with that port.

   ```bash
   curl -fsS http://127.0.0.1:57123/health | jq '{ready: .isOpenCodeReady, source: .opencodeBinarySource, port: .openCodePort}'
   ```

   Make sure `ready` is `true` and `source` is `"shared-service"`. Note the `port` in the result.

2. Check the OpenCode service registration:

   ```bash
   jq '{version, url}' "${XDG_STATE_HOME:-$HOME/.local/state}/opencode/service.json"
   ```

   Make sure `version` is `"2.5.1"`. The port at the end of `url` must match the port from step 1. If the version is older, use the update command above. Then check the connection again.

OpenChamber can call the service *external*. An address of `127.0.0.1` refers to this Mac. The **Add to OpenCode config** button in **General** configures OpenChamber tools, failover, and session titles. You do not need this button to save a sign-in. To install Account Priority, use [the extension settings](#install-or-update-the-extension-zip).

**If OpenChamber shows “Server process exited with code 1” or “could not verify OpenChamber’s local server”:**

Automatic selection can find an older CLI that does not support `serve --service`. Use the full path to the tested CLI. Check the connection again. You do not need to sign in again.

**If the account row still shows “OpenAI”:**

1. Open the updated CodexPlusBar app from **Applications**.
2. In OpenChamber, select the account you want to rename.
3. In CodexPlusBar, select the matching profile.
4. Select **Save current sign-in**.

If the app cannot confirm the name change, it still keeps the sign-in. When the service is ready, select **Save current sign-in** again. You do not need to repair the sign-in. The save does not change the other account names or the active selection.

<a id="choose-the-right-accountand-keep-it-ready"></a>
<a id="see-your-capacity-at-a-glance"></a>

## Check account quota

The percentages show how much quota **remains**. A quota reset does not change the subscription expiry date.

| Display | Meaning |
| --- | --- |
| `5H` | Remaining quota for the five-hour period |
| `7D` | Remaining quota for the seven-day period |
| Reset countdown | Time before the quota resets |
| `—` | No value is available |

<img src="docs/screenshots/1.6.1/menu-bar.png" alt="The menu bar panel shows remaining quota and reset times for each account." width="440">

- **Refresh:** Check quota at startup, every five minutes, or manually. The app shows the refresh status and the subscription expiry date when available. Changes to the ChatGPT website can temporarily prevent a refresh.
- **Find a profile:** Search by email address or phone number. Filter by status tag or quota. Sort by reset time, expiry date, or saved order.
- **Menu bar:** Pin a profile to show its quota in the menu bar. Use **↑** and **↓** to move between profiles. Use **⌘+**, **⌘−**, or **⌘0** to change or reset the zoom.

<a id="keep-accounts-ready-to-use"></a>

## Manage profiles and sign-ins

- **Check sign-ins** checks saved OpenChamber sign-ins. If OpenChamber is still loading its OpenAI account list, the check retries briefly. “Not checked” does not mean the sign-in expired.
- **Repair both** uses Chrome to set up or renew the two app sign-ins. Install ChatGPT / Codex first. Keep OpenChamber open during the repair.
- **Sync now** restores missing saved OpenAI sign-ins and updates their names on a supported private or shared service. It removes a sign-in only if this Mac recorded you deleting the linked profile in CodexPlusBar and no remaining profile uses that account. CLI-only accounts and old accounts without a deletion record stay. Signing in again through the CLI after cleanup does not repeat the old deletion. If a running session blocks cleanup, click **Sync now** again when it ends. You can use **Sync now** with automatic sync off. Background sync is for private servers only.
- **Profile details:** You can store labels, links, notes, phone numbers, status tags, passwords, and two-factor authentication (2FA) secrets. You can copy a time-based one-time password (TOTP). The app hides private fields until you choose to show them.
- **Import:** In **More → Import from Text…**, enter `email|password|2FA` or put each value on a separate line. To save a link for one profile, add a fourth field: `email|password|2FA|https://mail.example.com/inbox`. Use an HTTP or HTTPS link. A blank or missing link defaults to `https://2fa.live`. Fix any flagged lines before importing the batch.
- **Organize profiles:** You can group profiles by phone number. Use **Email Tools** to track Gmail addresses that differ only in the positions of the dots.
- **Appearance:** Select light, dark, or system appearance. You can select one of three contrast levels. In dark appearance, you can also change the background darkness.
- **Other Macs:** Use an [encrypted backup](#take-your-setup-to-another-mac) to transfer the setup. To keep profiles on two Macs up to date, use [iCloud Sync](#icloud-sync).

## Switch automatically in OpenChamber

The optional Account Priority extension selects an OpenAI account for OpenChamber. Keep CodexPlusBar open. The extension needs current, verified account data and available quota. It does not select an account with unknown data, old data, or no remaining quota.

**Account Priority 0.6.2** ranks eligible accounts in this order:

1. Prefer accounts with exactly 100% weekly (7D) quota left.
2. If tied, prefer accounts with exactly 100% five-hour (5H) quota left.
3. If still tied, prefer the soonest 5H reset.
4. If the reset times also match, prefer the fewest whole days until the subscription expires.

**Example:** Both accounts have used part of their weekly quota. One expires in 2 days, has 99% 5H quota left and resets in 10 minutes. The other expires in 18 days, has 100% 5H quota left and resets in 4 hours. Auto picks the 18-day account. Once a refresh shows both at 99%, the 10-minute reset wins.

If all four rules tie, Auto keeps the current account if it is among the tied accounts. If no account qualifies, Auto leaves the selection unchanged.

The panel shows the time until the next 5H reset. Hover over the countdown for the exact date and time. After a reset, the account needs fresh quota data before it can qualify again.

![Account Priority shows the next account and why an account with no five-hour quota cannot be used.](docs/screenshots/1.6.1/account-priority.png)

### Install or update the extension ZIP

1. [Install CodexPlusBar from the DMG](#install-from-the-dmg).
2. With CodexPlusBar open, refresh your accounts.
3. If Account Priority is already installed, select **Pause Auto**. Wait for confirmation.
4. [Download expiry-selector.zip](https://github.com/withLinda/CodexPlusBar/releases/download/v1.7.22/expiry-selector.zip). The [1.7.22 release](https://github.com/withLinda/CodexPlusBar/releases/tag/v1.7.22) includes Account Priority **0.6.2**. Some older timers can end early when both periods renew. See [which timers qualify](Extensions/expiry-selector/README.md#cooldowns).
5. For a folder install, double-click the ZIP in Finder to extract the **expiry-selector** folder. If you use OpenChamber’s ZIP upload, keep the ZIP intact.
6. In OpenChamber, open **Settings → Extensions**.
7. To install or replace the extension, select the extracted folder in the folder picker, or upload `expiry-selector.zip` if your version offers ZIP upload.
8. Review the permissions for the plugin and the local service. An update may ask you to approve them again.
9. Reload the extension.
10. If you use the shared service, open **Settings → Extensions → Account Priority**. Select **Add to global config**. If the page shows **In your global OpenCode config**, the plugin is already configured.
11. Check that the installed extension version is **0.6.2** or later. If you use a shared OpenCode service, finish active requests and pending approvals, then run `/reload` in OpenCode so it loads the updated plugin.
12. In **Account Priority**, check the accounts and the time remaining before each subscription expires.
13. Turn off other OpenChamber settings that switch accounts at a quota limit or select a fallback account.
14. Enable or resume **Auto** only if you want automatic switching. You can leave it paused to preview **Next eligible**.

The global plugin also applies to OpenCode sessions in Terminal. All OpenChamber sessions use the same selected account. Before you use the native **Use** control or disable the panel, pause **Auto**. If you disable only the panel, the global plugin entry stays in the configuration.

After you use **Sync now**, check sign-ins, switch, or repair a sign-in, Auto stays paused until you resume it. Update the extension on each Mac that uses it. An update to the Mac app does not update the extension.

### Account Priority troubleshooting

**The panel says “An older plugin is running.”** The panel and plugin may be running different versions. Pause Auto and reload the extension. OpenCode can keep running after you close OpenChamber. If you changed the install folder, check the **Plugins** page for two Account Priority entries. Remove only the entry for the old folder. Keep the one for the current installation.

Finish any pending approval requests and forms, then run `/reload` in OpenCode to reload the shared configuration. Reopen **Account Priority** and check **Native active** and **Next eligible** before you resume Auto.

**The panel shows “Unavailable” after a server change.** The plugin can appear active even when its local status listener is not running.

1. On the **Account Priority** settings page, check for **In your global OpenCode config**. If necessary, select **Add to global config**.
2. If **Reconnect** does not restore the connection, wait for active responses to finish.
3. Restart the shared service once with the same CLI. If Auto was on before the restart, it can resume.

   ```bash
   "$HOME/.local/opt/opencode/2.5.1/opencode" service restart
   ```

4. Open the panel again. If necessary, select **Reconnect**.
5. Make sure **Native active** shows the expected account.
6. If account data is old or missing, leave CodexPlusBar open. In Profile Manager, select **Refresh all**.

**The panel shows “This OpenCode version has not passed compatibility checks.”** [Update Account Priority](#install-or-update-the-extension-zip). A new check does not update the plugin. The extension checks the functions it needs and reports missing account APIs, failed hooks, or a disconnected event subscription. Some API changes require an extension update.

We tested Account Priority 0.6.2 with sample accounts in an isolated OpenCode 2.6.7 service. The checks covered the paused preview, automatic switching, overlapping limits and recovery after a restart. We also tested the built extension with OpenChamber 2.12.0 host files. See the [compatibility and recovery guide](Extensions/expiry-selector/README.md#supported-boundary).

## Take your setup to another Mac

A password-encrypted backup contains profile details, saved sign-ins, browser data, Email Tools data, and preferences.

1. On the source Mac, select **Settings → Backup & Transfer → Export Backup…**.
2. Set a backup password. Keep this password for the restore.
3. Transfer the `.codexplusbarbackup` file to the other Mac.
4. On that Mac, install CodexPlusBar.
5. Select **Restore Backup…**. Some browser sessions can require a new sign-in.

### iCloud Sync

iCloud Sync is optional on each Mac. The [latest DMG](https://github.com/withLinda/CodexPlusBar/releases/latest/download/CodexPlusBar.dmg) includes it. Local sync tests and signed tests of Apple services passed. [Tests on two Macs, Keychain delivery between Macs, and automatic push delivery are still pending](docs/releases/2026-11-09-cloudkit-sync-validation.md#two-mac-acceptance--pending).

1. Install CodexPlusBar on both Macs.
2. Sign in to the same iCloud account on both Macs.
3. On each Mac, turn on **Passwords & Keychain** in System Settings.
4. In CodexPlusBar on each Mac, turn on **Settings → iCloud Sync → Sync accounts with iCloud**. The app merges profile details, passwords, and 2FA secrets with local account data.

**Optional: Transfer a saved sign-in.** The **Include saved login sessions** setting is on by default. Turn it off if you do not want to transfer sign-ins.

1. On the destination Mac, find **Saved sessions from iCloud**. This list shows incoming sessions for the browser, Codex, and OpenChamber.
2. Select **Reload**.
3. Review the sessions from the source Mac.
4. For the session you want, select **Import saved session**.

When possible, the import keeps a working local sign-in. For a desktop app, import saves the sign-in. To activate it, select **Switch**. If credentials expire or change, use **Repair both** or sign in again. The active desktop account and the browser data store stay local to each Mac.

During sync, CodexPlusBar removes older sign-in copies from this Mac’s sync history. It keeps the latest verified sign-in for each profile, source Mac and sign-in type. Cleanup leaves pending changes and iCloud copies intact.

- To try pending changes again, select **Sync Now**.
- If the encryption keys are not available, the app shows **Waiting for iCloud Keychain**.
- If you turn off sync or saved session transfer, the app stops new transfers for that setting. It keeps existing copies.
- If you restore a backup, the app pauses sync. To merge the restored data, turn on sync again.

### Data storage

CodexPlusBar uses your signed-in sessions to read quota directly from OpenAI. With iCloud Sync off, CodexPlusBar keeps your account data on your Mac. CodexPlusBar does not operate a profile server.

With iCloud Sync on, the app uses AES-GCM to encrypt the data it sends to your private CloudKit database. iCloud Keychain transfers the encryption keys that the app creates.

**CodexPlusBar does not encrypt local passwords, 2FA secrets, or saved sign-in files.** Hiding a field on the screen does not encrypt its contents. Protect your Mac account and your backups. If you remove a profile, the app also removes its local browser data.

[Download CodexPlusBar](https://github.com/withLinda/CodexPlusBar/releases/latest/download/CodexPlusBar.dmg) · [Report a problem or request a feature](https://github.com/withLinda/CodexPlusBar/issues)
