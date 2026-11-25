# agent-tree

A tree view of your [agent-shell](https://github.com/xenodium/agent-shell) sessions for Emacs. Every session is listed under the one it was forked from, with a status, its age and a one-line summary of where it stands, so you can run many agent topics at once and still find your way around.

**Status: private, work in progress.** This is the code as developed in `~/.emacs.d/config`, imported unchanged. Not yet packaged for others: it still binds `C-c v t` itself, the Discord section is bundled in the main file, the model calls are on by default, and no license is chosen. See "Before sharing" below.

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
- Split `agent-tree.el` (about 1,900 lines) into modules.
- It uses a few private agent-shell functions (`agent-shell--start` and friends); an agent-shell update can break it.
- Choose a license (agent-shell is GPL-3).
