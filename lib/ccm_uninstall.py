#!/usr/bin/env python3
"""The file side of `install.sh --uninstall`: what this repo put into an install dir goes to the trash, the person's own
things stay. Nothing is deleted: every removed file is MOVED into one folder <trash>/ccm-uninstall-<time>/, under its
path relative to HOME (outside HOME: _abs/<path>).

  ccm_uninstall.py files --repo R --target T --home H --trash U --scope user|project [--secrets DIR] [--dry-run]
  ccm_uninstall.py move --home H --trash U [--dry-run] PATH...     # move these paths the same way (a unit file, ...)
  ccm_uninstall.py cron-strip TARGET                               # crontab on stdin -> without our blocks for TARGET
  ccm_uninstall.py pids PATH...                                    # pids of the Python processes running PATH (the server)
  ccm_uninstall.py record --repo R --target T                      # install.sh: remember the code lessons and agents it gave

What is ours (moved):
  hooks/ scripts/ lib/ bin/ mcp/ tests/ config/ addons/<name>/ mobile-bot/: each file whose path exists in the repo, and
    what the installer or our code generated there (__pycache__, lib/pyshim/, the agent-browser engine, schedule/,
    scripts/backup/ from the offsite-backup add-on). Anything else there (a *.bak-* backup, a file of yours) stays.
  skills/<name> for every skill of the repo; agents/<name>.md and code-pitfalls/<name>.md only when the file is
    byte for byte what we gave (now or at install time: .methodology-installed/given.sha256) - a lesson you added stays.
  CLAUDE.md only when it is our copy unchanged (CLAUDE.md.new / .changes always); .methodology-installed/ except backups/.
  settings.json: our hook entries (each <T>/hooks/<file> the command names is a hook we ship), env.CLAUDE_METHODOLOGY_DIR=<T>, our _comment; the old
    file is copied to the trash first. ~/.local/bin entries that point into <T>/bin/; the git-guard PATH block in
    ~/.bashrc when ~/.local/bin/git is our link (the old .bashrc copied to the trash).
  Our runtime state in the install dir (supervisor/, logs/, reminders/, ...): the names our code writes under ~/.claude,
    read from the repo's code at run time, minus Claude Code's own (projects, sessions, history.jsonl, ...); inside
    cache/ and logs/ only the entries our code names.
  The secrets folder: only a file that is still exactly our template (mobile-bot.env without a token, restic.env.template).
What stays: memory, methodology.conf, settings.local.json, the agent lists you wrote for the guards (cost_guard_agents.txt,
work_guard_agents.txt, input-guard-mute.txt), your CLAUDE.md, your own skills/agents/hooks, secrets,
backups, the workspace, the trash, chats. Exit 0; 1 = a move failed (the rest still moved).
"""
import argparse, hashlib, json, os, re, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
try:
    import ccm_conf  # noqa: F401  (UTF-8 output on a Windows console)
except ImportError:
    pass
import ccm_fs

CODE_DIRS = ("hooks", "scripts", "lib", "bin", "mcp", "tests", "config")
# never runtime state of ours, even when our code names them: Claude Code's own, the person's, or handled above
NOT_STATE = {"projects", "sessions", "history.jsonl", ".credentials.json", "file-history", "todos", "plans",
             "shell-snapshots", "session-env", "statsig", "ide", "plugins", "commands", "output-styles", "settings.json",
             "settings.local.json", "CLAUDE.md", "memory", "skills", "agents", "hooks", "scripts", "lib", "bin", "mcp",
             "tests", "config", "addons", "mobile-bot", "secrets", "backups", "methodology.conf", "mobile-handoff",
             "code-pitfalls", ".methodology-installed", "schedule", "keybindings.json", "statusline.sh", "debug",
             "local", "downloads", "telemetry", "shell-snapshots",
             # lists the person writes by hand (which agents a guard watches or mutes): their settings, like methodology.conf
             "cost_guard_agents.txt", "work_guard_agents.txt", "input-guard-mute.txt",
             # the person's data: reminders they set; the supervisor folder is handled one entry at a time below
             "reminders", "supervisor"}
GIT_MARK_B, GIT_MARK_E = "# >>> ccm git-guard >>>", "# <<< ccm git-guard <<<"
BIN_MARK = "# claude-code-methodology: runs"


