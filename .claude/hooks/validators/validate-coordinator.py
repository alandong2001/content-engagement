#!/usr/bin/env python3
"""PreToolUse validator for the engagement coordinator.

Restricts:
- Read: only ~/Workspace/personal_projects/ (excluding credentials/, .env, *.key)
- Glob, Grep: block access to credentials/, .env, client_secret, *.key
- Bash: only post-replies.py and date commands
- Write: only batch drafts/results and replied-rpids.json within CONTENT_AGENCY_DIR
- Agent: unrestricted
"""

import json
import os
import re
import sys


PROJECTS_DIR = os.path.expanduser("~/Workspace/personal_projects")
CONTENT_AGENCY_DIR = os.environ.get(
    "CONTENT_AGENCY_DIR",
    os.path.join(PROJECTS_DIR, "content-agency"),
)


# ── Bash: only approved commands ─────────────────────────────────────────────

ALLOWED_BASH_PATTERNS = [
    r"^python3\s+.*/scripts/bilibili/post-replies\.py\s",
    r"^date\s",
    r"^TZ=\S+\s+date\s",
    r"^sleep\s",
]


# ── Write: only feedback state files within CONTENT_AGENCY_DIR ────────────────

_CA_ESC = re.escape(CONTENT_AGENCY_DIR)
ALLOWED_WRITE_PATTERNS = [
    rf"^{_CA_ESC}/state/feedback/.+/batches/.+\.drafts\.json$",
    rf"^{_CA_ESC}/state/feedback/.+/batches/.+\.result\.json$",
    rf"^{_CA_ESC}/state/feedback/.+/replied-rpids\.json$",
]


# ── Read: block credential and secret files ──────────────────────────────────

_SENSITIVE_PATH_PATTERNS = [
    re.compile(r"(?i)credentials?[/\\]"),
    re.compile(r"(?i)(?:^|[/\\])\.env(?:\.|$)"),
    re.compile(r"(?i)client_secret"),
    re.compile(r"(?i)(?:^|[/\\]).*\.key$"),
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

    if tool_name in ("Read", "Glob", "Grep"):
        target = tool_input.get("file_path", "") or tool_input.get("path", "") or tool_input.get("pattern", "")
        if any(p.search(target) for p in _SENSITIVE_PATH_PATTERNS):
            deny(f"Engagement {tool_name} blocked: access to credentials/secrets is forbidden. Got: {target}")
        if tool_name == "Read" and target and not target.startswith(PROJECTS_DIR):
            deny(f"Engagement Read restricted to {PROJECTS_DIR}. Got: {target}")

    elif tool_name == "Bash":
        command = tool_input.get("command", "").strip()
        if not any(re.match(p, command) for p in ALLOWED_BASH_PATTERNS):
            deny(f"Engagement Bash restricted. Allowed: post-replies.py, date, sleep. Got: {command[:120]}")

    elif tool_name == "Write":
        file_path = tool_input.get("file_path", "")
        if not any(re.match(p, file_path) for p in ALLOWED_WRITE_PATTERNS):
            deny(f"Engagement Write restricted to batch drafts/results and replied-rpids. Got: {file_path}")

    # Agent passes through
    sys.exit(0)


if __name__ == "__main__":
    main()
