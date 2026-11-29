#!/usr/bin/env python3
"""Print a JSON snapshot of this machine's Claude Code sessions, for agent-tree.

Read-only and standard-library only.  agent-tree on another machine pipes this
script to `python3 -` over ssh, so nothing has to be installed here:

    ssh pi python3 - --days 3 < agent-tree-snapshot.py

It can also run locally (that is how it is tested).  It reads:

  ~/.claude/sessions/<pid>.json   one file per live Claude process: session
                                  id, cwd, busy/idle, auto name
  ~/.claude/projects/*/<id>.jsonl transcripts: title, first/last messages,
                                  fork parent, last activity
  ~/.ask-human/groot/status.json  sessions run or relayed by groot (the Discord
                                  daemon), by session id: thread and state
  ~/.ask-human/sessions/*.json    sessions in Discord mode; joined to a
                                  session through the parent pids they list
  tmux                            which pane a live session runs in
  ~/.local/share/opencode/opencode.db
                                  OpenCode's sessions (SQLite, opened read-only)

Set HOME to point it at a different tree (for tests).  Never reads the *.key
files or ~/.ask-human/.env.

Output (one JSON object):
  {"version": 1, "host": str, "home": str, "time": epoch, "tmux": bool,
   "sessions": [{"sid", "agent", "cwd", "title", "title_source", "alive", "pid",
                 "status", "activity", "started", "first_prompt",
                 "last_prompt", "last_text", "fork_parent", "entrypoint",
                 "tmux": {"session", "window", "pane"} | null,
                 "discord": {"thread", "waiting", "updated",
                             "groot", "working"} | null}]}
"""

import argparse
import json
import os
import re
import socket
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
CLAUDE = Path(os.environ.get("AGENT_TREE_CLAUDE_DIR", HOME / ".claude"))
ASK_HUMAN = Path(os.environ.get("ASK_HUMAN_STATE_DIR", HOME / ".ask-human" / "sessions"))
GROOT_STATUS = ASK_HUMAN.parent / "groot" / "status.json"
OPENCODE_DB = Path(os.environ.get("AGENT_TREE_OPENCODE_DB",
                                  HOME / ".local" / "share" / "opencode" / "opencode.db"))

HEAD_BYTES = 64 * 1024
TAIL_BYTES = 256 * 1024
NOISE = re.compile(r"^\s*<(system-reminder|command-|local-command)")


def load_json(path):
    try:
        with open(path, "rb") as fh:
            return json.load(fh)
    except Exception:
        return None


def alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except Exception:
        return False


_ppids = {}


def ppid(pid):
    """Parent pid via ps (works on Linux and macOS); 0 when unknown."""
    if pid not in _ppids:
        try:
            out = subprocess.run(
                ["ps", "-o", "ppid=", "-p", str(pid)],
                capture_output=True, text=True, timeout=3,
            ).stdout.strip()
            _ppids[pid] = int(out) if out else 0
        except Exception:
            _ppids[pid] = 0
    return _ppids[pid]


def clip(text, limit):
    text = (text or "").strip()
    return text if len(text) <= limit else text[:limit].rstrip() + "…"


def tail_clip(text, limit):
    """Keep the END of text (the part that says where things stand)."""
    text = (text or "").strip()
    return text if len(text) <= limit else "…" + text[-limit:].lstrip()


def entry_text(entry):
    """(role, text) for a plain chat message entry, else None."""
    kind = entry.get("type")
    if kind not in ("user", "assistant") or entry.get("isMeta") is True:
        return None
    msg = entry.get("message") or {}
    content = msg.get("content")
    if isinstance(content, str):
        text = content
    elif isinstance(content, list):
        if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None
        text = "\n\n".join(
            b.get("text", "") for b in content
            if isinstance(b, dict) and b.get("type") == "text"
        )
    else:
        return None
    if not text.strip() or NOISE.match(text):
        return None
    return kind, text


