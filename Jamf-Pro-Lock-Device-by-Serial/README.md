# Jamf Pro Lock Device by Serial

`lock-device-by-serial.sh` (version `1.1.1`) locks a Mac that is managed in Jamf Pro. It can also post Slack and Microsoft Teams messages, and keep the unlock PIN in Slack, Teams, a text extension attribute, or any mix. Use it for a lost or stolen Mac, or a device that must be locked right away.

**It runs from an admin's or technician's own Mac, as a Jamf Self Service policy.** The admin or technician enters the **serial number of the Mac to lock**. It does not run on the Mac being locked.

## What it does

1. Asks for the serial number twice.
2. Finds the Mac in Jamf Pro and shows its details (name, username, email, model, last check-in). If a lock for that Mac is already queued in Jamf, it stops.
3. The admin or technician types `LOCK`.
4. Makes a random 6-digit PIN and sends the Jamf `DEVICE_LOCK` command (with your lock screen message). If Jamf rejects it, **no PIN is saved**. If Jamf times out or returns a server error, the run is reported as **not confirmed**: check Jamf before trying again.
5. Once Jamf accepts the command, saves the PIN to the extension attribute (if set), also when the Mac is offline and the lock is queued. Then waits up to 2 minutes for the Mac to confirm.
6. Shows the result and posts **one** summary to Slack and/or Teams (if a webhook is set), with the PIN if you chose that. Every window is swiftDialog.

**Where the PIN goes.** It is never shown in a window, the policy log or the log file.

| Setting | The PIN also goes to |
|:--|:--|
| `SCRIPT_SLACK_INCLUDE_PIN=yes` | Slack |
| `SCRIPT_TEAMS_INCLUDE_PIN=yes` | Microsoft Teams |
| `SCRIPT_PIN_EA_ID=<ID>` | A text extension attribute |

With none set (default), the PIN stays in Jamf only, in the command history of the Mac.

