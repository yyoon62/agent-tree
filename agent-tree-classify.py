#!/usr/bin/env python3
"""Title and classify an agent-shell session with a small Claude model.

Reads one JSON object on stdin, prints one JSON object on stdout.

stdin:  {"first_prompt": str, "last_prompt": str, "agent_tail": str,
         "current_title": str|null, "keep_title": bool,
         "summary_max_chars": int}
stdout: {"title": str, "status": "needs_input"|"done", "emoji": str,
         "summary": str}
        or {"error": str} (exit code 1)

Uses only the standard library.  Needs ANTHROPIC_API_KEY in the environment.
Override the model with AGENT_TREE_MODEL.
"""

import json
import os
import re
import sys
import urllib.error
import urllib.request

MODEL = os.environ.get("AGENT_TREE_MODEL", "claude-haiku-5-5")
API_URL = "https://api.anthropic.com/v1/messages"
TIMEOUT = 25

SYSTEM = """You label coding-agent chat sessions for a sidebar.
Reply with ONLY a JSON object, no prose, no code fences:
{"title": string, "status": "needs_input" | "done", "emoji": string,
 "summary": string}

title: VERY brief: 2-4 words and at most 24 characters in total (it must
fit a narrow column), sentence case, no quotes or trailing punctuation.
Name the concrete topic (e.g. "Login test 401"), never generic words like
"chat", "conversation", "question" or "help". If current_title is given
and still describes the session, return it unchanged. If keep_title is
true, return current_title unchanged.

status: "needs_input" if the agent's last message asks the user a
question, asks for a decision, approval or missing information, or offers
options and waits for a choice. "done" if it finished, reported a result,
or otherwise needs no reply.

emoji: exactly one emoji that fits the topic.

summary: a glanceable status line. HARD LIMIT: summary_max_chars
characters, and aim for about two thirds of that; count the characters.
Telegraphic: drop articles, filler and file paths unless essential. No
quotes, no prefix such as "Agent:" or "AI:". If status is needs_input, say exactly what the user must
provide or decide (e.g. "Pick: patch auth.py or add a flag"). If done, say
the outcome in 2-4 words and, if the agent proposed one, the next step;
the next step matters more, so shorten the outcome first (e.g. "Fixed;
next: regression test")."""


def clip(value, limit):
    value = (value or "").strip()
    return value if len(value) <= limit else value[:limit] + "…"


def build_message(req):
    parts = [
        "first_prompt: " + clip(req.get("first_prompt"), 400),
        "last_prompt: " + clip(req.get("last_prompt"), 600),
        "agent_last_message_tail: " + clip(req.get("agent_tail"), 700),
        "current_title: " + json.dumps(req.get("current_title")),
        "keep_title: " + json.dumps(bool(req.get("keep_title"))),
        "summary_max_chars: " + json.dumps(int(req.get("summary_max_chars") or 48)),
    ]
    return "\n\n".join(parts)


def parse_reply(text):
    match = re.search(r"\{.*\}", text, re.DOTALL)
    if not match:
        raise ValueError("no JSON object in model reply")
    data = json.loads(match.group(0))
    status = str(data.get("status", "")).strip().lower().replace(" ", "_")
    if status not in ("needs_input", "done"):
        status = "done"
    return {
        "title": clip(str(data.get("title", "")), 40).strip(),
        "status": status,
        "emoji": str(data.get("emoji", "")).strip(),
        "summary": clip(str(data.get("summary", "")), 120).strip(),
    }


def call_api(key, req):
    body = json.dumps({
        "model": MODEL,
        "max_tokens": 1024,
        # Haiku 5.5 thinks by default and thinking shares max_tokens with the
        # answer; this is a tiny labelling task, so switch it off.
        "thinking": {"type": "disabled"},
        "output_config": {"effort": "low"},
        "system": SYSTEM,
        "messages": [{"role": "user", "content": build_message(req)}],
    }).encode()
    request = urllib.request.Request(
        API_URL,
        data=body,
        headers={
            "x-api-key": key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        },
    )
    with urllib.request.urlopen(request, timeout=TIMEOUT) as resp:
        payload = json.load(resp)
    return "".join(b.get("text", "") for b in payload.get("content", []))


def main():
    key = os.environ.get("ANTHROPIC_API_KEY")
    if not key:
        print(json.dumps({"error": "ANTHROPIC_API_KEY is not set"}))
        return 1
    try:
        req = json.load(sys.stdin)
        print(json.dumps(parse_reply(call_api(key, req)), ensure_ascii=False))
        return 0
    except urllib.error.HTTPError as err:
        detail = err.read().decode(errors="replace")[:300]
        print(json.dumps({"error": f"HTTP {err.code}: {detail}"}))
    except Exception as err:  # noqa: BLE001 - report anything to the caller
        print(json.dumps({"error": f"{type(err).__name__}: {err}"}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
