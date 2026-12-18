#!/bin/bash

# Locks a Mac picked by serial number (Jamf MDM DEVICE_LOCK). Optionally posts Slack
# and Microsoft Teams messages, and keeps the unlock PIN in Slack (SCRIPT_SLACK_INCLUDE_PIN=yes),
# Teams (SCRIPT_TEAMS_INCLUDE_PIN=yes), a text extension attribute on the computer record
# (SCRIPT_PIN_EA_ID), or any mix of them.
# Runs from a Jamf Self Service policy on a tech's Mac. Windows use swiftDialog.
# Author: Karthikeyan Marappan
#
# The tech enters the serial twice, checks the Mac's details and types LOCK. The script
# makes a random 6-digit PIN and sends the lock. Only once Jamf has accepted the lock command
# (so it will run now or when the Mac connects) is the PIN saved to the extension attribute.
# If Jamf rejects the command, no PIN is saved. Slack and Teams each get ONE summary message
# at the end (locked, queued or failed), with the PIN only if its INCLUDE_PIN setting is yes.
# With no place chosen, the PIN stays in Jamf only (command history, which Jamf may flush).
# The extension attribute is NOT created by this script. Create it yourself in Jamf Pro
# (Data Type String, Input Type Text, enabled) and put its numeric ID in SCRIPT_PIN_EA_ID.
# The PIN is never shown in a window, the policy log or the log file. If the Mac is
# offline the lock is queued in Jamf.
#
# Policy parameters (each falls back to the SCRIPT_ variable below):
#   4  Jamf Pro URL, https://yourorg.jamfcloud.com
#   5  API client ID
#   6  API client secret (shows in policy logs, use a limited role)
#   7  Slack webhook URL (optional, no URL = no Slack messages. It shows in policy logs.)
#   8  Microsoft Teams webhook URL (optional, no URL = no Teams messages. It shows in policy logs.)
# The dry run, Slack and Teams PIN, lock message, phone number, wait time and icon are script variables only.
#
# API client privileges: Read Computers, View MDM command information in Jamf Pro
# API, Send Computer Remote Lock Command, and Update Computers only if SCRIPT_PIN_EA_ID
# is set (confirm the names in your Jamf version).
# Needs a logged-in user and swiftDialog.

SCRIPT_NAME="lock-device-by-serial.sh"
SCRIPT_VERSION="1.1.1"

set -euo pipefail
umask 077

echo "$SCRIPT_NAME - $SCRIPT_VERSION"

# Settings. Policy parameters win where there is one. Never commit a real client secret or webhook.
SCRIPT_JAMF_URL=""          # parameter 4
SCRIPT_CLIENT_ID=""         # parameter 5
SCRIPT_CLIENT_SECRET=""     # parameter 6
SCRIPT_SLACK_WEBHOOK_URL="" # parameter 7 (optional)
SCRIPT_SLACK_INCLUDE_PIN="no" # yes = also post the unlock PIN to Slack (needs the webhook), no = Slack never sees the PIN
SCRIPT_TEAMS_WEBHOOK_URL=""  # parameter 8 (optional)
SCRIPT_TEAMS_INCLUDE_PIN="no"  # yes = also post the unlock PIN to Teams (needs the webhook), no = Teams never sees the PIN
SCRIPT_PIN_EA_ID=""         # numeric ID of a text extension attribute you created, the PIN is saved there (empty = off)
SCRIPT_DRY_RUN="yes"        # yes = details only, no = make changes (script only)
SCRIPT_LOCK_MESSAGE="This Mac has been locked by IT. Contact the IT Service Desk."  # shown on the lock screen
SCRIPT_LOCK_PHONE=""        # optional phone number shown on the lock screen
SCRIPT_WAIT_SECONDS="120"   # seconds to wait for the Mac to confirm, 10-120
SCRIPT_ICON="SF=lock.laptopcomputer,color=orange,weight=bold,animation=variable.iterative" # icon: file path, https:// URL or SF=symbol (colour, colour2 = gradient)

# Organisation settings (no policy parameter)
SCRIPT_DIALOG_TITLE="Lock Mac"
SCRIPT_SUPPORT_CONTACT=""   # added to error windows, e.g. "IT Service Desk"
SCRIPT_DIALOG_BIN="/usr/local/bin/dialog"
SCRIPT_DOCK_ICON=""         # Dock icon: file path or https:// URL (empty = swiftDialog's own icon)
SCRIPT_LOG_DIR=""           # empty = ~/Library/Logs of the logged-in tech
SCRIPT_PROMPT_TIMEOUT="300" # seconds before an unanswered window closes, nothing changed (0 = no timeout)

JAMF_URL="${4:-$SCRIPT_JAMF_URL}"
JAMF_URL="${JAMF_URL%/}"
CLIENT_ID="${5:-$SCRIPT_CLIENT_ID}"
CLIENT_SECRET="${6:-$SCRIPT_CLIENT_SECRET}"
SLACK_URL="${7:-$SCRIPT_SLACK_WEBHOOK_URL}"
SLACK_INCLUDE_PIN="$SCRIPT_SLACK_INCLUDE_PIN"
TEAMS_URL="${8:-$SCRIPT_TEAMS_WEBHOOK_URL}"
TEAMS_INCLUDE_PIN="$SCRIPT_TEAMS_INCLUDE_PIN"
EA_ID="$SCRIPT_PIN_EA_ID"
DRY_RUN="$SCRIPT_DRY_RUN"
[[ "$DRY_RUN" == "no" ]] || DRY_RUN="yes"
LOCK_MESSAGE="$SCRIPT_LOCK_MESSAGE"
LOCK_PHONE="$SCRIPT_LOCK_PHONE"
WAIT_SECONDS="$SCRIPT_WAIT_SECONDS"
ICON="${SCRIPT_ICON:-info}"

TITLE="$SCRIPT_DIALOG_TITLE"
WARN="orange"   # warning text colour
DOCK_ARGS=(--showdockicon)
[[ -z "$SCRIPT_DOCK_ICON" ]] || DOCK_ARGS+=(--dockicon "$SCRIPT_DOCK_ICON")
DIALOG="$SCRIPT_DIALOG_BIN"
PROMPT_TIMEOUT="$SCRIPT_PROMPT_TIMEOUT"
WIDTH=780
POLL=15   # seconds between checks of the command state
TICK=5    # seconds between progress window updates

echo "Settings: policy parameters 4-8, else script variables (values not shown). DRY_RUN=$DRY_RUN"

# --- Logged-in user and log file -------------------------------------------------
# Policies run as root, so windows and the log file belong to the logged-in user.
consoleUser=$(stat -f '%Su' /dev/console)
consoleUid=$(stat -f '%u' /dev/console)
haveUser="no"
if [[ -n "$consoleUser" && "$consoleUser" != "root" && "$consoleUser" != "loginwindow" ]]; then
	haveUser="yes"
fi

techSerial=$(/usr/sbin/ioreg -c IOPlatformExpertDevice -d 2 | /usr/bin/awk -F'"' '/IOPlatformSerialNumber/ {print $4; exit}' || true)

runAsUser() { launchctl asuser "$consoleUid" /usr/bin/sudo -u "$consoleUser" "$@"; }