def read_ends(path):
    """Lines from the start and end of a (possibly huge) transcript."""
    size = path.stat().st_size
    with open(path, "rb") as fh:
        head = fh.read(min(size, HEAD_BYTES))
        if size <= HEAD_BYTES:
            # Small file: we already have all of it, so the "tail" is the same lines.
            lines = head.split(b"\n")
            return lines, lines
        tail = b""
        if size > HEAD_BYTES:
            fh.seek(max(HEAD_BYTES, size - TAIL_BYTES))
            tail = fh.read()
            tail = tail.split(b"\n", 1)[1] if b"\n" in tail else b""
    head_lines = head.split(b"\n")
    if size > HEAD_BYTES:
        head_lines = head_lines[:-1]  # the last head line may be cut off
    return head_lines, tail.split(b"\n")


def parse(lines):
    for line in lines:
        if len(line) > 2:
            try:
                yield json.loads(line)
            except Exception:
                continue


def describe_transcript(path):
    """Everything agent-tree wants from one transcript file."""
    head_lines, tail_lines = read_ends(path)
    info = {"cwd": None, "fork_parent": None, "first_prompt": None,
            "ai_title": None, "custom_title": None,
            "last_prompt": None, "last_text": None}
    for entry in parse(head_lines):
        info["cwd"] = info["cwd"] or entry.get("cwd")
        fork = entry.get("forkedFrom")
        if isinstance(fork, dict) and not info["fork_parent"]:
            info["fork_parent"] = fork.get("sessionId")
        if info["first_prompt"] is None:
            hit = entry_text(entry)
            if hit and hit[0] == "user":
                info["first_prompt"] = clip(hit[1], 400)
    for entry in list(parse(head_lines)) + list(parse(tail_lines)):
        if entry.get("type") == "ai-title" and entry.get("aiTitle"):
            info["ai_title"] = entry["aiTitle"]
        elif entry.get("type") == "custom-title" and entry.get("customTitle"):
            info["custom_title"] = entry["customTitle"]
    for entry in reversed(list(parse(tail_lines))):
        hit = entry_text(entry)
        if not hit:
            continue
        if hit[0] == "assistant" and info["last_text"] is None:
            info["last_text"] = tail_clip(hit[1], 1000)
        elif hit[0] == "user" and info["last_prompt"] is None:
            info["last_prompt"] = clip(hit[1], 400)
        if info["last_text"] and info["last_prompt"]:
            break
    return info


def live_sessions():
    """{session id: facts} for Claude processes that are running."""
    found = {}
    for path in (CLAUDE / "sessions").glob("*.json"):  # never the *.key files
        data = load_json(path)
        if not data or not data.get("sessionId") or not data.get("pid"):
            continue
        if not alive(data["pid"]):
            continue
        sid = data["sessionId"]
        if sid not in found or (data.get("updatedAt") or 0) > (found[sid].get("updatedAt") or 0):
            found[sid] = data
    return found


def tmux_panes():
    """{pane pid: {session, window, pane}} for every tmux pane, or {}."""
    try:
        out = subprocess.run(
            ["tmux", "list-panes", "-a", "-F",
             "#{pane_pid}\t#{session_name}\t#{window_index}\t#{pane_id}"],
            capture_output=True, text=True, timeout=3,
        )
    except Exception:
        return {}
    panes = {}
    if out.returncode == 0:
        for line in out.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) == 4 and parts[0].isdigit():
                panes[int(parts[0])] = {"session": parts[1], "window": parts[2], "pane": parts[3]}
    return panes


def tmux_for(pid, panes):
    """The tmux pane a process lives in: walk up its parents to a pane pid."""
    for _ in range(40):
        if pid in panes:
            return panes[pid]
        pid = ppid(pid)
        if pid <= 1:
            return None
    return None


