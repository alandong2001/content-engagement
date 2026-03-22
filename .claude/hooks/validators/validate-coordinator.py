#!/usr/bin/env python3
"""PreToolUse validator for the engagement coordinator.

Restricts:
- Bash: only post-replies.py and date commands
- Write: only batch drafts/results and replied-rpids.json within CONTENT_AGENCY_DIR
- Read, Agent: unrestricted (not matched)
"""

import json
import os
import re
import sys


CONTENT_AGENCY_DIR = os.environ.get(
    "CONTENT_AGENCY_DIR",
    os.path.expanduser("~/Documents/personal_projects/content-agency"),
)


# ── Bash: only approved commands ─────────────────────────────────────────────

ALLOWED_BASH_PATTERNS = [
    r"^python3\s+.*/scripts/bilibili/post-replies\.py\s",
    r"^date\s",
    r"^TZ=\S+\s+date\s",
    r"^sleep\s",
]


# ── Write: only feedback state files ─────────────────────────────────────────

ALLOWED_WRITE_PATTERNS = [
    r".*/state/feedback/.*/batches/.*\.drafts\.json$",
    r".*/state/feedback/.*/batches/.*\.result\.json$",
    r".*/state/feedback/.*/replied-rpids\.json$",
]


def deny(reason):
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }))
    sys.exit(0)


def main():
    try:
        data = json.load(sys.stdin)
    except (json.JSONDecodeError, EOFError):
        deny("Engagement validator: failed to parse hook input")

    tool_name = data.get("tool_name", "")
    tool_input = data.get("tool_input", {})

    if tool_name == "Bash":
        command = tool_input.get("command", "").strip()
        if not any(re.match(p, command) for p in ALLOWED_BASH_PATTERNS):
            deny(f"Engagement Bash restricted. Allowed: post-replies.py, date, sleep. Got: {command[:120]}")

    elif tool_name == "Write":
        file_path = tool_input.get("file_path", "")
        if not any(re.match(p, file_path) for p in ALLOWED_WRITE_PATTERNS):
            deny(f"Engagement Write restricted to batch drafts/results and replied-rpids. Got: {file_path}")

    # Read, Agent pass through
    sys.exit(0)


if __name__ == "__main__":
    main()
