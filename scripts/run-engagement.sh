#!/usr/bin/env bash
# run-engagement.sh — Run the comment engagement pipeline for a single channel.
#
# Usage: ./scripts/run-engagement.sh <channel-id>
# Example: ./scripts/run-engagement.sh china-domestic
#
# Orchestration:
#   1. Pre-Claude (deterministic): budget check, cleanup rpids, fetch & batch
#   2. Claude (intelligent): per-batch draft → review → post
#   3. Post-Claude (deterministic): update budget, collect feedback, apology dynamic
#
# Designed for launchd — runs every 4 hours to reply to Bilibili comments.
# No Chrome required (all API-based). No retry (next run is 4 hours away).
# Reads CONTENT_AGENCY_DIR from .env (defaults to ~/Documents/personal_projects/content-agency).

set -euo pipefail

# ── Args ──────────────────────────────────────────────────────────────────────
CHANNEL="${1:?Usage: run-engagement.sh <channel-id>}"

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LOGS_DIR="$PROJECT_ROOT/logs"
LOCKS_DIR="$LOGS_DIR/locks"
PROMPT_FILE="$PROJECT_ROOT/prompt.txt"

mkdir -p "$LOGS_DIR" "$LOCKS_DIR"

# ── Environment ───────────────────────────────────────────────────────────────
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
if [[ -f "$PROJECT_ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$PROJECT_ROOT/.env"
  set +a
fi

unset CLAUDE_CODE_OAUTH_TOKEN

# Resolve content-agency dir
CONTENT_AGENCY_DIR="${CONTENT_AGENCY_DIR:-$HOME/Documents/personal_projects/content-agency}"
export CONTENT_AGENCY_DIR
export CHANNEL_ID="$CHANNEL"

if [[ ! -d "$CONTENT_AGENCY_DIR" ]]; then
  echo "ERROR: CONTENT_AGENCY_DIR not found: $CONTENT_AGENCY_DIR" >&2
  exit 1
fi

RUN_DATE="$(TZ=Asia/Shanghai date '+%Y-%m-%d')"

# ── Logging ───────────────────────────────────────────────────────────────────
TIMESTAMP="$(date '+%Y-%m-%d_%H%M%S')"
LOG_FILE="$LOGS_DIR/engagement-${CHANNEL}-${TIMESTAMP}.log"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== Engagement run: channel=$CHANNEL  started=$TIMESTAMP ==="
echo "  CONTENT_AGENCY_DIR=$CONTENT_AGENCY_DIR"
echo "  RUN_DATE=$RUN_DATE"

# ── Lock (skip if already running — next run is only 4 hours away) ───────────
LOCK_FILE="$LOCKS_DIR/engagement-${CHANNEL}.lock"

if [[ -f "$LOCK_FILE" ]]; then
  EXISTING_PID="$(cat "$LOCK_FILE" 2>/dev/null || true)"
  if [[ -n "$EXISTING_PID" ]] && kill -0 "$EXISTING_PID" 2>/dev/null; then
    echo "Engagement for $CHANNEL is already running (PID $EXISTING_PID). Skipping this cycle."
    exit 0
  fi
  echo "Removing stale lock (PID $EXISTING_PID)."
  rm -f "$LOCK_FILE"
fi

echo $$ > "$LOCK_FILE"
cleanup_lock() {
  rm -f "$LOCK_FILE"
}
trap cleanup_lock EXIT

# ── Skip if daily production pipeline is running ─────────────────────────────
# Engagement reads the same state files (calendars, rpids) that the daily
# pipeline writes to during post-upload. Running both concurrently risks
# state corruption.
PRODUCTION_LOCK="$CONTENT_AGENCY_DIR/logs/locks/${CHANNEL}.lock"
if [[ -f "$PRODUCTION_LOCK" ]]; then
  PROD_PID="$(cat "$PRODUCTION_LOCK" 2>/dev/null || true)"
  if [[ -n "$PROD_PID" ]] && kill -0 "$PROD_PID" 2>/dev/null; then
    echo "Daily production pipeline for $CHANNEL is running (PID $PROD_PID). Skipping engagement."
    exit 0
  fi
fi

# ── Resolve channel config ───────────────────────────────────────────────────
CHANNELS_JSON="$CONTENT_AGENCY_DIR/state/channels.json"
CHANNEL_CONFIG="$(python3 -c "
import json, sys
with open('$CHANNELS_JSON') as f:
    data = json.load(f)
for ch in data.get('channels', []):
    if ch['id'] == '$CHANNEL':
        print(json.dumps({
            'cookies': ch.get('cookies', ''),
            'bilibili_platforms': [p['id'] for p in ch.get('platforms', []) if 'bilibili' in p['id']],
        }))
        sys.exit(0)
print('{}')
")"

COOKIES="$(echo "$CHANNEL_CONFIG" | python3 -c "import json,sys; print(json.load(sys.stdin).get('cookies',''))")"
BILIBILI_PLATFORMS="$(echo "$CHANNEL_CONFIG" | python3 -c "import json,sys; print(' '.join(json.load(sys.stdin).get('bilibili_platforms',[])))")"

if [[ -z "$COOKIES" ]] || [[ -z "$BILIBILI_PLATFORMS" ]]; then
  echo "No bilibili platforms or cookies found for channel $CHANNEL. Skipping."
  exit 0
fi

COOKIE_PATH="$CONTENT_AGENCY_DIR/$COOKIES"
FEEDBACK_DIR="$CONTENT_AGENCY_DIR/state/feedback/$CHANNEL"
BATCHES_DIR="$FEEDBACK_DIR/batches"
BUDGET_FILE="$FEEDBACK_DIR/daily-budget.json"
RPIDS_FILE="$FEEDBACK_DIR/replied-rpids.json"

mkdir -p "$BATCHES_DIR"

# ══════════════════════════════════════════════════════════════════════════════
# STEP 1: Pre-Claude — Budget check (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 1: Budget check ──"

REMAINING_BUDGET="$(python3 -c "
import json, os

budget_file = '$BUDGET_FILE'
run_date = '$RUN_DATE'
daily_total = 300
per_run = 50

if os.path.exists(budget_file):
    with open(budget_file) as f:
        data = json.load(f)
    if data.get('run_date') == run_date:
        remaining = daily_total - data.get('used', 0)
        print(min(remaining, per_run))
    else:
        # New day — reset
        data = {'run_date': run_date, 'budget': daily_total, 'used': 0}
        with open(budget_file, 'w') as f:
            json.dump(data, f, indent=2)
        print(per_run)
else:
    data = {'run_date': run_date, 'budget': daily_total, 'used': 0}
    os.makedirs(os.path.dirname(budget_file), exist_ok=True)
    with open(budget_file, 'w') as f:
        json.dump(data, f, indent=2)
    print(per_run)
")"

echo "  Remaining budget for this run: $REMAINING_BUDGET"

if [[ "$REMAINING_BUDGET" -le 0 ]]; then
  echo "  Budget exhausted for today. Skipping."
  exit 0
fi

# ══════════════════════════════════════════════════════════════════════════════
# STEP 2: Pre-Claude — Cleanup RPIDs (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 2: Cleanup RPIDs ──"

python3 "$CONTENT_AGENCY_DIR/scripts/bilibili/cleanup-rpids.py" \
  --rpids-file "$RPIDS_FILE" \
  --max-age-days 10 \
  --run-date "$RUN_DATE" || echo "  WARN: Cleanup RPIDs failed"

# ══════════════════════════════════════════════════════════════════════════════
# STEP 3: Pre-Claude — Fetch & Batch (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 3: Fetch & Batch ──"

# Clean old batch files first
find "$BATCHES_DIR" -name "batch-*.json*" -delete 2>/dev/null || true

# Process first bilibili platform (typically just one per channel)
PLATFORM="${BILIBILI_PLATFORMS%% *}"
CALENDAR="$CONTENT_AGENCY_DIR/state/calendars/$CHANNEL/${PLATFORM}.json"

if [[ ! -f "$CALENDAR" ]]; then
  echo "  Calendar not found: $CALENDAR. Skipping."
  exit 0
fi

FETCH_RESULT="$(python3 "$CONTENT_AGENCY_DIR/scripts/bilibili/fetch-and-batch.py" \
  --cookie "$COOKIE_PATH" \
  --calendar "$CALENDAR" \
  --channel-id "$CHANNEL" \
  --run-date "$RUN_DATE" \
  --window-days 10 \
  --budget "$REMAINING_BUDGET" \
  --batch-size 10 \
  --rpids-file "$RPIDS_FILE" \
  --output-dir "$BATCHES_DIR" 2>&1)" || true

echo "  $FETCH_RESULT"

# ══════════════════════════════════════════════════════════════════════════════
# STEP 4: Pre-Claude — Check sufficiency (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 4: Check batch count ──"

SUMMARY_FILE="$BATCHES_DIR/summary.json"
if [[ ! -f "$SUMMARY_FILE" ]]; then
  echo "  No summary file. Skipping Claude."
  exit 0
fi

BATCH_COUNT="$(python3 -c "
import json
with open('$SUMMARY_FILE') as f:
    data = json.load(f)
print(data.get('batch_count', 0))
")"

echo "  Batch count: $BATCH_COUNT"

if [[ "$BATCH_COUNT" -eq 0 ]]; then
  echo "  No comments to process. Skipping Claude."
  exit 0
fi

# ══════════════════════════════════════════════════════════════════════════════
# STEP 5: Claude — Draft → Review → Post (intelligent)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 5: Running Claude coordinator ──"

cd "$PROJECT_ROOT"
unset CLAUDECODE

PROMPT_CONTENT="$(cat "$PROMPT_FILE")"
RUN_TIMEOUT=3600  # 1 hour max

caffeinate -ims claude -p "$PROMPT_CONTENT" \
  --dangerously-skip-permissions \
  --model opus &
CLAUDE_PID=$!

# Timeout watchdog
( sleep "$RUN_TIMEOUT"
  if kill -0 "$CLAUDE_PID" 2>/dev/null; then
    echo "WARN: Engagement exceeded ${RUN_TIMEOUT}s. Sending SIGTERM..."
    kill "$CLAUDE_PID" 2>/dev/null
    sleep 15
    if kill -0 "$CLAUDE_PID" 2>/dev/null; then
      echo "WARN: Force killing (SIGKILL)..."
      kill -9 "$CLAUDE_PID" 2>/dev/null
    fi
  fi
) &
WATCHDOG_PID=$!

# Stall detection (5 min no output = stalled)
LOG_SIZE_AT_INIT=$(wc -c < "$LOG_FILE")
(
  LAST_SIZE=$LOG_SIZE_AT_INIT
  SILENT_SINCE=$(date +%s)
  while kill -0 "$CLAUDE_PID" 2>/dev/null; do
    sleep 300
    CURRENT_SIZE=$(wc -c < "$LOG_FILE" 2>/dev/null || echo "$LAST_SIZE")
    NOW=$(date +%s)
    if [[ "$CURRENT_SIZE" -gt "$LAST_SIZE" ]]; then
      LAST_SIZE=$CURRENT_SIZE
      SILENT_SINCE=$NOW
    else
      SILENT=$((NOW - SILENT_SINCE))
      if [[ $SILENT -ge 600 ]]; then
        echo "WARN: No log output for ${SILENT}s. Engagement stalled. Killing..."
        kill "$CLAUDE_PID" 2>/dev/null
        sleep 15
        if kill -0 "$CLAUDE_PID" 2>/dev/null; then
          kill -9 "$CLAUDE_PID" 2>/dev/null
        fi
        break
      fi
    fi
  done
) &
STALL_PID=$!

CLAUDE_EXIT=0
wait "$CLAUDE_PID" || CLAUDE_EXIT=$?

kill "$WATCHDOG_PID" 2>/dev/null
wait "$WATCHDOG_PID" 2>/dev/null || true
kill "$STALL_PID" 2>/dev/null
wait "$STALL_PID" 2>/dev/null || true

if [[ $CLAUDE_EXIT -ne 0 ]]; then
  echo "ERROR: Claude coordinator failed (exit $CLAUDE_EXIT)."
  osascript -e "display notification \"Engagement failed for $CHANNEL (exit $CLAUDE_EXIT)\" with title \"Content Engagement\" sound name \"Basso\"" 2>/dev/null || true
  curl -s -o /dev/null \
    -H "Title: Engagement Failed: $CHANNEL" \
    -H "Priority: default" \
    -H "Tags: speech_balloon" \
    -d "Exit $CLAUDE_EXIT at $(date '+%H:%M'). Check log: ${LOG_FILE##*/}" \
    "https://ntfy.sh/${NTFY_TOPIC:-content-agency}" || true
  # Don't exit — still run post-Claude steps for partial results
fi

# ══════════════════════════════════════════════════════════════════════════════
# STEP 6: Post-Claude — Update budget (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 6: Update budget ──"

python3 -c "
import json, glob, os

batches_dir = '$BATCHES_DIR'
budget_file = '$BUDGET_FILE'
run_date = '$RUN_DATE'

# Count replies sent across all result files
total_sent = 0
for result_file in sorted(glob.glob(os.path.join(batches_dir, 'batch-*.result.json'))):
    try:
        with open(result_file) as f:
            data = json.load(f)
        total_sent += data.get('replies_sent', 0)
    except (json.JSONDecodeError, OSError):
        pass

if total_sent == 0:
    print('  No replies sent.')
else:
    # Update budget
    if os.path.exists(budget_file):
        with open(budget_file) as f:
            budget = json.load(f)
    else:
        budget = {'run_date': run_date, 'budget': 300, 'used': 0}

    if budget.get('run_date') == run_date:
        budget['used'] = budget.get('used', 0) + total_sent
    else:
        budget = {'run_date': run_date, 'budget': 300, 'used': total_sent}

    with open(budget_file, 'w') as f:
        json.dump(budget, f, indent=2)
    print(f'  Updated budget: used={budget[\"used\"]}/300 (+{total_sent} this run)')
"

# ══════════════════════════════════════════════════════════════════════════════
# STEP 7: Post-Claude — Collect feedback (deterministic)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 7: Collect feedback ──"

python3 -c "
import json, glob, os

batches_dir = '$BATCHES_DIR'
feedback_file = '$FEEDBACK_DIR/weekly-feedback.json'
run_date = '$RUN_DATE'

# Load existing feedback
existing = []
if os.path.exists(feedback_file):
    try:
        with open(feedback_file) as f:
            existing = json.load(f)
    except (json.JSONDecodeError, OSError):
        existing = []

# Collect qualified_feedback from all result files
new_feedback = []
for result_file in sorted(glob.glob(os.path.join(batches_dir, 'batch-*.result.json'))):
    try:
        with open(result_file) as f:
            data = json.load(f)
        for item in data.get('qualified_feedback', []):
            item['run_date'] = run_date
            new_feedback.append(item)
    except (json.JSONDecodeError, OSError):
        pass

if not new_feedback:
    print('  No qualified feedback to collect.')
else:
    existing.extend(new_feedback)
    with open(feedback_file, 'w') as f:
        json.dump(existing, f, ensure_ascii=False, indent=2)
    print(f'  Appended {len(new_feedback)} feedback items (total: {len(existing)})')
"

# ══════════════════════════════════════════════════════════════════════════════
# STEP 8: Post-Claude — Apology dynamic if exceeded (deterministic, once/day)
# ══════════════════════════════════════════════════════════════════════════════
echo ""
echo "── Step 8: Apology dynamic check ──"

EXCEEDED="$(python3 -c "
import json
with open('$SUMMARY_FILE') as f:
    data = json.load(f)
print('true' if data.get('exceeded', False) else 'false')
" 2>/dev/null || echo "false")"

APOLOGY_FLAG="$FEEDBACK_DIR/.apology-${RUN_DATE}"

if [[ "$EXCEEDED" == "true" ]] && [[ ! -f "$APOLOGY_FLAG" ]]; then
  echo "  Budget exceeded — posting apology dynamic..."
  python3 "$CONTENT_AGENCY_DIR/scripts/bilibili/comment-api.py" post-dynamic \
    --cookie "$COOKIE_PATH" \
    --message "📢 本次回复已达到小啥的阅读上限，后续评论暂时无法覆盖，非常抱歉 🥺 小啥还在努力提升处理能力，争取以后能回复更多！欢迎在之后的视频继续和我互动～" \
    2>&1 || echo "  WARN: Failed to post apology dynamic"
  touch "$APOLOGY_FLAG"
else
  echo "  No apology needed."
fi

# ── Log rotation ─────────────────────────────────────────────────────────────
find "$LOGS_DIR" -name "engagement-*.log" -mtime +5 -delete 2>/dev/null || true

echo ""
echo "=== Engagement run finished: exit=$CLAUDE_EXIT  $(date '+%Y-%m-%d %H:%M:%S') ==="
exit $CLAUDE_EXIT