# The log lives in the tech's ~/Library/Logs. It is created and written as the tech,
# never as root, so a symlink there cannot make root write somewhere else.
LOG_FILE=""
setupLog() {
	[[ "$haveUser" == "yes" ]] || return 0
	local home dir
	home=$(dscl . -read "/Users/$consoleUser" NFSHomeDirectory 2>/dev/null | sed 's/^NFSHomeDirectory: //')
	dir="${SCRIPT_LOG_DIR:-${home:-/Users/$consoleUser}/Library/Logs}"
	LOG_FILE="$dir/lock-device-by-serial.log"
	if [[ -L "$dir" || -L "$LOG_FILE" ]]; then
		echo "WARNING: the log folder or file is a symlink, so there is no log file."
		LOG_FILE=""
		return 0
	fi
	[[ -d "$dir" ]] || runAsUser /bin/mkdir -p "$dir" 2>/dev/null || true
	# keep one old copy once the log passes 1 MB
	if [[ -f "$LOG_FILE" && $(stat -f '%z' "$LOG_FILE") -gt 1048576 ]]; then
		runAsUser /bin/mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null || true
	fi
	if runAsUser /usr/bin/touch "$LOG_FILE" 2>/dev/null; then
		runAsUser /bin/chmod 600 "$LOG_FILE" 2>/dev/null || true
	else
		echo "WARNING: can't write $LOG_FILE, so there is no log file."
		LOG_FILE=""
	fi
}

# log TEXT: prints to the policy log and adds a timestamped line to the log file.
# The secret, tokens, webhook URL and the lock PIN are never logged.
log() {
	echo "$*"
	if [[ -n "$LOG_FILE" ]]; then
		printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | runAsUser /usr/bin/tee -a "$LOG_FILE" >/dev/null || true
	fi
}

setupLog
log "Run started by $consoleUser on $(hostname) (serial ${techSerial:-unknown}), $SCRIPT_NAME $SCRIPT_VERSION, DRY_RUN=$DRY_RUN"

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lock-device.XXXXXX")
# The progress window reads its command file as the tech, so it sits in a folder
# the tech can read. Nothing sensitive goes in it.
DIALOG_DIR=$(mktemp -d /private/tmp/lock-device-dialog.XXXXXX)
chmod 755 "$DIALOG_DIR"
CMD_FILE="$DIALOG_DIR/commands.txt"
PROGRESS_PID=""
token=""

# --- Windows -------------------------------------------------------------------
# Text goes to swiftDialog as arguments, so nothing from Jamf can run as code.
# \n in a message is a line break, :orange[text] is coloured text.

# notify MESSAGE [ICON]: one OK window, falls back to an AppleScript alert.
notify() {
	[[ "$haveUser" == "yes" ]] || return 0
	local icon="${2:-info}"
	[[ "$icon" != "info" ]] || icon="$ICON"
	if [[ -x "$DIALOG" ]]; then
		runAsUser "$DIALOG" --title "${WIN_TITLE:-$TITLE}" --message "$1" --icon "$icon" \
			--titlefont size=20 --messagefont size=13 --button1text "OK" \
			--ontop "${DOCK_ARGS[@]}" --moveable --width "$WIDTH" --height 380 >/dev/null 2>&1 || true
	else
		runAsUser /usr/bin/osascript -e 'on run argv' \
			-e 'display dialog (item 1 of argv) with title (item 2 of argv) buttons {"OK"} default button "OK"' \
			-e 'end run' -- "$1" "$TITLE" >/dev/null 2>&1 || true
	fi
}

# dialogJson HEIGHT ARGS...: shows a window, saves what the tech entered in
# $WORK_DIR/dlg.json and sets DLG_RC (0 = main button, 4 = timed out, else
# cancelled). The countdown (--timer) stops a window sitting open forever.
dialogJson() {
	local height="$1" timer=()
	shift
	((PROMPT_TIMEOUT == 0)) || timer=(--timer "$PROMPT_TIMEOUT")
	DLG_RC=0
	runAsUser "$DIALOG" "$@" --title "${WIN_TITLE:-$TITLE}" --titlefont size=20 --messagefont size=13 \
		"${DOCK_ARGS[@]}" --moveable --width "$WIDTH" --height "$height" --json ${timer[@]+"${timer[@]}"} \
		> "$WORK_DIR/dlg.json" 2>/dev/null || DLG_RC=$?
}

# stops quietly when the window was cancelled or timed out
exitUnlessContinued() {
	[[ "$DLG_RC" == "0" ]] && return 0
	WIN_TITLE=""
	if [[ "$DLG_RC" == "4" ]]; then
		log "Timed out waiting for the technician. Nothing was changed."
	else
		log "Cancelled. Nothing was changed."
	fi
	exit 0
}

# dialogField NAME LABEL: a value the tech entered, found by name, then by label.
dialogField() {
	local v
	v=$(plutil -extract "$1" raw -o - "$WORK_DIR/dlg.json" 2>/dev/null || true)
	[[ -n "$v" ]] || v=$(plutil -extract "$2" raw -o - "$WORK_DIR/dlg.json" 2>/dev/null || true)
	printf '%s' "$v"
}

# Progress window, updated through its command file. No Cancel button: the button
# turns into Done at the end. Only the final windows are on top.
dlgCmd() { echo "$1" >> "$CMD_FILE" 2>/dev/null || true; }
progressAlive() { [[ -n "$PROGRESS_PID" ]] && kill -0 "$PROGRESS_PID" 2>/dev/null; }
STEP_LOCK="Lock the Mac"
setStep() { dlgCmd "listitem: title: $1, status: $2, statustext: $3"; }
mmss() { printf '%02d:%02d' $(($1 / 60)) $(($1 % 60)); }
infoLive() { dlgCmd "infobox: ### Status<br><br>**Lock:** $1<br><br>**Waited:** $2 of $(mmss "$WAIT_SECONDS")"; }

# startProgress MESSAGE
startProgress() {
	: > "$CMD_FILE"
	chmod 666 "$CMD_FILE"
	runAsUser "$DIALOG" --title "$TITLE" --message "$1" --icon "$ICON" \
		--titlefont size=20 --messagefont size=13 \
		--infobox "### Status<br><br>**Lock:** sending<br><br>**Waited:** 00:00 of $(mmss "$WAIT_SECONDS")" --infoboxwidth 230 \
		--listitem "$STEP_LOCK" \
		--progress 100 --progresstext "Starting..." --button1text "Please wait..." \
		--commandfile "$CMD_FILE" "${DOCK_ARGS[@]}" --moveable --width "$WIDTH" --height 520 >/dev/null 2>&1 &
	PROGRESS_PID=$!
	sleep 2   # let the window open before sending commands
	dlgCmd "button1: disable"
	setStep "$STEP_LOCK" wait "Waiting for the Mac"
}

stopProgress() {
	if [[ -n "$PROGRESS_PID" ]]; then
		dlgCmd "quit:"
		sleep 1
		PROGRESS_PID=""
	fi
}

# finishWindow TITLE ICON MESSAGE: closes the progress window and shows the result in
# a new window with no timeout, on top until Done is clicked.
finishWindow() {
	local icon="$2"
	[[ "$icon" != "info" ]] || icon="$ICON"
	stopProgress
	runAsUser "$DIALOG" --title "$1" --message "$3" --icon "$icon" \
		--titlefont size=20 --messagefont size=13 --button1text "Done" \
		--ontop "${DOCK_ARGS[@]}" --moveable --width "$WIDTH" --height 460 >/dev/null 2>&1 || true
}

