#!/usr/bin/env bash
# install-launchd.sh — Install launchd agents for comment engagement.
#
# Usage: ./scripts/install-launchd.sh
#
# Reads channels.json from CONTENT_AGENCY_DIR and generates a launchd plist
# for each channel that has an engagement_schedule field.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUNNER="$SCRIPT_DIR/run-engagement.sh"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PREFIX="com.content-engagement"

mkdir -p "$LAUNCH_AGENTS_DIR"

# ── Environment ───────────────────────────────────────────────────────────────
if [[ -f "$PROJECT_ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$PROJECT_ROOT/.env"
  set +a
fi

CONTENT_AGENCY_DIR="${CONTENT_AGENCY_DIR:-$HOME/Documents/personal_projects/content-agency}"
CHANNELS_JSON="$CONTENT_AGENCY_DIR/state/channels.json"

if [[ ! -f "$CHANNELS_JSON" ]]; then
  echo "ERROR: $CHANNELS_JSON not found." >&2
  exit 1
fi

# ── Unload existing engagement agents ────────────────────────────────────────
echo "Unloading existing engagement agents..."
for plist in "$LAUNCH_AGENTS_DIR"/${PLIST_PREFIX}.*.plist; do
  [[ -f "$plist" ]] || continue
  label="$(basename "$plist" .plist)"
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  rm -f "$plist"
  echo "  Removed: $label"
done

# ── Parse channels with engagement_schedule ──────────────────────────────────
CHANNELS="$(python3 -c "
import json, sys

with open('$CHANNELS_JSON') as f:
    data = json.load(f)

for ch in data.get('channels', []):
    if not ch.get('enabled', False):
        continue
    schedule = ch.get('engagement_schedule')
    if not schedule:
        continue
    # Must have at least one bilibili platform
    has_bilibili = any('bilibili' in p['id'] for p in ch.get('platforms', []))
    if not has_bilibili:
        continue
    cid = ch['id']
    name = ch.get('name', cid)
    # Parse 5-field cron: minute hour dom month weekday
    parts = schedule.split()
    minute = parts[0]
    hour = parts[1]
    weekday = parts[4] if len(parts) > 4 and parts[4] != '*' else ''
    print(f'{cid}\t{name}\t{hour}\t{minute}\t{weekday}')
")"

if [[ -z "$CHANNELS" ]]; then
  echo "WARN: No enabled channels with engagement_schedule found."
  exit 0
fi

# ── Generate and install plists ──────────────────────────────────────────────
while IFS=$'\t' read -r cid name hour minute weekday; do
  [[ -z "$cid" ]] && continue
  PLIST="$LAUNCH_AGENTS_DIR/${PLIST_PREFIX}.${cid}.plist"
  LOG_FILE="/tmp/content-engagement-${cid}.log"

  # Handle */N interval syntax for hour field
  if [[ "$hour" == */* ]]; then
    # e.g., */4 → expand to fixed hours: 0,4,8,12,16,20
    INTERVAL_HOURS="${hour#*/}"

    # Generate StartCalendarInterval array entries
    CALENDAR_ENTRIES=""
    for h in $(seq 0 "$INTERVAL_HOURS" 23); do
      CALENDAR_ENTRIES="${CALENDAR_ENTRIES}
        <dict>
            <key>Hour</key>
            <integer>${h}</integer>
            <key>Minute</key>
            <integer>${minute}</integer>
        </dict>"
    done

    cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_PREFIX}.${cid}</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${RUNNER}</string>
        <string>${cid}</string>
    </array>

    <key>StartCalendarInterval</key>
    <array>${CALENDAR_ENTRIES}
    </array>

    <key>StandardOutPath</key>
    <string>${LOG_FILE}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_FILE}</string>

    <key>WorkingDirectory</key>
    <string>${PROJECT_ROOT}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$HOME/.local/bin:/opt/homebrew/bin:/Library/Frameworks/Python.framework/Versions/3.10/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
</dict>
</plist>
PLIST_EOF
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    HOURS_LIST=$(seq 0 "$INTERVAL_HOURS" 23 | tr '\n' ',' | sed 's/,$//')
    echo "  Installed: ${PLIST_PREFIX}.${cid} (${name}) — hours ${HOURS_LIST}, minute ${minute}"
  else
    # Fixed time schedule (StartCalendarInterval)
    cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_PREFIX}.${cid}</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${RUNNER}</string>
        <string>${cid}</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>${weekday:+
        <key>Weekday</key>
        <integer>${weekday}</integer>}
        <key>Hour</key>
        <integer>${hour}</integer>
        <key>Minute</key>
        <integer>${minute}</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_FILE}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_FILE}</string>

    <key>WorkingDirectory</key>
    <string>${PROJECT_ROOT}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$HOME/.local/bin:/opt/homebrew/bin:/Library/Frameworks/Python.framework/Versions/3.10/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
</dict>
</plist>
PLIST_EOF
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    if [[ -n "$weekday" ]]; then
      echo "  Installed: ${PLIST_PREFIX}.${cid} (${name}) — ${hour}:${minute} weekday=${weekday}"
    else
      echo "  Installed: ${PLIST_PREFIX}.${cid} (${name}) — ${hour}:${minute} daily"
    fi
  fi
done <<< "$CHANNELS"

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "Done. Installed engagement agents:"
launchctl list | grep "$PLIST_PREFIX" || echo "  (none found — check for errors above)"
echo ""
echo "Useful commands:"
echo "  launchctl list | grep content-engagement    # List agents"
echo "  launchctl kickstart gui/\$(id -u)/${PLIST_PREFIX}.china-domestic  # Run now"
echo "  launchctl bootout gui/\$(id -u)/${PLIST_PREFIX}.china-domestic    # Disable"