def sha(p):
    with open(p, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def same(a, b):
    try:
        return os.path.isfile(a) and os.path.isfile(b) and sha(a) == sha(b)
    except OSError:
        return False


def norm(p):
    return os.path.normpath(p).replace("\\", "/")


def spellings(p):
    """a path as given and as resolved: ~/.claude may be a symlink (macOS: /var is /private/var), and a setup script
    that wrote readlink -f into a link or a unit names the resolved one"""
    p = norm(p).rstrip("/")
    return tuple(dict.fromkeys((p, norm(os.path.realpath(p)).rstrip("/"))))


def under(path, roots):
    path = norm(path)
    return any(path == r or path.startswith(r + "/") for r in roots)


def repo_hooks(repo, target):
    """the hook file names that are ours: in the repo now, or given by an earlier install (given.sha256 keeps them)"""
    names = set(os.listdir(os.path.join(repo, "hooks"))) if os.path.isdir(os.path.join(repo, "hooks")) else set()
    return names | {k.split("/", 1)[1] for k in given(target) if k.startswith("hooks/")}


def our_hook_command(cmd, roots, names):
    """a settings.json hook command is ours when every <T>/hooks/<file> it names is a hook of ours; a command that
    names a hook of the person's own (even wrapped in our hook-safe.sh) is theirs"""
    c = norm(cmd)
    found = []
    for r in roots:
        found += re.findall(re.escape(r + "/hooks/") + r'([^"\'\s/]+)', c)
    return bool(found) and all(f in names for f in found)


class Mover:
    def __init__(self, home, trash, dry):
        self.home, self.trash, self.dry = norm(home), norm(trash), dry
        self.moved, self.failed = [], []

    def dest(self, p):
        p = norm(os.path.abspath(p))
        if p.startswith(self.home + "/"):
            rel = p[len(self.home) + 1:]
        else:
            rel = "_abs/" + re.sub(r"^([A-Za-z]):", r"\1", p).lstrip("/")
        d = os.path.join(self.trash, rel)
        n = 1
        while os.path.lexists(d):
            d = os.path.join(self.trash, f"{rel}.{n}"); n += 1
        return d

    def mv(self, p):
        if not os.path.lexists(p):
            return
        if self.dry:
            self.moved.append(p); return
        d = self.dest(p)
        try:
            os.makedirs(os.path.dirname(d), exist_ok=True)
            shutil.move(p, d)
            self.moved.append(p)
        except OSError as e:
            self.failed.append(f"{p}: {e}")

    def copy(self, p, suffix):   # a file we edit in place (settings.json, .bashrc): the old version into the trash
        if self.dry or not os.path.isfile(p):
            return
        d = self.dest(p + suffix)
        os.makedirs(os.path.dirname(d), exist_ok=True)
        shutil.copy2(p, d)


def generated(rel):
    parts = rel.split("/")
    return ("__pycache__" in parts or rel.endswith(".pyc") or rel.startswith("lib/pyshim/")
            or rel.startswith("addons/agent-browser/engine/") or rel.startswith("schedule/"))


def given(target):
    p = os.path.join(target, ".methodology-installed", "given.sha256")
    try:
        return {l.split("\t", 1)[1].strip(): l.split("\t", 1)[0] for l in open(p, encoding="utf-8") if "\t" in l}
    except OSError:
        return {}


# folders a tool other than ours may also keep under ~/.claude: only the entries our code names inside them move
SHARED_DIRS = {"cache", "logs"}
# named through a variable, so the scan below does not see them
EXTRA_STATE = {"cache/memory_curation_last"}


def state_names(repo):
    """the names our code writes directly under ~/.claude, read from the code itself (so a new one is never missed);
    inside SHARED_DIRS the entries it names there ("logs/reader.log")"""
    names = set()
    rx = re.compile(r'(?:\.claude/|"\.claude",\s*")([A-Za-z0-9_][A-Za-z0-9_.-]*)'
                    r'(?:/([A-Za-z0-9_][A-Za-z0-9_.-]*)|",\s*"([A-Za-z0-9_][A-Za-z0-9_.-]*))?')
    files = [os.path.join(repo, "install.sh")]
    for d in ("hooks", "scripts", "lib", "bin", "mcp", "addons", "config"):
        for root, dirs, fs in os.walk(os.path.join(repo, d)):
            dirs[:] = [x for x in dirs if x != "__pycache__"]
            files += [os.path.join(root, f) for f in fs if not f.endswith(".pyc")]
    for f in files:
        try:
            text = open(f, encoding="utf-8", errors="ignore").read()
        except OSError:
            continue
        for m in rx.finditer(text):
            n = m.group(1).rstrip(".")
            if n in SHARED_DIRS:
                child = (m.group(2) or m.group(3) or "").rstrip(".")
                if child:
                    names.add(f"{n}/{child}")
            elif n and n not in NOT_STATE and not n.endswith((".py", ".sh", ".md")):
                names.add(n)
    return names | EXTRA_STATE


def hook_roots(target):   # the install dir as a hook command may spell it: plain, resolved, shell-escaped inside "..."
    out = []
    for t in spellings(target):
        out += [t, t.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$")]
    return tuple(dict.fromkeys(out))


def edit_settings(path, target, mv, notes, repo):
    try:
        s = json.load(open(path, encoding="utf-8"))
    except (OSError, ValueError):
        return
    if not isinstance(s, dict):
        return
    t = norm(target).rstrip("/")
    roots, names = hook_roots(target), repo_hooks(repo, target)
    n = 0
    hooks = {}
    for ev, groups in (s.get("hooks") or {}).items():
        for g in groups if isinstance(groups, list) else []:
            keep = [h for h in g.get("hooks", []) if not our_hook_command(h.get("command", ""), roots, names)]
            n += len(g.get("hooks", [])) - len(keep)
            if keep:
                hooks.setdefault(ev, []).append({**g, "hooks": keep})
    new = dict(s)
    if "hooks" in s:
        if hooks:
            new["hooks"] = hooks
        else:
            new.pop("hooks")
    env = dict(s.get("env") or {}) if isinstance(s.get("env"), dict) else None
    envn = 0
    if env is not None and norm(str(env.get("CLAUDE_METHODOLOGY_DIR", "") or "-")).rstrip("/") in spellings(t):
        env.pop("CLAUDE_METHODOLOGY_DIR"); envn = 1
        if env:
            new["env"] = env
        else:
            new.pop("env")
    if str(s.get("_comment", "")).startswith("Generated by install.sh"):
        new.pop("_comment")
    if new == s:
        return
    notes.append(f"settings.json: {n} hook entr{'y' if n == 1 else 'ies'} of ours removed"
                 + (", env.CLAUDE_METHODOLOGY_DIR removed" if envn else "")
                 + "; your own settings stay (the old file is in the trash)")
    if mv.dry:
        return
    mv.copy(path, ".before-uninstall")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(new, f, indent=2); f.write("\n")
    ccm_fs.replace(tmp, path)


def our_check_names(repo):   # every supervisor check this repo ships: the core template and each add-on's
    names = set()
    for f in [os.path.join(repo, "config", "supervisor-checks.template.json")] + sorted(
            os.path.join(repo, "addons", d, "supervisor-checks.json") for d in os.listdir(os.path.join(repo, "addons"))):
        try:
            names |= {c.get("name") for c in json.load(open(f, encoding="utf-8")).get("checks", [])}
        except (OSError, ValueError):
            pass
    return names


def supervisor_dir(d, repo, mv, notes, left):
    """the supervisor's own files move; in checks.json only our entries go - a check the person added stays"""
    if not os.path.isdir(d):
        return
    for f in sorted(os.listdir(d)):
        if f != "checks.json":
            mv.mv(os.path.join(d, f))
    reg = os.path.join(d, "checks.json")
    if not os.path.isfile(reg):
        return
    try:
        data = json.load(open(reg, encoding="utf-8"))
        checks = data.get("checks", []) if isinstance(data, dict) else None
    except (OSError, ValueError):
        checks = None
    if not isinstance(checks, list):
        left.append((reg, "not a registry this uninstall can read"))
        return
    ours = our_check_names(repo)
    theirs = [c for c in checks if not (isinstance(c, dict) and c.get("name") in ours)]
    if not theirs:
        mv.mv(reg)
        return
    if len(theirs) == len(checks):   # only the person's entries left: nothing of ours here
        return
    notes.append(f"{reg}: {len(checks) - len(theirs)} check(s) of ours removed, your {len(theirs)} kept (the old file is in the trash)")
    if mv.dry:
        return
    mv.copy(reg, ".before-uninstall")
    tmp = reg + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump({**data, "checks": theirs}, fh, indent=2, ensure_ascii=False); fh.write("\n")
    ccm_fs.replace(tmp, reg)


def cmd_files(a):
    repo, target, home = norm(a.repo), norm(a.target), norm(a.home)
    tgs = spellings(target)
    mv = Mover(home, a.trash, a.dry_run)
    left, notes = [], []
    gv = given(target)

    def ours_or_left(p, why):
        left.append((p, why))

    # code folders: a file whose path exists in the repo, or one we generate
    sources = {d: os.path.join(repo, d) for d in CODE_DIRS}
    for n in sorted(os.listdir(os.path.join(repo, "addons"))):
        sources[f"addons/{n}"] = os.path.join(repo, "addons", n)
    sources["mobile-bot"] = os.path.join(repo, "addons", "mobile-bot")
    sources["schedule"] = None
    backup_src = os.path.join(repo, "addons", "offsite-backup", "scripts")
    for sub, src in sources.items():
        top = os.path.join(target, sub)
        if not os.path.isdir(top):
            continue
        for root, dirs, fs in os.walk(top):
            dirs.sort()
            for f in sorted(fs) + sorted(d for d in dirs if os.path.islink(os.path.join(root, d))):
                p = os.path.join(root, f)
                rel_t = norm(os.path.relpath(p, target))     # e.g. scripts/backup/x.sh
                rel_s = norm(os.path.relpath(p, top))        # inside this folder
                if ".bak-" in f:
                    ours_or_left(p, "a backup of your earlier file")
                elif src is None or generated(rel_t) or os.path.lexists(os.path.join(src, rel_s)):
                    mv.mv(p)
                elif sub == "scripts" and rel_s.startswith("backup/"):
                    name = rel_s[len("backup/"):]
                    if name == "RECOVERY.md" and not same(p, os.path.join(repo, "addons", "offsite-backup", "RECOVERY.md.template")):
                        ours_or_left(p, "your filled-in recovery notes")
                    elif os.path.lexists(os.path.join(backup_src, name)) or name == "RECOVERY.md":
                        mv.mv(p)
                    else:
                        ours_or_left(p, "not from this repo")
                else:
                    ours_or_left(p, "not from this repo")
    skills = os.path.join(repo, "skills")
    for n in sorted(os.listdir(skills)):
        if os.path.isdir(os.path.join(skills, n)):
            mv.mv(os.path.join(target, "skills", n))
    for sub in ("agents", "code-pitfalls"):
        d = os.path.join(target, sub)
        if not os.path.isdir(d):
            continue
        for f in sorted(os.listdir(d)):
            p, r = os.path.join(d, f), os.path.join(repo, sub, f)
            if not (f.endswith(".md") and os.path.isfile(r) and os.path.isfile(p)):
                continue
            if same(p, r) or gv.get(f"{sub}/{f}") == sha(p):
                mv.mv(p)
            else:
                ours_or_left(p, "you changed it")
    cm = os.path.join(target, "CLAUDE.md")
    stamp = os.path.join(target, ".methodology-installed")
    if os.path.isfile(cm):
        try:
            given_sha = open(os.path.join(stamp, "CLAUDE.md.sha256")).read().strip()
        except OSError:
            given_sha = ""
        if same(cm, os.path.join(repo, "CLAUDE.md")) or same(cm, os.path.join(stamp, "CLAUDE.md.base")) or sha(cm) == given_sha:
            mv.mv(cm)
        else:
            ours_or_left(cm, "your own (it differs from the copy we gave)")
    for f in ("CLAUDE.md.new", "CLAUDE.md.changes"):
        mv.mv(os.path.join(target, f))
    if os.path.isdir(stamp):
        for f in sorted(os.listdir(stamp)):
            if f == "backups":
                ours_or_left(os.path.join(stamp, f), "backups of your files")
            else:
                mv.mv(os.path.join(stamp, f))
    # in the secrets folder only what is still exactly our template (a file with your keys stays)
    sec = a.secrets or os.path.join(home, ".config", "claude-secrets")
    for f, tmpl in (("mobile-bot.env", "addons/mobile-bot/.env.template"), ("mobile-bot.env.template", "addons/mobile-bot/.env.template"),
                    ("restic.env.template", "addons/offsite-backup/restic.env.template")):
        if same(os.path.join(sec, f), os.path.join(repo, tmpl)):
            mv.mv(os.path.join(sec, f))
    settings = os.path.join(target, "settings.json")
    if os.path.isfile(settings):
        edit_settings(settings, target, mv, notes, repo)
    # ~/.local/bin: our links (and the small scripts that stand in for a link where ln -s copies), then the git-guard block
    lb = os.path.join(home, ".local", "bin")
    git_ours = False
    if os.path.isdir(lb):
        for f in sorted(os.listdir(lb)):
            p = os.path.join(lb, f)
            if os.path.islink(p):
                to = norm(os.path.join(lb, os.readlink(p)))
                ours = under(to, [r + "/bin" for r in tgs]) or under(os.path.realpath(p), [r + "/bin" for r in tgs])
            else:
                try:
                    head = open(p, encoding="utf-8", errors="ignore").read(400)
                except OSError:
                    head = ""
                ours = BIN_MARK in head and any((r + "/bin/") in norm(head) for r in tgs)
            if ours:
                git_ours = git_ours or f == "git"
                mv.mv(p)
    rc = os.path.join(home, ".bashrc")
    if git_ours and os.path.isfile(rc):
        lines = open(rc, encoding="utf-8", errors="surrogateescape").read().split("\n")
        if GIT_MARK_B in lines and GIT_MARK_E in lines:
            b, e = lines.index(GIT_MARK_B), lines.index(GIT_MARK_E)
            if b < e:
                if b > 0 and lines[b - 1] == "":
                    b -= 1
                notes.append(f"{rc}: the git-guard PATH block removed (the old file is in the trash)")
                if not mv.dry:
                    mv.copy(rc, ".before-uninstall")
                    rest = "\n".join(lines[:b] + lines[e + 1:])
                    with open(rc, "w", encoding="utf-8", errors="surrogateescape") as fh:
                        fh.write(rest)
                    if not rest.strip():   # the block was all there was: the file was ours
                        mv.mv(rc)
    # runtime state: in the install dir (a project's .claude gets it through CLAUDE_METHODOLOGY_DIR); ~/.claude's is
    # shared by every install of this user, so it goes only with the user install itself
    if a.scope == "user" or target != norm(os.path.join(home, ".claude")):
        for n in sorted(state_names(repo)):
            mv.mv(os.path.join(target, n))
        supervisor_dir(os.path.join(target, "supervisor"), repo, mv, notes, left)
    # folders that are empty now (ours only; agents/ and skills/ are Claude Code's and stay)
    if not mv.dry:
        for sub in list(sources) + ["addons", "code-pitfalls", ".methodology-installed", "cache", "logs"]:
            top = os.path.join(target, sub)
            for root, _, _ in os.walk(top, topdown=False):   # the deepest first
                try:
                    os.rmdir(root)
                except OSError:
                    pass
    # report: what moved, grouped by its first folder; what stayed and why
    groups = {}
    for p in mv.moved:
        p = norm(p)
        if p.startswith(target + "/"):
            k = p[len(target) + 1:].split("/")[0]
            k = norm(os.path.join(target, k))
        else:
            k = p
        groups[k] = groups.get(k, 0) + 1
    verb = "would move" if mv.dry else "moved"
    for k in sorted(groups):
        c = groups[k]
        print(f"  {verb}: {k}" + (f" ({c} files)" if c > 1 else ""))
    for n in notes:
        print(f"  {'would edit' if mv.dry else 'edited'}: {n}")
    for p, why in left[:25]:
        print(f"  left: {p} — {why}")
    if len(left) > 25:
        print(f"  left: ... and {len(left) - 25} more of the same kinds")
    for f in mv.failed:
        print(f"  FAILED to move: {f}", file=sys.stderr)
    print(f"SUMMARY moved={len(mv.moved)} edited={len(notes)} left={len(left)} failed={len(mv.failed)}")
    return 1 if mv.failed else 0


def cmd_move(a):
    mv = Mover(a.home, a.trash, a.dry_run)
    for p in a.paths:
        mv.mv(p)
    for p in mv.moved:
        print(f"  {'would move' if a.dry_run else 'moved'}: {p}")
    for f in mv.failed:
        print(f"  FAILED to move: {f}", file=sys.stderr)
    return 1 if mv.failed else 0


def cmd_cron_strip(a):
    """our block for TARGET, and the offsite-backup block when its lines run scripts under TARGET"""
    t = a.target
    out, removed, block, kind = [], 0, None, None
    ours_b, ours_e = f"# >>> claude-code-methodology ({t})", f"# <<< claude-code-methodology ({t})"
    for line in sys.stdin.read().split("\n"):
        if block is None and line == ours_b:
            block, kind = [line], "ours"; continue
        if block is None and line == "# >>> ccm offsite-backup >>>":
            block, kind = [line], "offsite"; continue
        if block is not None:
            block.append(line)
            end = ours_e if kind == "ours" else "# <<< ccm offsite-backup <<<"
            if line == end:
                if kind == "ours" or any((r + "/") in l for l in block[1:-1] for r in spellings(t)):
                    removed += len(block)
                    print(f"  crontab: the {'methodology' if kind == 'ours' else 'offsite-backup'} block ({len(block)} lines)", file=sys.stderr)
                else:
                    out += block
                block = None
            continue
        out.append(line)
    if block is not None:   # a block without its end line: kept as it is
        out += block
    sys.stdout.write("\n".join(out).rstrip("\n") + "\n" if any(l.strip() for l in out) else "")
    return 0 if removed else 3


def server_argv(argv, want):
    """the reader server itself: a Python started with the script as its first non-option argument, as install.sh and
    the @reboot line start it - not an editor or a pager that has the same file open"""
    # macOS: the framework Python shows as .../Python.app/Contents/MacOS/Python; Windows: python.exe, py.exe
    if not argv or not re.match(r"^python[0-9.]*(\.exe)?$|^py(\.exe)?$", os.path.basename(argv[0]).lower()):
        return False
    rest = [x for x in argv[1:] if x]
    while rest and rest[0].startswith("-"):
        rest = rest[1:]
    return bool(rest) and rest[0] in want


def cmd_pids(a):
    want, me, found = set(a.paths), os.getpid(), []
    if os.path.isdir("/proc/self"):
        for d in os.listdir("/proc"):
            if d.isdigit() and int(d) != me:
                try:
                    argv = open(f"/proc/{d}/cmdline", "rb").read().decode("utf-8", "replace").split("\0")
                except OSError:
                    continue
                if server_argv(argv, want):
                    found.append(d)
    else:
        try:
            r = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True, timeout=10)
            for l in r.stdout.splitlines():
                bits = l.split()
                if len(bits) > 1 and bits[0].isdigit() and int(bits[0]) != me and server_argv(bits[1:], want):
                    found.append(bits[0])
        except (OSError, subprocess.SubprocessError):
            pass
    print(" ".join(found))
    return 0


def cmd_record(a):
    """the code lessons and agents we gave, as they are now: uninstall moves them only while they stay like this"""
    p = os.path.join(a.target, ".methodology-installed", "given.sha256")
    have = given(a.target)
    for sub in ("agents", "code-pitfalls"):
        d = os.path.join(a.repo, sub)
        for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
            inst = os.path.join(a.target, sub, f)
            if f.endswith(".md") and same(inst, os.path.join(d, f)):
                have[f"{sub}/{f}"] = sha(inst)
    # the hook files we ship: a later version that drops one still knows its settings.json entry was ours
    hd = os.path.join(a.repo, "hooks")
    for f in sorted(os.listdir(hd)) if os.path.isdir(hd) else []:
        if os.path.isfile(os.path.join(hd, f)):
            have.setdefault(f"hooks/{f}", sha(os.path.join(hd, f)))
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.writelines(f"{v}\t{k}\n" for k, v in sorted(have.items()))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sp = ap.add_subparsers(dest="cmd", required=True)
    f = sp.add_parser("files")
    for k in ("--repo", "--target", "--home", "--trash"):
        f.add_argument(k, required=True)
    f.add_argument("--scope", choices=("user", "project"), required=True)
    f.add_argument("--secrets", default="")
    f.add_argument("--dry-run", action="store_true")
    m = sp.add_parser("move")
    m.add_argument("--home", required=True); m.add_argument("--trash", required=True)
    m.add_argument("--dry-run", action="store_true"); m.add_argument("paths", nargs="+")
    c = sp.add_parser("cron-strip"); c.add_argument("target")
    p = sp.add_parser("pids"); p.add_argument("paths", nargs="+")
    r = sp.add_parser("record"); r.add_argument("--repo", required=True); r.add_argument("--target", required=True)
    a = ap.parse_args()
    return {"files": cmd_files, "move": cmd_move, "cron-strip": cmd_cron_strip, "pids": cmd_pids,
            "record": cmd_record}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