# --- Cleanup and errors --------------------------------------------------------
invalidateToken() {
	[[ -n "$1" ]] || return 0
	printf 'header = "Authorization: Bearer %s"\n' "$1" |
		curl -s -o /dev/null --config - -X POST "$JAMF_URL/api/v1/auth/invalidate-token" || true
}

cleanup() {
	stopProgress
	invalidateToken "$token"
	# WORK_DIR can hold the PIN (request files), so it is always removed
	rm -rf "$WORK_DIR" "$DIALOG_DIR"
}
trap cleanup EXIT

# --- Slack ----------------------------------------------------------------------
# jsonEscape VALUE: escapes a value for a JSON string. Same function as in
# Jamf-Pro-Slack-Notifications.
jsonEscape() {
	local value="$1" escaped="" character code
	local LC_CTYPE=C
	while [[ -n "$value" ]]; do
		character=${value%"${value#?}"}
		value=${value#?}
		# shellcheck disable=SC1003
		case "$character" in
			'"') escaped+='\"' ;;
			$'\\') escaped+='\\' ;;
			$'\b') escaped+='\b' ;;
			$'\f') escaped+='\f' ;;
			$'\n') escaped+='\n' ;;
			$'\r') escaped+='\r' ;;
			$'\t') escaped+='\t' ;;
			*)
				# bash 3.2 reads bytes >= 0x80 as negative numbers, so mask them
				printf -v code '%d' "'$character"
				((code &= 0xFF))
				if ((code < 32)); then printf -v character '\\u%04x' "$code"; fi
				escaped+="$character"
				;;
		esac
	done
	printf '%s' "$escaped"
}

# Slack mrkdwn treats & < > as markup (<!channel> would ping people), so escape them.
slackText() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
slackField() { printf '{"type":"mrkdwn","text":"*%s*\\n%s"}' "$1" "$(jsonEscape "$(slackText "$2")")"; }

slackSerial=""
slackName=""
slackModel=""
slackUserName=""
slackEmail=""

# slackPost COLOUR EMOJI TITLE STATUS [PIN] [PROBLEM]: posts one Block Kit message.
# Returns 0 only when Slack accepted it. The payload goes to curl from a private file
# and the webhook URL on stdin, so the PIN and URL never reach the process list or logs.
slackPost() {
	[[ -n "$SLACK_URL" ]] || return 0   # Slack is optional
	local colour="$1" emoji="$2" title="$3" status="$4" pin="${5:-}" problem="${6:-}"
	local fields blocks payload rc=0
	fields="$(slackField "Serial" "$slackSerial"),$(slackField "Computer name" "$slackName"),$(slackField "Model" "$slackModel"),$(slackField "User" "$slackUserName"),$(slackField "Email" "$slackEmail"),$(slackField "Status" "$status")"
	blocks="{\"type\":\"header\",\"text\":{\"type\":\"plain_text\",\"text\":\"$emoji $(jsonEscape "$title")\",\"emoji\":true}}"
	blocks+=",{\"type\":\"section\",\"fields\":[$fields]}"
	if [[ -n "$pin" ]]; then
		# the PIN is digits only (checked where it is made), so it needs no escaping
		blocks+=",{\"type\":\"section\",\"text\":{\"type\":\"mrkdwn\",\"text\":\"*Unlock PIN*\\n\`$pin\`\"}}"
	fi
	if [[ -n "$problem" ]]; then
		blocks+=",{\"type\":\"section\",\"text\":{\"type\":\"mrkdwn\",\"text\":\"*Problem*\\n$(jsonEscape "$(slackText "$problem")")\"}}"
	fi
	blocks+=",{\"type\":\"context\",\"elements\":[{\"type\":\"mrkdwn\",\"text\":\"Triggered by *$(jsonEscape "$(slackText "$consoleUser")")* from Mac $(jsonEscape "$(slackText "${techSerial:-unknown}")") | $(jsonEscape "$SCRIPT_NAME") $SCRIPT_VERSION\"}]}"
	# the notification text never holds the PIN (it appears in Slack notifications)
	payload="{\"text\":\"$(jsonEscape "$title")\",\"attachments\":[{\"color\":\"$colour\",\"blocks\":[$blocks]}]}"
	printf '%s' "$payload" > "$WORK_DIR/slack.json"
	printf 'url = "%s"\n' "$SLACK_URL" | curl --silent --fail --connect-timeout 5 --max-time 10 \
		--config - -X POST -H 'Content-type: application/json' --data @"$WORK_DIR/slack.json" >/dev/null 2>&1 || rc=$?
	rm -f "$WORK_DIR/slack.json"
	if ((rc == 0)); then
		log "Slack message sent: $title"
	else
		log "WARNING: could not send the Slack message: $title"
	fi
	return "$rc"
}

# teamsPost TITLE STATUS [PIN] [PROBLEM]: posts one Adaptive Card to a Microsoft Teams
# (Power Automate) webhook. Returns 0 only when the webhook accepted it. As for Slack, the
# payload is sent from a private file and the URL on stdin, so neither reaches the process list.
teamsFact() { printf '{"title":"%s","value":"%s"}' "$1" "$(jsonEscape "$2")"; }
teamsText() { printf '{"type":"TextBlock","wrap":true,%s"text":"%s"}' "$1" "$(jsonEscape "$2")"; }

teamsPost() {
	[[ -n "$TEAMS_URL" ]] || return 0   # Teams is optional
	local title="$1" status="$2" pin="${3:-}" problem="${4:-}"
	local facts body rc=0
	facts="$(teamsFact "Serial" "$slackSerial"),$(teamsFact "Computer name" "$slackName"),$(teamsFact "Model" "$slackModel"),$(teamsFact "User" "$slackUserName"),$(teamsFact "Email" "$slackEmail"),$(teamsFact "Status" "$status")"
	body="$(teamsText '"size":"Large","weight":"Bolder",' "$title"),{\"type\":\"FactSet\",\"facts\":[$facts]}"
	[[ -z "$pin" ]] || body+=",$(teamsText '"weight":"Bolder",' "Unlock PIN: $pin")"
	[[ -z "$problem" ]] || body+=",$(teamsText '"color":"Attention",' "Problem: $problem")"
	body+=",$(teamsText '"size":"Small","isSubtle":true,' "Triggered by $consoleUser from Mac ${techSerial:-unknown} | $SCRIPT_NAME $SCRIPT_VERSION")"
	printf '{"type":"message","attachments":[{"contentType":"application/vnd.microsoft.card.adaptive","content":{"type":"AdaptiveCard","version":"1.4","body":[%s]}}]}' "$body" > "$WORK_DIR/teams.json"
	printf 'url = "%s"\n' "$TEAMS_URL" | curl --silent --fail --connect-timeout 5 --max-time 10 \
		--config - -X POST -H 'Content-Type: application/json' --data @"$WORK_DIR/teams.json" >/dev/null 2>&1 || rc=$?
	rm -f "$WORK_DIR/teams.json"
	if ((rc == 0)); then
		log "Microsoft Teams message sent: $title"
	else
		log "WARNING: could not send the Microsoft Teams message: $title"
	fi
	return "$rc"
}

# plain MESSAGE: the message without window markup, for the logs, Slack and Teams.
plain() { printf '%s' "${1//\\n/ }" | sed -E 's/:[a-z]+\[([^]]*)\]/\1/g; s/\*\*//g'; }