def discord_for(live):
    """{session id: {thread, waiting, updated}} from ask-human's state files.

    A state file lists the pids above the MCP server; one of them is the Claude
    process, whose own session file gives the session id.
    """
    pid_to_sid = {int(d["pid"]): sid for sid, d in live.items()}
    out = {}
    for path in ASK_HUMAN.glob("*.json"):
        data = load_json(path)
        if not data or not data.get("pid") or not alive(data["pid"]):
            continue
        for pid in [data["pid"]] + list(data.get("ancestors") or []):
            sid = pid_to_sid.get(int(pid))
            if sid:
                out[sid] = {"thread": data.get("thread"),
                            "waiting": bool(data.get("waiting")),
                            "updated": data.get("updated"),
                            "groot": False, "working": False}
                break
    for sid, st in groot_status().items():
        if st.get("state") not in ("working", "waiting") and not st.get("handoff"):
            continue  # an idle groot thread is just a closed session
        d = out.setdefault(sid, {"thread": None, "waiting": False, "updated": None})
        d.update(thread=d["thread"] or st.get("thread"), groot=True,
                 waiting=d["waiting"] or st.get("state") == "waiting",
                 working=st.get("state") == "working",
                 updated=max(d["updated"] or 0, st.get("updated") or 0) or None)
    return out


def groot_status():
    """{session id: {thread, thread_id, state, updated, handoff}} from groot, or {}.
    state is "working" (a Discord turn is queued or running), "waiting" (it replied
    and it's your move) or "idle"; handoff means a terminal session was handed to it."""
    data = load_json(GROOT_STATUS)
    return data if isinstance(data, dict) else {}


def opencode_sessions(now, days, limit):
    """Recent top-level OpenCode sessions, in the same shape as Claude's.

    OpenCode keeps everything in one SQLite database, opened read-only here.
    It has no per-process session files, so a session counts as alive (open
    somewhere) only while it is in a turn: busy since it was last idle.
    Returns [] when OpenCode isn't installed or its schema isn't understood.
    """
    if not OPENCODE_DB.exists():
        return []
    try:
        con = sqlite3.connect(f"file:{OPENCODE_DB}?mode=ro", uri=True, timeout=2)
    except Exception:
        return []
    out = []
    try:
        con.row_factory = sqlite3.Row
        rows = con.execute(
            "SELECT id, directory, title, fork_session_id, time_created, time_updated,"
            " time_busy, time_idle FROM session_v2"
            " WHERE parent_id IS NULL AND time_archived IS NULL AND time_updated >= ?"
            " ORDER BY time_updated DESC LIMIT ?",
            (int((now - days * 86400) * 1000), limit)).fetchall()
        for r in rows:
            sid = r["id"]
            users = [m["text"] for m in (
                json_or_none(d) for (d,) in con.execute(
                    "SELECT data FROM session_message WHERE session_id = ? AND type = 'user'"
                    " ORDER BY seq", (sid,)))
                if isinstance(m, dict) and isinstance(m.get("text"), str) and m["text"].strip()]
            if not users and not r["title"]:
                continue  # opened but never used
            last_ai = con.execute(
                "SELECT id FROM session_message WHERE session_id = ? AND type = 'assistant'"
                " ORDER BY seq DESC LIMIT 1", (sid,)).fetchone()
            last_text = None
            if last_ai:
                texts = [p.get("text", "") for p in (
                    json_or_none(d) for (d,) in con.execute(
                        "SELECT data FROM session_part WHERE message_id = ? AND type = 'text'"
                        " ORDER BY ordinal", (last_ai[0],)))
                    if isinstance(p, dict)]
                joined = "\n\n".join(t for t in texts if t.strip())
                last_text = tail_clip(joined, 1000) if joined else None
            busy = bool(r["time_busy"]) and (r["time_idle"] or 0) < r["time_busy"]
            out.append({
                "sid": sid, "agent": "opencode", "cwd": r["directory"],
                "title": r["title"], "title_source": "ai" if r["title"] else None,
                "alive": busy, "pid": None, "status": "busy" if busy else None,
                "activity": r["time_updated"] / 1000.0,
                "started": r["time_created"] / 1000.0,
                "first_prompt": clip(users[0], 400) if users else None,
                "last_prompt": clip(users[-1], 400) if users else None,
                "last_text": last_text,
                "fork_parent": r["fork_session_id"], "entrypoint": "opencode",
                "tmux": None, "discord": None,
            })
    except sqlite3.Error:
        return out
    finally:
        con.close()
    return out


