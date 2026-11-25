#!/usr/bin/env python3
"""Split the single-file agent-tree.el into modules, along its section headings.

    tools/split-modules.py SOURCE.el DEST_DIR

Reads the one-file agent-tree.el (SOURCE) and writes agent-tree.el plus the
agent-tree-*.el modules into DEST_DIR (SOURCE may be DEST_DIR/agent-tree.el:
it is read first).  Pure code motion, so it can be re-run on a newer
single-file version, e.g. after another branch has landed new code:

  * a section is a `;;;; Heading ----` line and everything up to the next one;
  * SECTION_MODULE says which module a heading belongs to; a heading it does
    not know goes with the section before it (and is reported);
  * forward declarations (`declare-function', `defvar') are generated for
    anything a module uses that a LATER module (or agent-shell) defines.
"""
import os, re, sys

MODULES = ["agent-tree-core", "agent-tree-status", "agent-tree-titles", "agent-tree-llm",
           "agent-tree-events", "agent-tree-discord", "agent-tree-remote", "agent-tree-render",
           "agent-tree-commands", "agent-tree-moves"]
MAIN = "agent-tree"
DESC = {
    "agent-tree-core": "Options, faces, the saved store and the tree structure",
    "agent-tree-status": "Per-session status (working, needs input, done, ...)",
    "agent-tree-titles": "Session titles: who set them, and the buffer name",
    "agent-tree-llm": "Model calls for titles, status, emoji and summaries",
    "agent-tree-events": "agent-shell events, syncing live buffers, recording forks",
    "agent-tree-discord": "Discord-mode (ask-human) badge and legend",
    "agent-tree-remote": "Sessions on other machines (e.g. a Raspberry Pi)",
    "agent-tree-render": "Drawing the tree: rows, columns, legend, filter, refresh",
    "agent-tree-commands": "Tree commands: open, fold, rename, fork, archive, filter",
    "agent-tree-moves": "Org-style moving, replanting, new sessions",
}
SECTION_MODULE = {
    "Data store": "agent-tree-core", "Tree building": "agent-tree-core",
    "Status": "agent-tree-status", "Titles": "agent-tree-titles",
    "LLM classification": "agent-tree-llm",
    "Events": "agent-tree-events", "Sync": "agent-tree-events",
    "Recording forks": "agent-tree-events",
    "Discord mode (ask-human)": "agent-tree-discord",
    "Remote hosts (e.g. a Raspberry Pi)": "agent-tree-remote",
    "Rendering": "agent-tree-render",
    "Commands": "agent-tree-commands", "Moving nodes": "agent-tree-moves",
    "Mode": MAIN,
}
HEADING = re.compile(r"^;;;; (.+?) -{3,}[ \t]*$", re.M)
DEF = re.compile(r"^\((defun|cl-defun|defmacro|define-derived-mode|defalias|"
                 r"defvar|defvar-local|defcustom|defconst)\s+'?([^\s()]+)", re.M)
FUNCTION_KINDS = {"defun", "cl-defun", "defmacro", "define-derived-mode", "defalias"}
TOKEN = re.compile(r"[A-Za-z0-9_\-/+*<>=!?%&.:]+")

def form_end(s, start):
    """Index just past the sexp that starts at S[START] (knows strings, comments, ?x)."""
    depth, i, n = 0, start, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            i += 1
            while s[i] != '"':
                i += 2 if s[i] == "\\" else 1
        elif c == ";":
            while i < n and s[i] != "\n":
                i += 1
            continue
        elif c == "?" and i + 1 < n:
            i += 2 if s[i + 1] != "\\" else 3
            continue
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("unbalanced form")

def add_groups(body):
    """A defcustom with no :group relies on the `defgroup' earlier in ITS OWN file;
    after the split that is only true in the core module, so name the group."""
    out, pos = [], 0
    for m in re.finditer(r"^\(defcustom ", body, re.M):
        end = form_end(body, m.start())
        form = body[m.start():end]
        if ":group" not in form:
            out.append(body[pos:end - 1] + "\n  :group 'agent-tree)")
            pos = end
    out.append(body[pos:])
    return "".join(out)

