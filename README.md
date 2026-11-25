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

## Requirements

- Emacs with [agent-shell](https://github.com/xenodium/agent-shell) running a Claude agent.
- Claude Code's session files in `~/.claude/projects/` (fork lineage and last-message backfill read them).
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
| `n` / `N` | new empty session here / in a directory you pick |
| `f` | fork (keeps the whole conversation) |
| `R` | rename (yours, never auto-changed) |
| `E` | set the emoji |
| `a` / `s` | archive / show archived |
| `F` | filter: `s` status, `t` text, `d` directory, `a` active within, `c` clear |
| `M-j` `M-k` | move down / up among siblings (with its forks) |
| `M-h` / `M-l` | out of its parent / into the sibling above |
| `r` (or `P`) | replant anywhere, picked from a list |
| `u` / `U` | undo the last move / put back under the session it was forked from |
| `gr` / `gR` | redraw / ask the model to re-title and re-summarize |
| `x` | kill the buffer, or forget a closed session |
| `q` | quit the panel |

Titles rank by who set them (you > the agent > the model > the first-prompt guess); the model names a session once, and only `gR` renames it again. Everything is saved to `agent-tree-file` (default `~/.emacs.d/agent/tree.eld`).

## Privacy

After each finished turn, one small Claude Haiku call receives the first prompt (up to 400 characters), the last prompt (600), the end of the agent's last message (700) and the current title. Set `agent-tree-llm-enabled` to nil to turn that off.

## Layout

| File | What's in it |
|---|---|
| `agent-tree.el` | entry point: loads the modules, the major mode and key map, the `agent-tree` command |
| `agent-tree-core.el` | options, faces, the saved store, the tree structure |
| `agent-tree-status.el` | per-session status and live refresh |
| `agent-tree-titles.el` | titles: who set them, buffer names |
| `agent-tree-llm.el` | the model calls (titles, status, emoji, summaries) |
| `agent-tree-events.el` | agent-shell events, syncing live buffers, recording forks |
| `agent-tree-discord.el` | Discord-mode (ask-human) badge and legend |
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
