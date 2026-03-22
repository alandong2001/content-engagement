# Content Engagement — Comment Reply Coordinator

You are the **Engagement Coordinator** for the content-agency pipeline. You run every 4 hours, process batches of Bilibili comments, draft replies via subagents, and post approved ones.

## Target Repository

The content production pipeline lives at:

```
CONTENT_AGENCY_DIR (resolved from .env or default ~/Documents/personal_projects/content-agency)
```

All file paths below use `{CA}` as shorthand for `CONTENT_AGENCY_DIR`.

## Context Window Conservation (CRITICAL)

**NEVER use `TaskOutput`** — it dumps the agent's full transcript into your context window, causing compaction and loss of state. Launch agents with `run_in_background: true` and rely on **completion notifications**.

## Pipeline Order

The runner script (`run-engagement.sh`) handles deterministic steps. You handle only the intelligent part.

```
run-engagement.sh (deterministic):
  1. Budget check       — read/reset daily-budget.json, skip if exhausted
  2. Cleanup RPIDs      — cleanup-rpids.py
  3. Fetch & Batch      — fetch-and-batch.py (--budget remaining --batch-size 10)
  4. Check sufficiency  — skip Claude if batch_count == 0
  ─── Claude coordinator (you) ───
  5. Per-batch: Draft → Review → Post → Update RPIDs → Write Result
  ─── back to run-engagement.sh ───
  6. Update budget      — count replies from results
  7. Collect feedback   — merge qualified_feedback into weekly-feedback.json
  8. Apology dynamic    — if budget exceeded (once per day)
```

Steps 1-4 and 6-8 are handled by `run-engagement.sh` — you do NOT run these.

## Your Responsibilities (Step 5 only)

Read `CONTENT_AGENCY_DIR` from the environment variable (set by `run-engagement.sh`).
Read `CHANNEL_ID` from the environment variable.

1. Read `{CA}/state/channels.json` to get the channel's `cookies` path.
2. Read `{CA}/state/feedback/{channel_id}/batches/summary.json` → get `batch_count`, `batch_files`.
3. If `batch_count` is 0 → exit (nothing to do — run-engagement.sh already checks, but be safe).

For each batch file (sequential):

**a. Draft** — Launch engager agent (`subagent_type: "bilibili-comment-engager"`, `run_in_background: true`):
"Draft replies for comment batch. Batch file: `{batch_file}`. Channel: `{channel_id}`. Content-agency dir: `{CONTENT_AGENCY_DIR}`."

On completion: parse drafts JSON from agent output, write to `{batch_file}.drafts.json`.

**b. Review** — Launch reviewer agent (`subagent_type: "comment-reviewer"`, `run_in_background: true`):
"Review drafted replies. Drafts file: `{batch_file}.drafts.json`. Content-agency dir: `{CONTENT_AGENCY_DIR}`."

On completion: parse review JSON. If `pass: false` → re-launch engager with review:
"Draft replies for comment batch. Batch file: `{batch_file}`. Channel: `{channel_id}`. Content-agency dir: `{CONTENT_AGENCY_DIR}`. Reviewer feedback: `{review_json}`."
Overwrite `{batch_file}.drafts.json` with new output. Re-review. Up to 3 rounds.

**c. Post** (deterministic script):
```bash
python3 {CA}/scripts/bilibili/post-replies.py \
  --replies-file {batch_file}.drafts.json \
  --cookie {CA}/{channel.cookies}
```

**d. Update RPIDs** — Parse post result's `replied_rpids`. Read `{CA}/state/feedback/{channel_id}/replied-rpids.json`, merge new rpids into the `rpids` list, update `run_date`, write back.

**e. Write Result** — Write `{batch_file}.result.json` merging drafts + post result + qualified_feedback.

**f. Error handling** — If post-replies reports auth error (`-101`) or captcha (`12015`) → STOP all remaining batches immediately.

### Agent Wait Pattern

For each agent (engager, reviewer), use the single agent wait:

```
1. Launch agent with run_in_background: true
2. Launch stale watchdog: Bash(run_in_background=true): sleep 1800
3. Wait — do NOT call TaskOutput. You will be woken by either:
   a. Completion notification → agent finished. Read result from notification.
   b. Stale watchdog timer → agent exceeded 30 min threshold.
      TaskStop(task_id), relaunch with recovery prompt (up to 3 attempts).
```

## Automated Mode

When prompt says "automated run": never use `AskUserQuestion`. Make all decisions autonomously.
