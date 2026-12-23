#!/bin/zsh
# Home Server only: starts iMCP+ Helper and writes the privacy grants of iMCP+ and its
# helper, for a Mac where SIP and AMFI are off, so macOS neither registers third-party
# background items nor shows their consent prompts. Run it by hand, in a Terminal with Full
# Disk Access or over `ssh -t`. Full Disk Access, Screen Recording and Location need sudo:
#
#   zsh ~/imcp-helper-setup.sh           # load the helper and write the grants
#   zsh ~/imcp-helper-setup.sh --check   # list the grants only
#
# Photos is left out: that service is off there. Messages, Mail, Voice Memos, Phone and
# Voicemail also need their folder chosen in iMCP+, which no grant replaces.
#
# Copy this file to Home Server as ~/imcp-helper-setup.sh.
#
# Run it again after an install that changes the signature; it replaces its own rows.
set -euo pipefail

SQLITE=/usr/bin/sqlite3
APP=/Applications/iMCP.app
HELPER="$APP/Contents/Helpers/iMCP Helper.app"
LABEL=com.amesconsulting.imcp.mac.home-helper
LOADER="$LABEL-loader"
PLIST="$HOME/Library/LaunchAgents/$LOADER.plist"
[[ -d "$HELPER" ]] || { echo "Not installed: $HELPER" >&2; exit 1; }
APP_ID=$(defaults read "$APP/Contents/Info" CFBundleIdentifier)
HELPER_ID=$(defaults read "$HELPER/Contents/Info" CFBundleIdentifier)
SYSTEM_DB="/Library/Application Support/com.apple.TCC/TCC.db"
LOCATION_CLIENTS=/var/db/locationd/clients.plist

USER_DB="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
if [[ ! -e "$USER_DB" ]]; then
    tccd_pid=$(pgrep -u "$USER" -f 'TCC.framework/Support/tccd$' | head -1)
    USER_DB=$(lsof -p "$tccd_pid" -Fn 2>/dev/null | sed -n 's/^n//p' | grep '/com.apple.TCC/TCC.db$' | head -1)
    [[ -n "$USER_DB" ]] || { echo "Could not find this user's TCC database." >&2; exit 1; }
fi
USER_SUDO=""
if ! $SQLITE -readonly "$USER_DB" "SELECT count(*) FROM access;" >/dev/null 2>&1; then
    echo "Reading $USER_DB needs sudo."
    USER_SUDO=sudo
fi

# locationd's own key for iMCP+, which exists once the app has asked for the location.
location_key() {
    plutil -convert xml1 -o - "$LOCATION_CLIENTS" 2>/dev/null | sed -n "s|.*<key>\(.*:i$APP_ID:\{0,1\}\)</key>.*|\1|p" | head -1
}
location_entry() { local key; key=$(location_key); [[ -n "$key" ]] && printf ':%s' "${key//:/\\:}"; }

check() {
    local query="SELECT client, service, indirect_object_identifier, auth_value FROM access WHERE client IN ('$APP_ID', '$HELPER_ID') ORDER BY client, service;"
    echo "== User grants (2 is allowed)"
    $USER_SUDO $SQLITE -readonly "$USER_DB" "$query"
    echo "== System grants"
    $SQLITE -readonly "$SYSTEM_DB" "$query" || echo "(not readable from this process)"
    echo "== Location"
    /usr/libexec/PlistBuddy -c "Print $(location_entry):Authorized" "$LOCATION_CLIENTS" 2>/dev/null || echo "not allowed"
    echo "== launchd"
    launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -E '^\s*(state|program|path) =' || echo "$LABEL is not loaded"
}
if [[ "${1:-}" == "--check" ]]; then check; exit 0; fi
[[ "$(csrutil status)" == *disabled* ]] || { echo "SIP is enabled; use Login Items and the normal prompts instead." >&2; exit 1; }

# 1. The helper's job, submitted by hand because macOS won't register it here.
#    An agent runs the helper once at login to submit it: a job loaded from a plist is refused
#    the window that HomeKit needs. This is what Copy Setup Command in iMCP+ does.
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LOADER</string>
    <key>ProgramArguments</key>
    <array><string>$HELPER/Contents/MacOS/iMCP Helper</string><string>--submit-job</string></array>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST_END
plutil -lint "$PLIST" >/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
for job in "$LABEL" "$LOADER"; do launchctl bootout "gui/$(id -u)/$job" 2>/dev/null || true; done
sleep 1
launchctl bootstrap "gui/$(id -u)" "$PLIST"
for i in {1..10}; do launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 && break; sleep 1; done
launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || { echo "launchd didn't take $LABEL" >&2; exit 1; }
echo "Loaded $LABEL"