def json_or_none(text):
    try:
        return json.loads(text)
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=float, default=3.0,
                    help="include closed sessions touched within this many days")
    ap.add_argument("--max", type=int, default=60, help="most sessions to describe")
    args = ap.parse_args()

    now = time.time()
    live = live_sessions()
    panes = tmux_panes()
    discord = discord_for(live)

    transcripts = {}
    for path in (CLAUDE / "projects").glob("*/*.jsonl"):
        try:
            transcripts[path.stem] = (path, path.stat().st_mtime)
        except OSError:
            continue
    wanted = {sid for sid in live if sid in transcripts}
    # groot sessions working or waiting on you are worth showing however old they are
    wanted |= {sid for sid, d in discord.items() if d.get("groot") and sid in transcripts
               and (d["working"] or d["waiting"])}
    recent = sorted(transcripts, key=lambda s: transcripts[s][1], reverse=True)
    for sid in recent:
        if len(wanted) >= args.max:
            break
        if now - transcripts[sid][1] <= args.days * 86400:
            wanted.add(sid)

    sessions = []
    for sid in wanted:
        path, mtime = transcripts[sid]
        try:
            info = describe_transcript(path)
        except Exception:
            continue
        facts = live.get(sid)
        if info["custom_title"]:
            title, source = info["custom_title"], "custom"
        elif facts and facts.get("name"):
            title, source = facts["name"], "name"
        elif info["ai_title"]:
            title, source = info["ai_title"], "ai"
        else:
            title, source = None, None
        activity = mtime
        if facts and facts.get("updatedAt"):
            activity = max(activity, facts["updatedAt"] / 1000.0)
        sessions.append({
            "sid": sid,
            "cwd": (facts or {}).get("cwd") or info["cwd"],
            "title": title,
            "title_source": source,
            "alive": bool(facts),
            "pid": facts["pid"] if facts else None,
            "status": facts.get("status") if facts else None,
            "activity": activity,
            "started": (facts["startedAt"] / 1000.0) if facts and facts.get("startedAt") else None,
            "first_prompt": info["first_prompt"],
            "last_prompt": info["last_prompt"],
            "last_text": info["last_text"],
            "fork_parent": info["fork_parent"],
            "entrypoint": facts.get("entrypoint") if facts else None,
            "tmux": tmux_for(int(facts["pid"]), panes) if facts and panes else None,
            "discord": discord.get(sid),
        })
    sessions.sort(key=lambda s: s["activity"], reverse=True)

    # A live process whose transcript we could not read is still worth showing.
    for sid, facts in live.items():
        if sid in {s["sid"] for s in sessions}:
            continue
        sessions.append({
            "sid": sid, "cwd": facts.get("cwd"), "title": facts.get("name"),
            "title_source": "name" if facts.get("name") else None, "alive": True,
            "pid": facts["pid"], "status": facts.get("status"),
            "activity": (facts.get("updatedAt") or 0) / 1000.0,
            "started": (facts.get("startedAt") or 0) / 1000.0 or None,
            "first_prompt": None, "last_prompt": None, "last_text": None,
            "fork_parent": None, "entrypoint": facts.get("entrypoint"),
            "tmux": tmux_for(int(facts["pid"]), panes) if panes else None,
            "discord": discord.get(sid),
        })

    for s in sessions:
        s["agent"] = "claude-code"
    sessions.extend(opencode_sessions(now, args.days, args.max))
    sessions.sort(key=lambda s: s["activity"] or 0, reverse=True)

    json.dump({"version": 1, "host": socket.gethostname(), "home": str(HOME), "time": now,
               "tmux": bool(panes), "sessions": sessions},
              sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