# lockRequested: set once the tech confirmed. A failure after that is reported to Slack
# and Teams (if on) as the one summary message. pinLive is "yes" only after Jamf accepted the lock
# command and until it is known to have failed. While it is yes the PIN may still unlock
# the Mac, so a "not confirmed" message carries it. Otherwise no PIN is sent.
lockRequested="no"
failPosted="no"
pinLive="no"
fail() {
	log "ERROR: $(plain "$1")"
	if [[ "$lockRequested" == "yes" && "$failPosted" == "no" ]]; then
		failPosted="yes"
		if [[ "$pinLive" == "yes" ]]; then
			slackPost "#FF0000" ":x:" "Lock not confirmed - check Jamf" "Not confirmed. The lock may still run, so the PIN may apply." "$([[ "$pinInSlack" == "yes" ]] && printf '%s' "$lockPin")" "$(plain "$1")" || true
			teamsPost "Lock not confirmed - check Jamf" "Not confirmed. The lock may still run, so the PIN may apply." "$([[ "$pinInTeams" == "yes" ]] && printf '%s' "$lockPin")" "$(plain "$1")" || true
		else
			slackPost "#FF0000" ":x:" "Lock FAILED" "Failed. No PIN was saved." "" "$(plain "$1")" || true
			teamsPost "Lock FAILED" "Failed. No PIN was saved." "" "$(plain "$1")" || true
		fi
	fi
	stopProgress
	WIN_TITLE="Something went wrong"
	notify "$1${SCRIPT_SUPPORT_CONTACT:+\n\nNeed help? $SCRIPT_SUPPORT_CONTACT}" caution
	exit 1
}

