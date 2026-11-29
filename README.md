# agent-tree

A tree view of your [agent-shell](https://github.com/xenodium/agent-shell) sessions for Emacs. Every session is listed under the one it was forked from, with a status, its age and a one-line summary of where it stands, so you can run many agent topics at once and still find your way around.

**Status: private, work in progress.** The code as developed in `~/.emacs.d/config`, now split into modules. Not yet packaged for others: it still binds `C-c v t` itself, the Discord module is always loaded, the model calls are on by default, and no license is chosen. See "Before sharing" below.

## What you get

```
Agent sessions  ● needs input 1  ◐ working  ✓ done 2  ✗ error  ○ idle  · closed
SESSION                                     AGE  SUMMARY
▾ 🐛 Login flow                          ● 2m   Pick: patch auth.py or add flag
  • 🧪 Login tests                       ✓ 5m   42 pass; next: boundary test
• 🔭 Wedding notes ↳ Venue research      · 3d   venue shortlist
```

- Live status per session (needs you, working, done, error, idle, closed) and a summary of what it needs from you or what finished.
- Auto titles and emoji, short enough for the column. A name you choose yourself is never touched.
- Fold, filter (status, text, directory, recent activity), archive.
- Move sessions around org-style (`M-j/k/h/l`, replant) while the real fork lineage is kept separately and can be restored.
- Closed sessions stay in the tree and resume from where they were, also after an Emacs restart.
- Open as a bottom panel (so your session stays visible) or as the whole window.
- Sessions on another machine (e.g. a Raspberry Pi) appear in the same view, tagged, with the same status, age, summary and Discord badge. `RET` opens one here in a normal agent-shell buffer whose agent runs on that machine; `t` starts a new one there. See "Remote hosts".

## Requirements

- Emacs with [agent-shell](https://github.com/xenodium/agent-shell) running Claude Code, [OpenCode](https://opencode.ai), or both (see "Agents").
- For Claude sessions, Claude Code's session files in `~/.claude/projects/` (fork lineage and last-message backfill read them).
- Python 3 and `ANTHROPIC_API_KEY` visible to Emacs, for titles, status and summaries (optional: without them simpler heuristics are used).
- [evil](https://github.com/emacs-evil/evil) is optional; the keys below are vim-style.

## Use

Load `agent-tree.el` and run `M-x agent-tree` (currently also bound to `C-c v t`; `C-u` gives the other layout, panel or whole window).

| Key | Does |
|---|---|
| `j` `k` `gg` `G` | normal motion |
| `RET` | open the session (resume a closed one) |
| `o` / `O` | open in the other pane / here |
| `h` / `l`, `TAB`, `za` `zo` `zc` `zM` `zR`, `z1`..`z9` | folding |
| `n` / `N` | new empty session here / in a directory (and with an agent) you pick |
| `f` | fork (keeps the whole conversation) |
| `R` | rename (yours, never auto-changed) |
| `E` | set the emoji |
| `a` / `s` | archive / show archived |
| `F` | filter: `s` status, `t` text, `d` directory, `g` agent, `a` active within, `c` clear |
| `i` / `I` | send an instruction to the session (queued if it's busy) / stop its current turn, without opening it (any session open here, local or remote) |
| `t` | new session whose agent runs on a remote host, in a directory there (asks which agent if you have several) |
| `M-j` `M-k` | move down / up among siblings (with its forks) |
| `M-h` / `M-l` | out of its parent / into the sibling above |
| `r` (or `P`) | replant anywhere, picked from a list |
| `u` / `U` | undo the last move / put back under the session it was forked from |
| `gr` / `gR` | redraw and re-check remote hosts now / ask the model to re-title and re-summarize |
| `x` | kill the buffer, or forget a closed session |
| `q` | quit the panel |

Titles rank by who set them (you > the agent > the model > the first-prompt guess); the model names a session once, and only `gR` renames it again. Everything is saved to `agent-tree-file` (default `~/.emacs.d/agent/tree.eld`).

## Agents (Claude Code, OpenCode, …)

Each session remembers which agent runs it (agent-shell's identifier, e.g. `claude-code` or `opencode`), so it is always resumed with that agent: a session id means nothing to another one. Sessions saved before this was tracked count as Claude.

```elisp
(setopt agent-tree-agents '(claude-code opencode))   ; the first is the default
```

- `n` starts the first agent in `agent-tree-agents`; `N` and `t` ask which one when there are several. A fork (`f`) keeps its parent's agent. With `agent-tree-agents` nil, new sessions start however agent-shell would (`agent-shell-preferred-agent-config`).
- Rows of an agent listed in `agent-tree-agent-tags` get a short tag (`oc` for OpenCode); `F g` filters by agent.
- Status, titles and summaries come from agent-shell's events, which are the same for every agent. Only the Claude transcript readers (fork lineage of forks made outside the tree, last-message backfill) are Claude-only; other agents' forks are recorded when they are made.
- On a remote host the snapshot lists OpenCode's sessions too, from its SQLite database (`~/.local/share/opencode/opencode.db`, opened read-only). OpenCode has no per-process session files, so a session counts as open there only while it is in a turn.

## Remote hosts (e.g. a Raspberry Pi)

Agents can run on another machine (e.g. an always-on Raspberry Pi) while you work with them here, in the same agent-shell buffers as local sessions. Off by default.

**How it works.** Everything agent-related lives on the host: the ACP agent (`claude-agent-acp`, or another provider's), its tools and MCP servers, your files and the saved sessions. This machine only runs the agent-shell buffer:

```
 this machine                          host (e.g. the Pi)
 agent-shell buffer  ── ssh pipe ──▶  claude-agent-acp ─▶ claude ─▶ tools, MCP
 (prompt, output)    ◀─ ACP JSON ──                  └─▶ files, ~/.claude/projects
```

- *Running.* A remote session's agent is started as `ssh HOST PATH=… claude-agent-acp`. Only ACP messages cross the network; files are read and edited on the host by the agent's own tools (agent-shell's client-side file access is off for these buffers, as are its transcripts and `@` file completion). The buffer sits in an empty placeholder directory, `agent-tree-remote-mirror-dir`/HOST/remote/path/, which agent-shell's path resolver turns back into the host's path.
- *Connection drops.* The agent exits with the ssh connection, so a turn in progress stops. The session is saved on the host: `RET` resumes it by its session id and replays the history (`agent-tree-remote-restore`).
- *Looking.* While the tree is visible (every `agent-tree-remote-interval`, 30 s) it runs `agent-tree-snapshot.py` on the host over `ssh`. The script is sent on stdin, so nothing is installed for it; it reads `~/.claude`, OpenCode's database, the ask-human state files and tmux there. The call is an asynchronous subprocess with a hard timeout (`agent-tree-remote-timeout`) on a shared connection, never TRAMP: it can't block Emacs, and later checks take a fraction of a second.

**What you see.** Remote rows are tagged (`pi`) in their own section under the local ones (`agent-tree-remote-placement` = `mixed` mixes them in). A session open here is one row: status, title and summary come from its buffer, like a local session; Discord state comes from the host, including sessions run by groot (ask-human's Discord daemon): one groot is running a turn of shows as working (`◐`), one it replied in shows as needs-input (`●`) with the Discord badge, though no process is alive between turns. `RET` on a session not open here resumes it here (asking first if another process on the host has it open; one in tmux there attaches to its pane instead). An unreachable host's rows turn gray with a `?` and the section header says why (`agent-tree-remote-unreachable` = `hide` removes them); nothing hangs. Rename, archive, move and filter work on remote rows and survive the next sync; `i`, `I`, `f`, `gR` and `x` need the session open here.

**Setup.**
1. On the host: the agent installed and logged in (e.g. `claude-agent-acp` and Claude Code, and/or `opencode`), `python3`, and `ssh` key login from this machine. Nothing else; no Emacs needed there.
2. Here: `(setopt agent-tree-remote-hosts '(("pi" :ssh "pi")))`. If the agent isn't on a non-interactive shell's PATH there, set `agent-tree-remote-agent-env` (default puts `~/.local/node/bin`, `~/.local/bin` and `~/.opencode/bin` first), or `:env` per host.

**Tested** with fake `ssh` programs and a fake agent-shell (paths, buffer settings, one row per session, `RET`/`t`/`i`/`I`, dropped connections), with the real agent-shell (its agent is started through ssh), and against a real Pi: a new session ran there, the connection was cut, and `RET` resumed it with its history and context.

## Privacy

Remote hosts are reached only over your own `ssh`; the snapshot and the agent connection go nowhere else. After each finished turn, one small Claude Haiku call receives the first prompt (up to 400 characters), the last prompt (600), the end of the agent's last message (700) and the current title. Set `agent-tree-llm-enabled` to nil to turn that off.

## Layout

| File | What's in it |
|---|---|
| `agent-tree.el` | entry point: loads the modules, the major mode and key map, the `agent-tree` command |
| `agent-tree-core.el` | options, faces, the saved store, the tree structure |
| `agent-tree-status.el` | per-session status and live refresh |
| `agent-tree-titles.el` | titles: who set them, buffer names |
| `agent-tree-llm.el` | the model calls (titles, status, emoji, summaries) |
| `agent-tree-events.el` | agent-shell events, syncing live buffers, recording forks |
| `agent-tree-discord.el` | Discord-mode (ask-human) badge and legend; merges groot's `~/.ask-human/groot/status.json` by session id |
| `agent-tree-remote.el` | sessions on other machines: background ssh checks, rows, agent-shell buffers whose agent runs there, `RET` / `t` / `i` / `I` |
| `agent-tree-snapshot.py` | the script sent to a remote host to list its sessions (read-only, standard library only) |
| `agent-tree-render.el` | rows, columns, legend, filter, refresh |
| `agent-tree-commands.el`, `agent-tree-moves.el` | the commands; org-style moving, new sessions |
| `agent-tree-classify.py` | the helper script that calls Haiku |

Loading `agent-tree.el` alone is enough: it finds its modules next to itself, and loading it again re-reads them all. `tools/split-modules.py` is what cut the original single file into these modules. It is kept so a branch written against the single-file version can be converted instead of ported by hand.

## Tests

```
test/run.sh            # all tests, headless Emacs (or: make test)
test/run.sh filter     # only tests with "filter" in their name
```

Tests simulate agent-shell with stubs and write only to a scratch directory, never to your real tree data. `test-no-tree-context` uses the real agent-shell code and is skipped unless it's found (`AGENT_SHELL_BUILD`).

## Before sharing

- Take the global key binding out of the package.
- Move the Discord section (needs the author's private `ask-human` setup) into an optional file.
- Default the model calls to off, or make opting in very visible.
- It uses a few private agent-shell functions (`agent-shell--start` and friends); an agent-shell update can break it.
- Choose a license (agent-shell is GPL-3).
