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
  ~/.ask-human/sessions/*.json    sessions in Discord mode; joined to a
                                  session through the parent pids they list
  tmux                            which pane a live session runs in

With --emacsclient CMD, the Emacs on this machine that runs the sessions
(agent-tree-host.el loaded in its server) is asked too: its agent-tree knows
the real agent-shell status, titles and summaries, and which sessions it hosts
(those can take instructions).  CMD is split like a shell would and $VARS are
expanded, e.g. '$HOME/.local/bin/emacsclient'.  No Emacs is ever contacted
without it; everything above works either way.

Set HOME to point it at a different tree (for tests).  Never reads the *.key
files or ~/.ask-human/.env.

Output (one JSON object):
  {"version": 1, "host": str, "time": epoch, "tmux": bool,
   "sessions": [{"sid", "cwd", "title", "title_source", "alive", "pid",
                 "status", "activity", "started", "first_prompt",
                 "last_prompt", "last_text", "fork_parent", "entrypoint",
                 "tmux": {"session", "window", "pane"} | null,
                 "discord": {"thread", "waiting", "updated"} | null,
                 "emacs": {"title", "title_source", "emoji", "status",
                           "summary", "busy", "buffer"} | null}],
   "emacs": bool}
"""

import argparse
import base64
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
CLAUDE = Path(os.environ.get("AGENT_TREE_CLAUDE_DIR", HOME / ".claude"))
ASK_HUMAN = Path(os.environ.get("ASK_HUMAN_STATE_DIR", HOME / ".ask-human" / "sessions"))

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
                            "updated": data.get("updated")}
                break
    return out


def emacs_export(command):
    """Ask the Emacs reached by COMMAND (an emacsclient command line) for its
    sessions; None if there is none, or no answer."""
    if not command:
        return None
    cmd = [os.path.expandvars(os.path.expanduser(w)) for w in shlex.split(command)]
    if not (os.path.exists(cmd[0]) or shutil.which(cmd[0])):
        return None
    request = base64.b64encode(json.dumps({"op": "export"}).encode()).decode()
    try:
        out = subprocess.run(cmd + ["-e", '(agent-tree-host-call "%s")' % request],
                             capture_output=True, text=True, timeout=6)
    except Exception:
        return None
    match = re.search(r'"([A-Za-z0-9+/=]+)"', out.stdout or "")
    if out.returncode != 0 or not match:
        return None
    try:
        data = json.loads(base64.b64decode(match.group(1)).decode("utf-8"))
    except Exception:
        return None
    return data if data.get("ok") else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=float, default=3.0,
                    help="include closed sessions touched within this many days")
    ap.add_argument("--max", type=int, default=60, help="most sessions to describe")
    ap.add_argument("--emacsclient", default=None,
                    help="emacsclient command reaching the Emacs that hosts the sessions")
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

    # What this machine's Emacs knows about the sessions it runs.
    exported = emacs_export(args.emacsclient)
    if exported:
        by_sid = {s["sid"]: s for s in sessions}
        for e in exported.get("sessions") or []:
            sid = e.get("sid")
            if not sid:
                continue  # still starting: no session id yet
            info = {k: e.get(k) for k in ("title", "title_source", "emoji", "status",
                                          "summary", "busy", "buffer")}
            if sid in by_sid:
                by_sid[sid]["emacs"] = info
                by_sid[sid]["alive"] = True
            else:  # e.g. so new its transcript isn't written yet
                sessions.append({
                    "sid": sid, "cwd": e.get("cwd"), "title": e.get("title"),
                    "title_source": "emacs", "alive": True, "pid": None,
                    "status": "busy" if e.get("busy") else "idle",
                    "activity": e.get("activity") or now, "started": None,
                    "first_prompt": None, "last_prompt": None, "last_text": None,
                    "fork_parent": e.get("fork_parent_sid"), "entrypoint": None,
                    "tmux": None, "discord": None, "emacs": info,
                })
        sessions.sort(key=lambda s: s["activity"] or 0, reverse=True)

    json.dump({"version": 1, "host": socket.gethostname(), "time": now,
               "tmux": bool(panes), "emacs": bool(exported), "sessions": sessions},
              sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