def main(src, dest):
    text = open(src).read()
    marks = list(HEADING.finditer(text))
    if not marks:
        sys.exit("no ';;;; Heading ----' sections found")
    pre = text[:marks[0].start()]
    cut = pre.index("(require 'cl-lib)")          # everything before: file header + reload prologue
    main_head, core_pre = pre[:cut], pre[cut:]

    parts = {m: [] for m in MODULES + [MAIN]}
    parts["agent-tree-core"].append(core_pre)
    prev, notes = None, []
    for i, m in enumerate(marks):
        end = marks[i + 1].start() if i + 1 < len(marks) else len(text)
        name = m.group(1)
        mod = SECTION_MODULE.get(name)
        if mod is None:
            mod = prev or "agent-tree-core"
            notes.append(f"section {name!r} is not in SECTION_MODULE: put with {mod}")
        parts[mod].append(text[m.start():end])
        prev = mod
    bodies = {k: "".join(v) for k, v in parts.items()}
    for k in bodies:
        if k != "agent-tree-core":
            bodies[k] = add_groups(bodies[k])

    # which module defines which symbol (modules with no sections are skipped)
    modules = [m for m in MODULES if bodies[m].strip()]
    order = modules + [MAIN]
    defined = {}                                   # name -> (kind, module)
    for mod in order:
        for kind, name in DEF.findall(bodies[mod]):
            defined.setdefault(name, ("function" if kind in FUNCTION_KINDS else "variable", mod))
    # forward declarations that already exist in the source (agent-shell's things)
    ext_funcs = {n: f for n, f in re.findall(r'\(declare-function ([^\s)]+) "([^"]+)"', text)}
    ext_vars = set(re.findall(r"^\(defvar ([^\s()]+)\)", text, re.M))

    out = {}
    for idx, mod in enumerate(order):
        body = bodies[mod]
        toks = set(TOKEN.findall(body))
        mine = {n for n, (_, m) in defined.items() if m == mod}
        earlier = [m for m in order[:idx]]
        decls = []
        for tok in sorted(toks):
            if tok in defined and defined[tok][1] in order[idx + 1:] and tok not in mine:
                kind, owner = defined[tok]
                decls.append(f'(declare-function {tok} "{owner}")' if kind == "function"
                             else f"(defvar {tok})")
            elif tok in ext_funcs and tok not in mine:
                decls.append(f'(declare-function {tok} "{ext_funcs[tok]}")')
            elif tok in ext_vars and tok not in mine:
                decls.append(f"(defvar {tok})")
        decls = sorted(set(decls))
        if mod == MAIN:
            continue
        head = (f";;; {mod}.el --- {DESC[mod]} -*- lexical-binding: t; -*-\n\n"
                ";; This file is part of agent-tree (see agent-tree.el).\n\n;;; Code:\n\n")
        reqs = "".join(f"(require '{m})\n" for m in earlier)
        fwd = ("\n;; Defined in later modules or in agent-shell (generated by "
               "tools/split-modules.py).\n" + "\n".join(decls) + "\n") if decls else ""
        out[mod] = (head + reqs + (fwd if idx or fwd else "") + "\n" + body.rstrip("\n")
                    + f"\n\n(provide '{mod})\n;;; {mod}.el ends here\n")
    # the entry point: header + reload prologue, module loader, then the Mode section
    mods_list = " ".join(modules)
    loader = (";; The code lives in the agent-tree-*.el files next to this one.\n"
              "(defconst agent-tree--dir (file-name-directory (or load-file-name buffer-file-name))\n"
              '  "Directory holding agent-tree\'s source files.")\n'
              "(add-to-list \'load-path agent-tree--dir)\n\n"
              ";; A re-load (e.g. `load-file\' on this file) must re-read the modules too,\n"
              ";; otherwise edits to them would not show up.\n"
              "(when agent-tree--reload\n"
              f"  (dolist (module '({mods_list}))\n"
              '    (load (expand-file-name (format "%s.el" module) agent-tree--dir) nil t)))\n\n'
              + "".join(f"(require '{m})\n" for m in modules) + "\n")
    mdecls = []
    mtoks = set(TOKEN.findall(bodies[MAIN]))
    for tok in sorted(mtoks):
        if tok in ext_funcs and tok not in {n for n, (_, m) in defined.items() if m == MAIN}:
            mdecls.append(f'(declare-function {tok} "{ext_funcs[tok]}")')
        elif tok in ext_vars:
            mdecls.append(f"(defvar {tok})")
    fwd = ("\n".join(sorted(set(mdecls))) + "\n\n") if mdecls else ""
    out[MAIN] = main_head.rstrip("\n") + "\n\n" + loader + fwd + bodies[MAIN]
    os.makedirs(dest, exist_ok=True)
    for mod, s in out.items():
        open(os.path.join(dest, mod + ".el"), "w").write(s)
    print("wrote:", ", ".join(f"{m}.el ({out[m].count(chr(10))} lines)" for m in order))
    for n in notes:
        print("NOTE:", n)

if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(*sys.argv[1:])