# --- Check the settings ----------------------------------------------------------
[[ "$haveUser" == "yes" ]] || fail "Nobody is logged in to the Mac, so the windows can't be shown."
[[ -x "$DIALOG" ]] || fail "swiftDialog was not found at $DIALOG. Install it and run this again."
[[ "$JAMF_URL" == https://* ]] || fail "Policy parameter 4 (or SCRIPT_JAMF_URL) must be the Jamf Pro URL starting with https://"
[[ -n "$CLIENT_ID" && -n "$CLIENT_SECRET" ]] || fail "Policy parameters 5 and 6 (or SCRIPT_CLIENT_ID and SCRIPT_CLIENT_SECRET) are required."
# Slack is optional. An invalid URL turns Slack off, it does not stop the run.
if [[ -n "$SLACK_URL" && ! "$SLACK_URL" =~ ^https://hooks\.(slack\.com|slack-gov\.com)/services/[^/]+/[^/]+/[^/]+$ ]]; then
	log "WARNING: the Slack webhook URL is not valid, so there are no Slack messages."
	SLACK_URL=""
fi
[[ "$SLACK_INCLUDE_PIN" == "yes" || "$SLACK_INCLUDE_PIN" == "no" ]] || fail "SCRIPT_SLACK_INCLUDE_PIN must be yes or no."
# the PIN goes to Slack only when Slack is on AND the tech's settings allow it
pinInSlack="no"
if [[ "$SLACK_INCLUDE_PIN" == "yes" ]]; then
	if [[ -n "$SLACK_URL" ]]; then
		pinInSlack="yes"
	else
		log "WARNING: SCRIPT_SLACK_INCLUDE_PIN is yes but there is no valid Slack webhook, so the PIN will NOT be posted to Slack."
	fi
fi
pinInEA="no"
if [[ -n "$EA_ID" ]]; then
	[[ "$EA_ID" =~ ^[0-9]{1,9}$ ]] || fail "SCRIPT_PIN_EA_ID must be the numeric ID of the extension attribute."
	pinInEA="yes"
fi
# Teams is optional too. Power Automate URLs vary, so only the basics are checked: https,
# and nothing that could break out of the quoted curl config line.
if [[ -n "$TEAMS_URL" && ! "$TEAMS_URL" =~ ^https://[^[:space:]\"\\]+$ ]]; then
	log "WARNING: the Microsoft Teams webhook URL is not valid, so there are no Teams messages."
	TEAMS_URL=""
fi
[[ "$TEAMS_INCLUDE_PIN" == "yes" || "$TEAMS_INCLUDE_PIN" == "no" ]] || fail "SCRIPT_TEAMS_INCLUDE_PIN must be yes or no."
pinInTeams="no"
if [[ "$TEAMS_INCLUDE_PIN" == "yes" ]]; then
	if [[ -n "$TEAMS_URL" ]]; then
		pinInTeams="yes"
	else
		log "WARNING: SCRIPT_TEAMS_INCLUDE_PIN is yes but there is no valid Teams webhook, so the PIN will NOT be posted to Teams."
	fi
fi
# where the PIN is kept, used in the windows and logs
pinPlace=""
if [[ "$pinInSlack" == "yes" && "$pinInEA" == "yes" ]]; then
	pinPlace="Slack and the extension attribute"
elif [[ "$pinInSlack" == "yes" ]]; then
	pinPlace="Slack"
elif [[ "$pinInEA" == "yes" ]]; then
	pinPlace="the extension attribute"
fi
if [[ "$pinInTeams" == "yes" ]]; then
	pinPlace="${pinPlace:+$pinPlace and }Teams"
fi
if [[ -n "$pinPlace" ]]; then
	pinWhere="The unlock PIN is saved to ${pinPlace}. It is not shown here."
else
	pinWhere="The unlock PIN is **not** saved anywhere or shown here. Get it from Jamf (command history for this Mac). :${WARN}[Jamf may clear history after its log flush.]"
fi
if [[ ! "$WAIT_SECONDS" =~ ^[0-9]+$ ]] || ((WAIT_SECONDS < 10 || WAIT_SECONDS > 120)); then
	fail "SCRIPT_WAIT_SECONDS must be a number from 10 to 120."
fi
if [[ ! "$PROMPT_TIMEOUT" =~ ^[0-9]+$ ]] || ((PROMPT_TIMEOUT != 0 && (PROMPT_TIMEOUT < 30 || PROMPT_TIMEOUT > 3600))); then
	fail "SCRIPT_PROMPT_TIMEOUT must be 0 (no timeout) or a number from 30 to 3600."
fi
[[ -n "$LOCK_MESSAGE" && ${#LOCK_MESSAGE} -le 200 ]] || fail "SCRIPT_LOCK_MESSAGE must be 1 to 200 characters."
[[ ${#LOCK_PHONE} -le 40 ]] || fail "SCRIPT_LOCK_PHONE must be 40 characters or fewer."

if ((WAIT_SECONDS % 60 == 0)); then
	waitText="$((WAIT_SECONDS / 60)) minute(s)"
else
	waitText="$WAIT_SECONDS seconds"
fi

# --- Window 1: serial number ---------------------------------------------------
dryNote=""
[[ "$DRY_RUN" == "yes" ]] && dryNote="**DRY RUN:** nothing will be changed, saved or sent to Slack or Teams. You will only see the Mac's details.\n\n"
if [[ -n "$pinPlace" ]]; then
	introEnd="locks a Mac that is managed in Jamf Pro and saves the unlock PIN to ${pinPlace}."
	stepPin="The Mac is locked, then the PIN is saved to ${pinPlace}"
	infoPin="The **unlock PIN is not shown here.** It is saved only to ${pinPlace}."
	nextPin="1. A random **PIN** is made.\n2. The Mac is **locked**.\n3. The PIN is saved to ${pinPlace}."
else
	introEnd="locks a Mac that is managed in Jamf Pro. The unlock PIN stays in Jamf."
	stepPin="The Mac is locked (the PIN stays in Jamf)"
	infoPin="The **unlock PIN is not shown here** and not sent anywhere. Get it from Jamf."
	nextPin="1. A random **PIN** is made (kept in Jamf only).\n2. The Mac is **locked**."
fi

# swiftDialog's "confirm" adds a second field that must match the first
serial=""
for attempt in 1 2; do
	WIN_TITLE="$TITLE"
	problem=""
	if ((attempt > 1)); then
		WIN_TITLE="Serial number not valid - try again"
		problem="**Please fix this:** :${WARN}[That serial number is not valid.]\n\n"
	fi
	dialogJson 460 \
		--message "${dryNote}${problem}This utility ${introEnd}\n\n| Step | What happens |\n|:--|:--|\n| 1 | Enter the serial number twice |\n| 2 | Check the Mac's details and type **LOCK** |\n| 3 | ${stepPin} (it must be online, or the lock is queued) |" \
		--icon "$ICON" \
		--infobox "### Before you start\n\n${infoPin}\n\nThe Mac is locked until someone enters the PIN." \
		--infoboxwidth 230 \
		--textfield "Serial number,required,confirm,name=serial,regex=^[A-Za-z0-9]+\$,regexerror=Letters and digits only" \
		--textfieldlivevalidation \
		--button1text "Continue" --button2text "Cancel"
	exitUnlessContinued
	entered=$(dialogField serial "Serial number" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
	if [[ "$entered" =~ ^[A-Z0-9]{8,14}$ ]]; then
		serial="$entered"
		break
	fi
done
WIN_TITLE=""
[[ -n "$serial" ]] || fail "The serial number was not valid. Nothing was changed."
log "Serial number entered: $serial"

# --- Jamf API --------------------------------------------------------------------
# The token stays in the main shell (never inside $(...)) so a renewed token is
# used everywhere. It is renewed at half its lifetime and again on a 401.
tokenTime=0
tokenLife=60
TOKEN_ERROR=""
getToken() {
	local st t old="$token" life
	printf '%s' "$CLIENT_SECRET" > "$WORK_DIR/secret"   # in a file, not on the command line
	st=$(curl -s -X POST "$JAMF_URL/api/v1/oauth/token" \
		--data-urlencode "client_id=$CLIENT_ID" \
		--data-urlencode "grant_type=client_credentials" \
		--data-urlencode "client_secret@$WORK_DIR/secret" \
		-o "$WORK_DIR/token.json" -w '%{http_code}') || st="000"
	if [[ ! "$st" =~ ^2 ]]; then TOKEN_ERROR="HTTP $st"; return 1; fi
	t=$(plutil -extract access_token raw "$WORK_DIR/token.json" 2>/dev/null || true)
	if [[ -z "$t" ]]; then TOKEN_ERROR="no access token returned"; return 1; fi
	token="$t"
	life=$(plutil -extract expires_in raw "$WORK_DIR/token.json" 2>/dev/null || true)
	[[ "$life" =~ ^[0-9]+$ ]] && tokenLife="$life" || tokenLife=60
	tokenTime=$SECONDS
	invalidateToken "$old"
}

# apiTry METHOD PATH [curl args]: sets API_STATUS, saves the reply in
# $WORK_DIR/out.json and never exits.
API_STATUS=""
apiTry() {
	local method="$1" path="$2" attempt retry=(--retry 2)
	shift 2
	# curl retries on timeouts and 5xx. A POST must not be retried: Jamf may already have
	# queued the lock, and a second DEVICE_LOCK would break tracking of the first.
	[[ "$method" != "POST" ]] || retry=()
	if ((SECONDS - tokenTime >= tokenLife / 2)); then
		getToken || echo "Could not renew the token early: $TOKEN_ERROR" >&2
	fi
	for attempt in 1 2; do
		# the token goes on stdin so it is not in the process list
		API_STATUS=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
			curl -s ${retry[@]+"${retry[@]}"} --config - -X "$method" "$JAMF_URL$path" \
				-H "Accept: application/json" "$@" \
				-o "$WORK_DIR/out.json" -w '%{http_code}') || API_STATUS="000"
		if [[ "$API_STATUS" == "401" && "$attempt" == "1" ]]; then
			echo "Token rejected (401), getting a new one..."
			getToken || { echo "Could not renew the token: $TOKEN_ERROR" >&2; return 0; }
			continue
		fi
		break
	done
}

STEP="contact Jamf Pro"
AFTER_FAIL_NOTE=""

value() { plutil -extract "$1" raw "$WORK_DIR/out.json" 2>/dev/null || true; }

# api METHOD PATH [curl args]: like apiTry, but stops with a readable message.
# Only the error reply is printed, never the request (which holds the PIN).
api() {
	local detail why
	apiTry "$@"
	[[ "$API_STATUS" =~ ^2 ]] && return 0
	cat "$WORK_DIR/out.json" >&2 2>/dev/null || true
	echo >&2
	# A timeout or server error on the lock POST doesn't tell us whether Jamf queued it,
	# so it is reported as "not confirmed" (with the PIN where chosen), never as "not sent".
	if [[ "$1" == "POST" && ( "$API_STATUS" == "000" || "$API_STATUS" == 5* ) ]]; then
		pinLive="yes"
		fail ":${WARN}[Jamf did not confirm the lock command] (HTTP $API_STATUS).\n\nThe Mac :${WARN}[may still be locked.] Check its command history in Jamf before trying again. The PIN for a queued lock is there."
	fi
	detail=$(value errors.0.description)
	case "$API_STATUS" in
		401) why="Jamf rejected the API client even after renewing the token. Check the API client's role privileges." ;;
		403) why="The API client isn't allowed to do this. Check its role privileges." ;;
		404)
			if [[ "$2" == /api/v2/mdm/commands* ]]; then
				why="Jamf has no MDM-managed device for this Mac. The record may be stale, unenrolled or unmanaged. Nothing was sent to the Mac."
			else
				why="Jamf could not find what was asked for."
			fi ;;
		000) why="Could not reach Jamf Pro. Check the network and the Jamf URL." ;;
		5*) why="Jamf Pro reported a problem (HTTP $API_STATUS). Try again in a few minutes." ;;
		*) why="Jamf did not accept the request (HTTP $API_STATUS).${detail:+ Jamf said: $detail.}" ;;
	esac
	fail ":${WARN}[Could not $STEP.]\n\n$why${AFTER_FAIL_NOTE:+\n\n$AFTER_FAIL_NOTE}"
}

getToken || fail "Could not get a Jamf token ($TOKEN_ERROR). Check the Jamf URL, client ID and secret."

# --- Find the Mac ----------------------------------------------------------------
STEP="look up the computer in Jamf Pro"
api GET "/api/v4/computers-inventory?section=GENERAL&section=HARDWARE&section=USER_AND_LOCATION&section=PURCHASING&section=OPERATING_SYSTEM&section=EXTENSION_ATTRIBUTES&filter=hardware.serialNumber==$serial"
count=$(value totalCount)
# exactly one record, and it has to be this serial
if [[ "$count" != "1" || -n "$(value results.1.id)" ]]; then
	fail ":${WARN}[Serial number not found, or duplicate records.]\n\nJamf Pro has ${count:-0} computers with serial $serial (expected exactly 1). Check the serial number. If there are duplicates, delete the stale record in Jamf. Nothing was changed."
fi
recordSerial=$(value results.0.hardware.serialNumber | tr '[:lower:]' '[:upper:]')
[[ "$recordSerial" == "$serial" ]] || fail ":${WARN}[Serial number mismatch.]\n\nJamf returned a record for '$recordSerial', not $serial. Nothing was changed."

computerId=$(value results.0.id)
mgmtId=$(value results.0.general.managementId)
compName=$(value results.0.general.name)
model=$(value results.0.hardware.model)
modelId=$(value results.0.hardware.modelIdentifier)
username=$(value results.0.userAndLocation.username)
userRealName=$(value results.0.userAndLocation.realname)
email=$(value results.0.userAndLocation.email)
lastCheckIn=$(value results.0.general.lastContact)
managed=$(value results.0.general.remoteManagement.managed)

# An unmanaged record can still hold a management ID, but Jamf cannot send it MDM commands.
if [[ "$managed" != "true" ]]; then
	log "ERROR: $serial is not managed in Jamf Pro (remoteManagement.managed='${managed:-not reported}'). Nothing was sent."
	fail ":${WARN}[Mac is not managed.]\n\n$serial (${model:-unknown model}) is unmanaged in Jamf Pro, so MDM commands can't be sent to it. Nothing was changed."
fi

# The PIN extension attribute must already exist, be enabled and be a plain text field.
# Checked before the technician is asked to confirm, so a wrong name stops the run early.
eaName=""
if [[ "$pinInEA" == "yes" ]]; then
	[[ "$computerId" =~ ^[0-9]+$ ]] || fail ":${WARN}[No computer ID.]\n\nJamf returned no usable record ID for $serial. Nothing was changed."
	found="no"
	# Jamf lists an extension attribute under the inventory section it is displayed in,
	# so every list in the record is searched.
	for list in extensionAttributes {general,userAndLocation,purchasing,hardware,operatingSystem}.extensionAttributes; do
		i=0
		while :; do
			ea="results.0.$list.$i"
			n=$(value "$ea.name")
			d=$(value "$ea.definitionId")
			[[ -n "$n$d" ]] || break
			if [[ "$d" == "$EA_ID" ]]; then
				found="yes"
				eaName="$n"
				eaEnabled=$(value "$ea.enabled")
				eaInput=$(value "$ea.inputType")
				eaType=$(value "$ea.dataType")
				break 2
			fi
			i=$((i + 1))
		done
	done
	[[ "$found" == "yes" ]] || fail ":${WARN}[Extension attribute not found.]\n\nNo extension attribute with ID $EA_ID was found on this Mac's record (a disabled one may not be listed). Create it in Jamf Pro (Data Type String, Input Type Text, enabled) and check SCRIPT_PIN_EA_ID. Nothing was changed."
	if [[ "$eaEnabled" != "true" || "$eaInput" != "TEXT" || "$eaType" != "STRING" ]]; then
		fail ":${WARN}[Extension attribute is not suitable.]\n\nID $EA_ID (${eaName:-no name}) must be enabled, Data Type String and Input Type Text (found: enabled=${eaEnabled:-?}, input=${eaInput:-?}, type=${eaType:-?}). Nothing was changed."
	fi
	log "PIN extension attribute ID $EA_ID found (${eaName:-no name})."
fi

# the management ID decides which device gets the command, so it must look like a UUID
[[ "$mgmtId" =~ ^[0-9A-Fa-f-]{36}$ ]] || fail ":${WARN}[This Mac can't receive commands.]\n\n$serial has no valid management ID in Jamf Pro (is it MDM managed?). Nothing was changed."
readonly mgmtId

# checkNoPendingLock: stops if the newest DEVICE_LOCK command for this Mac is still waiting
# (PENDING or NOT_NOW). A second lock would send a new PIN and make the first one wrong, so
# only one lock may be queued per Mac. Run before the confirm window and again just before
# sending, because another technician may act in between. Leaves the newest command's uuid
# in lastLockUuid.
lastLockUuid=""
checkNoPendingLock() {
	local state sent when ago epoch now secs cname
	STEP="check for an existing lock command"
	api GET "/api/v2/mdm/commands?filter=clientManagementId==$mgmtId;command==DEVICE_LOCK&sort=dateSent:desc&page-size=1"
	lastLockUuid=$(value results.0.uuid)
	state=$(value results.0.commandState)
	if [[ "$state" == "PENDING" || "$state" == "NOT_NOW" ]]; then
		sent=$(value results.0.dateSent)
		when="not reported"
		if [[ -n "$sent" ]]; then
			when="$sent"
			# best effort: show how long ago it was sent (the date is UTC, e.g. 2026-11-12T10:15:00.123Z)
			if epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "${sent%%.*}" +%s 2>/dev/null); then
				now=$(date +%s)
				secs=$((now - epoch))
				if ((secs >= 0)); then
					if ((secs >= 86400)); then ago="$((secs / 86400)) day(s) $((secs % 86400 / 3600)) hour(s)"
					elif ((secs >= 3600)); then ago="$((secs / 3600)) hour(s) $((secs % 3600 / 60)) minute(s)"
					else ago="$((secs / 60)) minute(s)"; fi
					when="$sent (UTC), $ago ago"
				fi
			fi
		fi
		cname=$(printf '%s' "${compName:-not reported}" | tr '\n\r' '  ')
		log "A lock command for $serial is already waiting in Jamf: state $state, sent $when, command $lastLockUuid. Nothing was sent."
		fail ":${WARN}[A lock is already queued for this Mac.]\n\n**Mac**\n- Serial: $serial\n- Computer name: $cname\n- Model: ${model:-not reported}\n- Username: ${username:-not reported}\n- Last check-in: ${lastCheckIn:-not reported}\n\n**Waiting lock command**\n- State: $state (the Mac has not confirmed it yet, it may be offline or asleep)\n- Sent: $when\n- Command ID: ${lastLockUuid:-not reported}\n\nSending another would replace the PIN. Wait for it to finish, or cancel it in Jamf, then run this again. Nothing was changed."
	fi
}
checkNoPendingLock

# --- Window 2: check the details and confirm ----------------------------------------
# values from Jamf go in a Markdown table, so | and line breaks are removed first
mdv() { local v; v=$(printf '%s' "${1:-}" | tr '|\n\r' '/  '); printf '%s' "${v:-not reported}"; }
details="| Detail | Value |\n|:--|:--|\n| **Serial** | $serial |\n| **Computer name** | $(mdv "$compName") |\n| **Username** | $(mdv "$username") |\n| **Email address** | $(mdv "$email") |\n| **Model** | $(mdv "$model") ($(mdv "$modelId")) |\n| **Last check-in** | $(mdv "$lastCheckIn") |"

log "Found $serial ($modelId), computer name ${compName:-not reported}, username ${username:-not reported}, last check-in ${lastCheckIn:-not reported}"

if [[ "$DRY_RUN" == "yes" ]]; then
	notify "**Dry run - nothing was changed.**\n\n$details\n\nIn a real run this Mac would be locked. ${pinWhere}\n\nSet SCRIPT_DRY_RUN to **no** in the script to make changes." info
	log "DRY_RUN=yes: nothing was sent."
	exit 0
fi

confirmed="no"
retryWhy=""
for attempt in 1 2; do
	WIN_TITLE="Check this Mac - it will be locked"
	problem=""
	if ((attempt > 1)); then
		WIN_TITLE="Please complete the form to continue"
		problem="**Please fix this:** :${WARN}[$retryWhy]\n\n"
	fi
	dialogJson 520 \
		--message "${problem}**Please check these details.**\n\n$details\n\nThis Mac will be :${WARN}[locked.] The user cannot use it until the PIN is entered. If it does not reply within ${waitText}, the lock is queued.\n\nType **LOCK** to continue." \
		--icon caution \
		--infobox "### What happens next\n\n${nextPin}\n\nThe PIN is **not shown** here or logged.\n\n**The Mac must be online.** If it is offline, the lock is queued in Jamf." \
		--infoboxwidth 230 \
		--textfield "Type LOCK to confirm,required,name=confirm" \
		--hidedefaultkeyboardaction \
		--button1text "Lock Mac" --button2text "Cancel"
	exitUnlessContinued
	typed=$(dialogField confirm "Type LOCK to confirm")
	if [[ "$typed" == "LOCK" ]]; then
		confirmed="yes"
		break
	fi
	retryWhy="Type LOCK to confirm."
done
WIN_TITLE=""
if [[ "$confirmed" != "yes" ]]; then
	log "Not confirmed ($retryWhy) Nothing was changed."
	notify ":${WARN}[Nothing was changed.]\n\n$retryWhy" caution
	exit 0
fi
log "Technician confirmed the lock."

slackSerial="$serial"
slackName="$(mdv "$compName")"
slackModel="$(mdv "$model")"
slackUserName="$(mdv "${userRealName:-$username}")"
slackEmail="$(mdv "$email")"

# --- PIN ---------------------------------------------------------------
# Six digits from /dev/urandom. It lives only in this variable and in private temp
# files, and is never printed, logged or shown in a window.
lockPin=$(printf '%06d' $(($(od -An -N4 -tu4 /dev/urandom | tr -d ' ') % 1000000)))
[[ "$lockPin" =~ ^[0-9]{6}$ ]] || fail "Could not make a PIN. Nothing was locked."

lockRequested="yes"

# --- Lock ----------------------------------------------------------------------------
cmdUuid=""
cmdState=""
cmdError=""
readCommand() {
	cmdUuid=$(value results.0.uuid)
	cmdState=$(value results.0.commandState)
	cmdError=$(value results.0.commandError.errorEnglishDescription)
}

# check again just before sending, and remember the newest existing lock command so an
# old one is never mistaken for ours
checkNoPendingLock
oldUuid="$lastLockUuid"

# Request fields (commandType, pin, message, phoneNumber) are from Jamf's DeviceLockCommand
# schema. The message and phone come from script variables, so they are escaped as JSON.
STEP="send the lock command"
AFTER_FAIL_NOTE="The lock was NOT sent. No PIN was saved."
lockData="{\"commandType\":\"DEVICE_LOCK\",\"pin\":\"$lockPin\",\"message\":\"$(jsonEscape "$LOCK_MESSAGE")\""
[[ -z "$LOCK_PHONE" ]] || lockData+=",\"phoneNumber\":\"$(jsonEscape "$LOCK_PHONE")\""
lockData+="}"
echo "{\"clientData\":[{\"managementId\":\"$mgmtId\"}],\"commandData\":$lockData}" > "$WORK_DIR/cmd.json"
[[ "$(plutil -extract clientData raw "$WORK_DIR/cmd.json" 2>/dev/null || true)" == "1" ]] ||
	fail "The command doesn't target exactly one device. Nothing was sent."
log "Sending the lock command to $serial..."
api POST "/api/v2/mdm/commands" -H "Content-Type: application/json" --data @"$WORK_DIR/cmd.json"
pinLive="yes"
rm -f "$WORK_DIR/cmd.json"   # holds the PIN
[[ -z "$(value 1.id)" ]] || fail "Jamf reported more than one command for a single-device request. Check the command history in Jamf now and cancel any extras."
sentId=$(value 0.id)
AFTER_FAIL_NOTE=""
log "Lock command accepted by Jamf (HTTP $API_STATUS). Command id: ${sentId:-not returned}"

# savePinEA TEXT: writes TEXT to the PIN extension attribute. Never exits: the lock is
# already sent, so a failure is reported (window, log, Slack) instead of stopping the run.
savePinEA() {
	printf '{"extensionAttributes":[{"definitionId":"%s","values":["%s"]}]}' "$EA_ID" "$1" > "$WORK_DIR/ea.json"
	apiTry PATCH "/api/v4/computers-inventory-detail/$computerId" -H "Content-Type: application/json" --data @"$WORK_DIR/ea.json"
	rm -f "$WORK_DIR/ea.json"
	[[ "$API_STATUS" =~ ^2 ]]
}

# The lock is queued or running, so the PIN is worth keeping now (also if the Mac is offline).
eaSaved="no"
if [[ "$pinInEA" == "yes" ]]; then
	if savePinEA "$lockPin | $(date '+%Y-%m-%d %H:%M')"; then
		eaSaved="yes"
		log "PIN saved to extension attribute ID $EA_ID."
	else
		log "WARNING: could not save the PIN to extension attribute ID $EA_ID (HTTP $API_STATUS). The lock was sent. The PIN is in Jamf's command history$([[ "$pinInSlack" == "yes" ]] && printf ' and will be in the Slack message')$([[ "$pinInTeams" == "yes" ]] && printf ' and will be in the Teams message')."
	fi
fi

# trackSent: finds the lock command we just sent. Sets cmdUuid, cmdState, cmdError and
# tracked. Never exits. Jamf doesn't document what the returned id is, so there is a fallback.
tracked="no"
trackSent() {
	tracked="no"
	if [[ "$sentId" =~ ^[0-9A-Fa-f-]{8,64}$ ]]; then
		apiTry GET "/api/v2/mdm/commands?filter=uuid==$sentId"
		[[ "$API_STATUS" =~ ^2 ]] || return 0
		if [[ "$(value results.0.uuid)" == "$sentId" ]]; then
			readCommand
			tracked="yes"
			return 0
		fi
	fi
	# Fallback: the newest lock command for this Mac, accepted only if it is the one new
	# command since we started. Otherwise it could be someone else's, so nothing is guessed.
	apiTry GET "/api/v2/mdm/commands?filter=clientManagementId==$mgmtId;command==DEVICE_LOCK&sort=dateSent:desc&page-size=2"
	[[ "$API_STATUS" =~ ^2 ]] || return 0
	readCommand
	if [[ "$cmdUuid" != "$oldUuid" && "$(value results.1.uuid)" == "$oldUuid" ]]; then tracked="yes"; fi
}

startProgress "**Locking the Mac**\n\n$details\n\nThe lock command has been sent. If the Mac is offline or asleep it stays **Pending** until the Mac connects.\n\n:${WARN}[Please wait. Keep this window open.] It shows **Done** when finished."

locked="no"
waited=0
lastShown=""
pollErrors=0
statusText="Queued in Jamf. Waiting for the Mac to connect."
while :; do
	# no Cancel button, but if the window is closed anyway carry on without it
	if [[ -n "$PROGRESS_PID" ]] && ! progressAlive; then
		log "The progress window was closed. Continuing without it."
		PROGRESS_PID=""
	fi

	if ((waited % POLL == 0)); then
		trackSent
		if [[ "$API_STATUS" =~ ^2 ]]; then
			pollErrors=0
			if [[ "$tracked" == "yes" ]]; then
				if [[ "$cmdState" != "$lastShown" ]]; then
					log "Lock command state: ${cmdState:-unknown}"
					lastShown="$cmdState"
				fi
				case "$cmdState" in
					ACKNOWLEDGED) locked="yes"; setStep "$STEP_LOCK" success "Locked"; break ;;
					ERROR | COMMAND_FORMAT_ERROR)
							# the lock will not run, so the saved PIN must not be relied on
							pinLive="no"
							if [[ "$eaSaved" == "yes" ]]; then
								savePinEA "Lock failed $(date '+%Y-%m-%d %H:%M') - no PIN" || log "WARNING: could not mark the extension attribute as failed. Ignore its PIN."
							fi
							fail ":${WARN}[Locking the Mac failed] (status $cmdState${cmdError:+: $cmdError}).\n\nThe Mac was :${WARN}[NOT locked]. The PIN does not apply." ;;
					NOT_NOW) statusText="The Mac is busy and will try again." ;;
					*) statusText="Queued in Jamf (${cmdState:-PENDING}). The Mac hasn't picked it up yet. It may be offline or asleep." ;;
				esac
			else
				statusText="Waiting for Jamf to list the command."
			fi
		else
			# a short Jamf or network problem shouldn't stop the wait
			pollErrors=$((pollErrors + 1))
			echo "Jamf check failed (HTTP $API_STATUS), attempt $pollErrors of 6." >&2
			statusText="Could not reach Jamf (HTTP $API_STATUS). Trying again."
			((pollErrors < 6)) || fail ":${WARN}[Lost contact with Jamf Pro] (HTTP $API_STATUS) while waiting for the Mac.\n\nThe lock may still be queued in Jamf. Check its command history. The saved PIN is valid only if the lock runs."
		fi
	fi

	if ((waited >= WAIT_SECONDS)); then
		# a command that exists and is still waiting stays queued in Jamf
		if [[ "$tracked" == "yes" && ( "$cmdState" == "PENDING" || "$cmdState" == "NOT_NOW" ) ]]; then
			setStep "$STEP_LOCK" pending "No reply - queued in Jamf"
			log "WARNING: no reply after ${WAIT_SECONDS}s (state: $cmdState). The Mac may be offline. The lock stays queued."
			break
		fi
		fail ":${WARN}[The lock was not confirmed] within ${waitText} (last status: ${lastShown:-not found in Jamf}).\n\nCheck the command history in Jamf before relying on the saved PIN."
	fi

	dlgCmd "progress: $((waited * 100 / WAIT_SECONDS))"
	dlgCmd "progresstext: $statusText"
	infoLive "${cmdState:-PENDING}" "$(mmss "$waited")"
	sleep "$TICK"
	waited=$((waited + TICK))
done

# --- Result ------------------------------------------------------------------------
resultTable="| Detail | Value |\n|:--|:--|\n| **Serial** | $serial |\n| **Computer name** | $(mdv "$compName") |\n| **Username** | $(mdv "$username") |\n| **Model** | $(mdv "$model") |"
dlgCmd "progress: 100"

# ONE summary each for Slack and Teams, with the PIN if chosen. Both are posted before the
# final window so the window can say where the PIN really is.
if [[ "$locked" == "yes" ]]; then
	slackColour="#008000"; slackEmoji=":white_check_mark:"; slackTitle="Mac locked"; slackStatus="Locked."
else
	slackColour="#FFA500"; slackEmoji=":warning:"; slackTitle="Mac did not reply - lock queued in Jamf"; slackStatus="Queued in Jamf. Locks when the Mac connects."
fi
slackOk="no"
slackPin=""
if [[ "$pinInSlack" == "yes" ]]; then slackPin="$lockPin"; fi
if [[ "$eaSaved" == "yes" ]]; then slackStatus+=" PIN also saved in the extension attribute."; fi
if [[ "$pinInEA" == "yes" && "$eaSaved" == "no" ]]; then slackStatus+=" The PIN could NOT be saved to the extension attribute."; fi
if [[ -n "$SLACK_URL" ]] && slackPost "$slackColour" "$slackEmoji" "$slackTitle" "$slackStatus" "$slackPin"; then slackOk="yes"; fi
teamsOk="no"
teamsPin=""
if [[ "$pinInTeams" == "yes" ]]; then teamsPin="$lockPin"; fi
if [[ -n "$TEAMS_URL" ]] && teamsPost "$slackTitle" "$slackStatus" "$teamsPin"; then teamsOk="yes"; fi

# where the PIN really ended up, for the window
places=()
[[ "$eaSaved" == "yes" ]] && places+=("the extension attribute")
[[ "$pinInSlack" == "yes" && "$slackOk" == "yes" ]] && places+=("Slack")
[[ "$pinInTeams" == "yes" && "$teamsOk" == "yes" ]] && places+=("Teams")
if ((${#places[@]} > 0)); then
	placeText="${places[0]}"
	for ((i = 1; i < ${#places[@]}; i++)); do placeText+=" and ${places[i]}"; done
	pinWhere="The unlock PIN was saved to ${placeText}. It is not shown here."
else
	pinWhere="The unlock PIN was **not** saved anywhere. Get it from Jamf (command history for this Mac). :${WARN}[Jamf may clear history after its log flush.]"
fi
if [[ "$pinInEA" == "yes" && "$eaSaved" == "no" ]] || [[ "$pinInSlack" == "yes" && "$slackOk" == "no" ]] || [[ "$pinInTeams" == "yes" && "$teamsOk" == "no" ]]; then
	pinWhere+=" :${WARN}[A chosen place did not accept the PIN, see the log.]"
fi

if [[ "$locked" == "yes" ]]; then
	log "RESULT: $serial - locked. PIN in Slack: $([[ -n "$slackPin" ]] && printf '%s' "$slackOk" || printf no), in Teams: $([[ -n "$teamsPin" ]] && printf '%s' "$teamsOk" || printf no), in extension attribute: $eaSaved."
	dlgCmd "infobox: ### Result<br><br>**Lock:** confirmed"
	finishWindow "Done" info "**The Mac was locked.**\n\n$resultTable\n\n${pinWhere}\n\nClick **Done** to close."
else
	log "RESULT: $serial - no reply within ${WAIT_SECONDS}s. The lock is queued in Jamf. PIN in Slack: $([[ -n "$slackPin" ]] && printf '%s' "$slackOk" || printf no), in Teams: $([[ -n "$teamsPin" ]] && printf '%s' "$teamsOk" || printf no), in extension attribute: $eaSaved."
	dlgCmd "infobox: ### Result<br><br>**Lock:** :${WARN}[queued in Jamf]"
	finishWindow "Queued - the Mac did not reply" caution "The Mac did not reply within ${waitText} (it may be offline).\n\n$resultTable\n\nThe lock is :${WARN}[queued in Jamf]. Jamf sends it when the Mac connects to the internet.\n\n${pinWhere}\n\nClick **Done** to close."
fi