**Jamf may clear command history after its log flush**, so the PIN can disappear from Jamf. Use Slack, Teams or the extension attribute to keep it. See [PIN extension attribute](#pin-extension-attribute).

## Screenshots

| Enter the serial number | Check the Mac and confirm | Result |
|:--:|:--:|:--:|
| ![Serial number window](screenshots/Lock1.png) | ![Confirm window](screenshots/Lock2.png) | ![Done window](screenshots/Success.png) |

| Slack message | Microsoft Teams message |
|:--:|:--:|
| ![Slack message](screenshots/Slack.png) | ![Teams card](screenshots/Teams.png) |

The messages show a PIN because `SCRIPT_SLACK_INCLUDE_PIN` and `SCRIPT_TEAMS_INCLUDE_PIN` were `yes`. Both default to `no`.

## Quick start

1. In Jamf Pro, create an API role with the privileges in [Requirements](#requirements) and an API client that uses it.
2. Optional: create a Slack incoming webhook for a private channel ([Jamf-Pro-Slack-Notifications](../Jamf-Pro-Slack-Notifications/) shows how), and/or a [PIN extension attribute](#pin-extension-attribute).
3. Add the script under *Settings > Computer Management > Scripts*. Keep `SCRIPT_DRY_RUN="yes"` for now.
4. Create a policy with the script. Trigger: **Self Service** only. Frequency: **Ongoing**. Set parameters 4 to 6, 7 if you use Slack and 8 if you use Teams.
5. Scope it to the admin and technician Macs **and** limit it to their user group.
6. **Test in a Jamf Pro sandbox (non-production) first**, on a spare Mac. Then set `SCRIPT_DRY_RUN="no"`.

## Requirements

| Item | Requirement |
|---|---|
| Jamf Pro | An API client whose role has: **Read Computers**, **View MDM command information in Jamf Pro API**, **Send Computer Remote Lock Command**, and **Update Computers** only if you use the extension attribute (confirm the names in your Jamf version) |
| Admin or technician Mac | macOS 15 Sequoia or later, a logged-in user, [swiftDialog](https://swiftdialog.app/) at `/usr/local/bin/dialog`, network access to Jamf Pro and `hooks.slack.com` |
| Mac to lock | Enrolled and MDM managed in Jamf Pro. Online, or the command queues. |
| Slack (optional) | An incoming webhook URL (`hooks.slack.com` or GovSlack) |
| Teams (optional) | A Microsoft Teams / Power Automate webhook URL (`https://`), and network access to its host |

## Configuration

### Policy parameters

| # | Setting | Notes |
|---|---|---|
| 4 | Jamf Pro URL | `https://yourorg.jamfcloud.com` |
| 5 | API Client ID | |
| 6 | API Client secret | Visible in policy logs. Use a limited role. |
| 7 | Slack webhook URL | Optional. `https://hooks.slack.com/services/<T>/<B>/<token>`. Empty = no Slack. Visible in policy logs. |
| 8 | Microsoft Teams webhook URL | Optional. Empty = no Teams. Visible in policy logs. |

Use your own values, never the examples. Parameters 9 and above are not used. Each parameter falls back to a `SCRIPT_` variable (`SCRIPT_JAMF_URL`, `SCRIPT_CLIENT_ID`, `SCRIPT_CLIENT_SECRET`, `SCRIPT_SLACK_WEBHOOK_URL`, `SCRIPT_TEAMS_WEBHOOK_URL`). A policy parameter wins when set. Never commit a real secret or webhook.

### Script variables

| Variable | Default | Use |
|---|---|---|
| `SCRIPT_DRY_RUN` | `yes` | `yes` = show details only (nothing locked, nothing posted to Slack or Teams). `no` = make changes. |
| `SCRIPT_SLACK_INCLUDE_PIN` | `no` | `yes` = also post the unlock PIN to Slack (needs the webhook). `no` = Slack never sees the PIN. |
| `SCRIPT_TEAMS_INCLUDE_PIN` | `no` | `yes` = also post the unlock PIN to Teams (needs the webhook). `no` = Teams never sees the PIN. |
| `SCRIPT_PIN_EA_ID` | empty | Numeric ID of a text extension attribute **you created**. The PIN is saved there. Empty = off. |
| `SCRIPT_LOCK_MESSAGE` | "This Mac has been locked by IT. Contact the IT Service Desk." | Shown on the lock screen (1-200 characters) |
| `SCRIPT_LOCK_PHONE` | empty | Optional phone number on the lock screen |
| `SCRIPT_WAIT_SECONDS` | `120` | Seconds to wait for the Mac to confirm (10-120) |
| `SCRIPT_ICON` | `SF=lock.laptopcomputer,color=orange,weight=bold,animation=variable.iterative` | File path, `https://` URL or `SF=symbol`, with optional `colour` and `colour2` for a gradient ([swiftDialog icons](https://swiftdialog.app/basic-use/icon/)). Empty = info icon. |
| `SCRIPT_DIALOG_TITLE` | `Lock Mac` | Window title |
| `SCRIPT_SUPPORT_CONTACT` | empty | Added to error windows |
| `SCRIPT_PROMPT_TIMEOUT` | `300` | Seconds before an unanswered question window closes with nothing changed (`0` = none) |
| `SCRIPT_LOG_DIR` | empty (`~/Library/Logs`) | Log folder |

## Slack message

One message per run, sent at the end (nothing is posted before the lock):

| Outcome | Colour | Header |
|---|---|---|
| Mac confirmed the lock | Green | Mac locked |
| Mac did not reply | Orange | Mac did not reply - lock queued in Jamf |
| Jamf rejected the lock, or anything failed | Red | Lock FAILED (no PIN is included) |
| The lock may have been sent but was not confirmed | Red | Lock not confirmed - check Jamf (PIN included if chosen, as it may still apply) |

It shows serial, computer name, model, user, email and who triggered the run. With `SCRIPT_SLACK_INCLUDE_PIN=yes` the PIN is in that message, never in the notification preview text. Use a **private channel** whose members may see the user's name and email (and the PIN, if included). The Slack post happens after the lock is sent, so if Slack refuses it the lock still stands and the PIN is kept in the extension attribute (if set) and Jamf's command history. The window says where the PIN really went.

## Microsoft Teams message

With a Teams webhook set, one card is posted per run, with the same outcomes and details as Slack. The PIN is included only with `SCRIPT_TEAMS_INCLUDE_PIN=yes`. Use a **private channel**. A Power Automate webhook can accept a request and still fail to post it, so check the channel during testing.

## Security

- **The PIN unlocks the Mac.** Keep `SCRIPT_SLACK_INCLUDE_PIN` and `SCRIPT_TEAMS_INCLUDE_PIN` at `no` unless the channel is as tightly controlled as a password vault. Chat history is searchable and retained. Anyone who can read computer inventory can read the extension attribute, with no audit trail.
- **Saved after the lock is accepted:** if Jamf rejects the command, no PIN is saved anywhere. If the extension attribute or Slack then fails, the PIN is still in Jamf's command history, and the window and log say so.
- **PIN handling:** it is made from `/dev/urandom`, sent to Jamf, Slack and Teams from private temp files (not the command line), and removed when the script ends.
- **Secrets:** the client secret goes to `curl` from a private file and the token on stdin. Policy parameters (including the webhook URLs) show in Jamf policy logs, so rotate them if exposed.
- **Who can run it:** control it with the policy scope and user groups. It can lock any managed Mac in Jamf Pro.

## PIN extension attribute

The script does **not** create the extension attribute. Create it once in Jamf Pro (*Settings > Computer Management > Extension Attributes*):

| Setting | Value |
|:--|:--|
| Data Type | String |
| Input Type | Text |
| Enabled | Yes |

Put its numeric ID in `SCRIPT_PIN_EA_ID`. It is usually the `id=` in the address when you open the extension attribute in Jamf Pro (confirm in your tenant). Before asking to confirm, the script checks the Mac's record has an extension attribute with that ID, enabled, as a text field. If not, it stops and changes nothing. The value is saved as `123456 | 2026-11-12 10:15`. It is replaced on the next lock of the same Mac. If the Mac later reports the lock as failed, the value is replaced with `Lock failed <date> - no PIN`.

## Logging

Everything goes to the Jamf policy log and, with timestamps, to `~/Library/Logs/lock-device-by-serial.log` of the logged-in user (mode `600`, one old copy kept past 1 MB). It records who ran it, the serial and Mac details, the command id and state, and a final `RESULT:` line. It never records the secret, token, webhook URL or PIN. It holds the username of the locked Mac's owner, so handle it under your retention policy.

## Testing

`bash -n` and ShellCheck pass. **This script has not been run** against a real Jamf Pro tenant, a real Slack or Teams webhook or on-screen swiftDialog. **Test in a Jamf Pro sandbox first.**

1. Dry run: check the details window and that nothing reaches Slack.
2. Real run on an **online** spare Mac, with `SCRIPT_SLACK_INCLUDE_PIN=no` and no extension attribute: confirm the Mac locks, find the PIN in Jamf's command history and unlock with it. Confirm Slack has no PIN. Then repeat with `yes`, with `SCRIPT_PIN_EA_ID` set (check the value on the record), and with both.
3. Real run on an **offline** spare Mac: confirm the lock queues and applies when it connects.
4. `SCRIPT_SLACK_INCLUDE_PIN=yes` with a wrong webhook: confirm the Mac still locks and the window says the PIN was not saved to Slack.
5. Lock an offline spare Mac, then run again on it: confirm the second run stops with "already queued" and the first PIN is unchanged.
6. Wrong ID, or a disabled extension attribute: confirm the script stops before the confirm window (a disabled one may be reported as not found).
7. Wrong API privileges: confirm the error is clear, no PIN is saved, and Slack (if set) gets the red message.

## APIs used

Checked on developer.jamf.com on 2026-12-18 (API version 11.35.0): the endpoints below exist and are not marked deprecated, except that the page for `POST /api/v1/oauth/token` returned 404 and could not be re-checked (last confirmed 2026-11-30). `computers-inventory` v4 is the current version (v1-v3 deprecated). The tenant's own Jamf Pro version could not be read without a login.

| API | Used for | Role privilege |
|---|---|---|
| `POST /api/v1/oauth/token` | Access token (client credentials) | None |
| `GET /api/v4/computers-inventory` | Find the Mac by serial, read details, management ID and extension attributes | Read Computers |
| `PATCH /api/v4/computers-inventory-detail/{id}` | Save the PIN to the extension attribute (only with `SCRIPT_PIN_EA_ID`) | Update Computers |
| `POST /api/v2/mdm/commands` | `DEVICE_LOCK` with `pin`, `message`, `phoneNumber` | Send Computer Remote Lock Command |
| `GET /api/v2/mdm/commands` | State of the lock command | View MDM command information in Jamf Pro API |
| `POST /api/v1/auth/invalidate-token` | End the token | None |

The `POST /api/v2/mdm/commands` page does not say what the returned `id` is, so the script tracks the command by `uuid` with a fallback. It is never retried, so the lock is not sent twice. The page does not state the lock PIN length (the erase command's PIN is documented as 6 characters, so 6 digits is used) or the behaviour on macOS, so **confirm both in your tenant**.

For the `PATCH` call, the ID you set is checked against the `extensionAttributes` of the inventory call above (`section=EXTENSION_ATTRIBUTES`). The page shows no example body, so `{"extensionAttributes":[{"definitionId":"<id>","values":["<text>"]}]}` follows the schema (`definitionId` string, `values` array of strings, reply 204) and **must be tested in your sandbox**. The v1 forms and `view-device-lock-pin` are deprecated (2025-06-30) and not used.

## Limitations

- One serial number per run.
- Only one lock can be queued per Mac. A second run stops while Jamf shows the first as pending (checked before the confirm window and again before sending). Different Macs can be locked at the same time.
- Duplicate serial records stop the script (delete the stale record in Jamf first).
- It needs a logged-in user on the admin's or technician's Mac.
- The script confirms Jamf accepted the lock, and that the Mac acknowledged it if it replied. It cannot unlock the Mac. The saved PIN does that.
- If Jamf accepts the lock but the Mac then reports it failed, the extension attribute is overwritten and Slack gets a red message without a PIN.

## References

- [Jamf Pro API: MDM commands](https://developer.jamf.com/jamf-pro/reference/post_v2-mdm-commands)
- [swiftDialog documentation](https://swiftdialog.app/)
- [Jamf-Pro-Recovery-Lock-Clear-and-Erase](../Jamf-Pro-Recovery-Lock-Clear-and-Erase/) (same window flow)

<p align="center">
  <a href="https://www.linkedin.com/in/bewithkarthi/">Karthikeyan Marappan</a>
</p>