# 2. Privacy grants, written directly because tccd won't prompt here.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
requirement_hex() {
    local requirement
    requirement=$(codesign -d -r- "$1" 2>&1 | sed -n 's/^#* *designated => //p')
    [[ -n "$requirement" ]] || { echo "No designated requirement for $1" >&2; exit 1; }
    printf '%s' "$requirement" | csreq -r- -b "$WORK/req"
    xxd -p "$WORK/req" | tr -d '\n'
}
APP_REQ=$(requirement_hex "$APP")
HELPER_REQ=$(requirement_hex "$HELPER")
# grant <sudo or empty> <database> <client> <its requirement> <service> [<target ID> <its requirement>]
grant() {
    local runner="$1" db="$2" client="$3" req="$4" service="$5" target_id="${6:-UNUSED}" target_req="${7:-}"
    local columns="service, client, client_type, auth_value, auth_reason, auth_version, csreq, indirect_object_identifier, flags, last_modified"
    local values="'$service', '$client', 0, 2, 2, 1, X'$req', '$target_id', 0, CAST(strftime('%s','now') AS INTEGER)"
    if [[ -n "$target_req" ]]; then
        columns+=", indirect_object_identifier_type, indirect_object_code_identity"
        values+=", 0, X'$target_req'"
    fi
    $runner $SQLITE "$db" "INSERT OR REPLACE INTO access ($columns) VALUES ($values);"
    echo "granted $client $service ${target_id/UNUSED/}"
}
stamp=$(date +%Y%m%d-%H%M%S)
$USER_SUDO cp "$USER_DB" "$HOME/TCC-user-$stamp.db.bak"
echo "User database backed up to ~/TCC-user-$stamp.db.bak"
grant "$USER_SUDO" "$USER_DB" "$HELPER_ID" "$HELPER_REQ" kTCCServiceWillow
for service in Calendar Reminders AddressBook Camera Microphone MediaLibrary SpeechRecognition; do
    grant "$USER_SUDO" "$USER_DB" "$APP_ID" "$APP_REQ" "kTCCService$service"
done
# The apps in iMCP+'s com.apple.security.temporary-exception.apple-events.
for target in /System/Applications/{Contacts,Mail,Messages,Music,Notes,Reminders}.app /Applications/Safari.app; do
    grant "$USER_SUDO" "$USER_DB" "$APP_ID" "$APP_REQ" kTCCServiceAppleEvents \
        "$(defaults read "$target/Contents/Info" CFBundleIdentifier)" "$(requirement_hex "$target")"
done

echo "Full Disk Access, Screen Recording and Location need sudo:"
sudo cp "$SYSTEM_DB" "$SYSTEM_DB-$stamp.bak"
for service in SystemPolicyAllFiles ScreenCapture; do
    grant sudo "$SYSTEM_DB" "$APP_ID" "$APP_REQ" "kTCCService$service"
done

# Location isn't in TCC. locationd reads its list when it starts, so it is restarted.
entry=$(location_entry || true)
if [[ -n "$entry" ]]; then
    sudo cp -p "$LOCATION_CLIENTS" "$LOCATION_CLIENTS-$stamp.bak"
    sudo /usr/libexec/PlistBuddy -c "Delete ${entry}:Authorized" "$LOCATION_CLIENTS" >/dev/null 2>&1 || true
    sudo /usr/libexec/PlistBuddy -c "Add ${entry}:Authorized bool true" "$LOCATION_CLIENTS"
    sudo chown _locationd:_locationd "$LOCATION_CLIENTS"
    sudo launchctl kickstart -k system/com.apple.locationd
    echo "granted $APP_ID Location"
else
    echo "Location: iMCP+ hasn't asked for it yet, so there is nothing to allow."
fi

if [[ -n "$USER_SUDO" ]]; then
    owner=$(sudo stat -f '%Su:%Sg' "$USER_DB")
    sudo $SQLITE "$USER_DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
    for f in "$USER_DB" "$USER_DB-wal" "$USER_DB-shm"; do [[ -e "$f" ]] && sudo chown "$owner" "$f"; done
fi
sudo killall tccd 2>/dev/null || true

# 3. Restart iMCP+ so it connects to the helper.
#    A signal, because a quit through osascript would itself wait for a prompt here.
pkill -TERM -x iMCP || true
for i in {1..20}; do pgrep -x iMCP >/dev/null || break; sleep 1; done
sleep 2
open -a "$APP"
echo "Done. iMCP was reopened; Settings > iMCP+ Helper should show it on."
check
