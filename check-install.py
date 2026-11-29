#!/usr/bin/env python3
"""Check an installation against this repo, item by item. The repo is the list of what must be there.

  ./check-install.py --user            # checks ~/.claude
  ./check-install.py --project DIR     # checks DIR/.claude

Checks: every hook, script, skill and code-lessons file from the repo is installed (hooks and scripts
executable); CLAUDE.md and memory are there; settings.json is valid JSON and every hook command it
registers exists and runs to exit 0 on a sample event. Prints one line per item and a total.
Exit 0 only if nothing is missing or broken. The parts install.sh put in (add-ons, git guard, ...) are
checked too: one waiting for a token, a key or root counts as ok and says what it waits for; one skipped
on this machine or left out with --without-<part> is listed, not counted.
"""
import json, os, shlex, subprocess, sys

REPO = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(REPO, "lib"))
from ccm_proc import bash_c  # noqa: E402  (a hook command as Claude Code runs it: bash; Windows-safe)
import ccm_conf  # noqa: E402,F401  (on import: UTF-8 output even where the console code page is cp1251/cp1252)


def usage():
    print(__doc__.strip().split("\n\n")[1]); sys.exit(2)


args = sys.argv[1:]
if args[:1] == ["--user"]:
    target = os.path.expanduser("~/.claude")
elif args[:1] == ["--project"] and len(args) == 2:
    target = os.path.join(os.path.abspath(args[1]), ".claude")
else:
    usage()

ok, bad = 0, []


def check(cond, what, fix=""):
    global ok
    if cond:
        ok += 1
    else:
        bad.append(what + (f" — {fix}" if fix else ""))
    print(f"{'ok  ' if cond else 'MISS'} {what}")


def files(sub, exts):
    d = os.path.join(REPO, sub)
    return sorted(f for f in os.listdir(d) if f.endswith(exts) and os.path.isfile(os.path.join(d, f)))


print(f"Checking {target} against {REPO}\n")
check(os.path.isfile(f"{target}/CLAUDE.md"), "CLAUDE.md", "run ./install.sh")
check(not os.path.isfile(f"{target}/CLAUDE.md.new"), "CLAUDE.md: our rules merged into yours",
      f"merge pending: keep everything in {target}/CLAUDE.md, add what it lacks from CLAUDE.md.changes, ask the user about "
      f"each contradiction, then: mv {target}/CLAUDE.md.new {target}/.methodology-installed/CLAUDE.md.base")
for f in files("hooks", (".sh", ".py")):
    p = f"{target}/hooks/{f}"
    check(os.path.isfile(p) and os.access(p, os.X_OK), f"hooks/{f}", "missing or not executable: run ./install.sh")
for f in files("scripts", (".sh", ".py")):
    p = f"{target}/scripts/{f}"
    check(os.path.isfile(p) and os.access(p, os.X_OK), f"scripts/{f}", "missing or not executable: run ./install.sh")
for d in sorted(os.listdir(f"{REPO}/skills")):
    if os.path.isdir(f"{REPO}/skills/{d}"):
        check(os.path.isfile(f"{target}/skills/{d}/SKILL.md"), f"skills/{d}", "run ./install.sh")
for f in files("code-pitfalls", (".md",)):
    check(os.path.isfile(f"{target}/code-pitfalls/{f}"), f"code-pitfalls/{f}", "run ./install.sh")
for f in files("lib", (".py",)):
    check(os.path.isfile(f"{target}/lib/{f}"), f"lib/{f}", "run ./install.sh")
for f in files("mcp", (".py",)):
    check(os.path.isfile(f"{target}/mcp/{f}"), f"mcp/{f}", "run ./install.sh")
for sub in ("bin", "tests"):
    for f in files(sub, ("",)):
        p = f"{target}/{sub}/{f}"
        check(os.path.isfile(p) and os.access(p, os.X_OK), f"{sub}/{f}", "missing or not executable: run ./install.sh")
check(os.path.isfile(f"{target}/methodology.conf"), "methodology.conf", "run ./install.sh")

settings = f"{target}/settings.json"
try:
    s = json.load(open(settings))
    check(True, "settings.json is valid JSON")
except Exception as e:
    s = None
    check(False, "settings.json is valid JSON", f"{e}; run ./install.sh")

if s is not None:
    tmpl = json.load(open(f"{REPO}/settings.template.json"))
    def hook_id(cmd):
        """script name + its own args: 'trash-guard.py --post' and 'input-guard.py --post' are different hooks"""
        t = shlex.split(cmd)
        i = max((k for k, w in enumerate(t) if w.endswith((".py", ".sh"))), default=len(t) - 1)
        return " ".join([t[i].rsplit("/", 1)[-1], *t[i + 1:]])
    want = {(ev, hook_id(h["command"]))
            for ev, gs in tmpl["hooks"].items() for g in gs for h in g["hooks"]}
    have = {}
    for ev, gs in (s.get("hooks") or {}).items():
        for g in gs:
            for h in g.get("hooks", []):
                have[(ev, hook_id(h["command"]))] = h["command"]
    sample = {"session_id": "check-install", "transcript_path": "/nonexistent", "cwd": os.getcwd(),
              "tool_name": "Read", "tool_input": {"file_path": "x.txt", "command": "ls"},
              "prompt": "hi", "trigger": "manual", "error": "Exit code 2"}
    for ev, name in sorted(want):
        cmd = have.get((ev, name))
        if not cmd:
            check(False, f"settings.json: {ev} → {name} registered", "run ./install.sh")
            continue
        # Windows: shell=True would be cmd.exe - the command goes to Git Bash, as Claude Code runs it there
        argv, env = (cmd, None) if os.name != "nt" else bash_c(cmd)
        r = subprocess.run(argv, shell=os.name != "nt", env=env, input=json.dumps({**sample, "hook_event_name": ev}),
                           capture_output=True, text=True, timeout=60)
        check(r.returncode == 0, f"settings.json: {ev} → {name} runs",
              f"exit {r.returncode}: {(r.stderr or r.stdout).strip()[:160]}")

# The parts install.sh put in (.methodology-installed/parts). Installed and waiting for a token, a key or root = ok with
# what it waits for; skipped on this machine (no systemd, not Linux, a test install) or left out on request = listed,
# not counted. Only a part that is on and has lost its files counts as missing.
PART_FILES = {"mobile-bot": ["mobile-bot/bot.py"],
              "offsite-backup": ["addons/offsite-backup/setup-offsite-backup.sh", "scripts/backup/backup-restic.sh"],
              "agent-browser": ["addons/agent-browser/br"], "net-change": ["addons/net-change/net-change"],
              "dashboard": ["addons/dashboard/dashboard.py"], "reader": ["addons/reader/reader-server.py"],
              "session-hygiene": ["addons/session-hygiene/session-hygiene.py"], "git-guard": ["bin/git-guard"],
              "git-snapshot": ["scripts/daily-git-snapshot.sh"], "releaser": ["scripts/releaser.py"]}


def _env_keys(path, names):   # every one of names has a value in the env file (values never printed)
    try:
        have = {l.split("=", 1)[0].strip(): l.split("=", 1)[1].strip().strip("\"'")
                for l in open(path, encoding="utf-8", errors="replace") if "=" in l and not l.lstrip().startswith("#")}
    except OSError:
        return False
    return all(have.get(n) for n in names)


parts_file = f"{target}/.methodology-installed/parts"
if os.path.isfile(parts_file):
    print("\nParts:")
    _sec = None
    for line in open(parts_file, encoding="utf-8"):
        if line.startswith("#") or "\t" not in line:
            continue
        name, state, detail = (line.rstrip("\n").split("\t") + ["", ""])[:3]
        if state == "off" and name in ("git-snapshot", "releaser"):   # off by default; the first project turns them on
            print(f"off  {name} (comes with the first project: scripts/new_project.sh; or ./install.sh --with-{name})")
            continue
        if state == "off":
            print(f"off  {name} (left out: --without-{name})")
            continue
        if state == "skipped":
            print(f"skip {name} — {detail}")
            continue
        if state == "waiting":   # given since the install? then it waits no more
            if _sec is None:
                try:
                    _sec = subprocess.run([sys.executable, f"{target}/lib/ccm_conf.py", "CCM_SECRETS_DIR"], capture_output=True,
                                          text=True, timeout=10).stdout.strip() or os.path.expanduser("~/.config/claude-secrets")
                except Exception:
                    _sec = os.path.expanduser("~/.config/claude-secrets")
            if (name == "mobile-bot" and _env_keys(os.path.join(_sec, "mobile-bot.env"), ("TELEGRAM_BOT_TOKEN", "ALLOWED_TG_USERS"))) \
                    or (name == "offsite-backup" and os.path.isfile(os.path.join(_sec, "restic.env")) and detail.startswith("storage keys")):
                state = "on"
        files_ok = all(os.path.exists(os.path.join(target, f)) for f in PART_FILES.get(name, []))
        check(files_ok, f"{name}" + (f" (waiting for {detail})" if state == "waiting" else ""),
              "its files are gone: run ./install.sh")

print("\nOptional (not required):")
print(f"  Telegram bot: {'installed' if os.path.exists(target + '/mobile-bot/bot.py') else 'not installed'}")
for tool, why in (("pdftotext", "PDF extraction"), ("pandoc", "HTML to markdown"), ("lynx", "HTML to text")):
    found = any(os.access(os.path.join(p, tool), os.X_OK) for p in os.environ.get("PATH", "").split(os.pathsep))
    print(f"  {tool} ({why}): {'found' if found else 'not found'}")

# Accounts: print ONLY what is missing — one line per section of docs/accounts.md, with the same anchor.
def _conf(key):
    try:
        return subprocess.run([sys.executable, f"{target}/lib/ccm_conf.py", key], capture_output=True, text=True,
                              timeout=10).stdout.strip()
    except Exception:
        return ""


def _has(cmd):
    return any(os.access(os.path.join(p, cmd), os.X_OK) for p in os.environ.get("PATH", "").split(os.pathsep))


def _keys(path, names):
    try:
        txt = open(path, encoding="utf-8").read()
    except OSError:
        return False
    return any(l.split("=", 1)[0].strip() in names and l.split("=", 1)[1].strip()
               for l in txt.splitlines() if "=" in l and not l.lstrip().startswith("#"))


# memory = the folder Claude Code's own auto memory loads and writes (autoMemoryDirectory). Without the setting Claude
# uses ~/.claude/projects/<folder>/memory/ and our MEMORY.md, memory-write-gate and curation sit on a folder it never reads.
amd = None
for n in ("settings.local.json", "settings.json"):
    try:
        v = json.load(open(f"{target}/{n}", encoding="utf-8")).get("autoMemoryDirectory")
    except Exception:
        v = None
    if isinstance(v, str) and v.strip():
        amd = v.strip()
        break
check(amd is not None, "settings: autoMemoryDirectory set (Claude's auto memory uses our memory folder)",
      "run ./install.sh - without it Claude's built-in memory writes to ~/.claude/projects/<folder>/memory/")
memdir = (os.path.join(os.path.expanduser("~"), amd[2:]) if amd.startswith("~/") else amd) if amd else f"{target}/memory"
check(os.path.isfile(f"{memdir}/MEMORY.md"), f"memory: {memdir}/MEMORY.md", "run ./install.sh")
ours = _conf("CCM_MEMORY_DIR")
check(bool(ours) and os.path.realpath(ours) == os.path.realpath(memdir), f"memory: our mechanisms use the same folder ({ours or '?'})",
      f"CCM_MEMORY_DIR / CLAUDE_MEMORY_DIR points to {ours or 'nothing'}, Claude's autoMemoryDirectory to {memdir}: "
      "remove the override, or point autoMemoryDirectory there")

# the shared documents in the workspace (install.sh -> lib/ws_docs.py); an unmerged .new = red until merged
ws = _conf("CCM_WORKSPACE")
if ws:
    stamp = f"{target}/.methodology-installed"
    for n in ("CODING-STANDARD.md", "PROJECT-WORK.md", "DEV-METHODOLOGY.md", "PO-INTERFACE.md", "WEB-PLAYBOOK.md", "DOC-SLOP.md"):
        check(os.path.isfile(os.path.join(ws, n)), f"workspace/{n}", "run ./install.sh")
        check(not os.path.isfile(os.path.join(ws, n + ".new")), f"workspace/{n}: our text merged into yours",
              f"merge pending: keep yours, add what it lacks from {n}.changes, then: mv {ws}/{n}.new {stamp}/ws-{n}.base")
secrets = _conf("CCM_SECRETS_DIR") or os.path.expanduser("~/.config/claude-secrets")
DOC = os.path.join(REPO, "docs", "accounts.md")
todo = []
if not _has("claude"):
    todo.append(f"Claude Code: the claude CLI is not on PATH -> {DOC}#claude-code")
senv = os.path.join(secrets, "search.env")
if not _keys(senv, ("TAVILY_API_KEY", "EXA_API_KEY")):
    todo.append(f"web search: no keys in {senv} -> {DOC}#tavily-and-exa--web-search")
else:
    try:
        cj = json.load(open(os.path.expanduser("~/.claude.json")))
    except Exception:
        cj = {}
    if "search" not in (cj.get("mcpServers") or {}) and not any(
            "search" in ((v or {}).get("mcpServers") or {}) for v in (cj.get("projects") or {}).values() if isinstance(v, dict)):
        todo.append(f"web search: keys are there but the server is not registered: claude mcp add --scope user search "
                    f"-- python3 {target}/mcp/search_mcp.py -> {DOC}#tavily-and-exa--web-search")
if os.path.exists(f"{target}/scripts/backup/backup-restic.sh") and not any(
        os.path.exists(os.path.join(secrets, f)) for f in ("restic.env", "s3-credentials.json")):
    todo.append(f"offsite backup: installed, no storage keys in {secrets} -> {DOC}#s3-compatible-storage--offsite-backup")
if os.path.exists(f"{target}/mobile-bot/bot.py") and not _env_keys(os.path.join(secrets, "mobile-bot.env"),
                                                                    ("TELEGRAM_BOT_TOKEN", "ALLOWED_TG_USERS")):
    todo.append(f"mobile bot: installed, no bot token or user id in {secrets}/mobile-bot.env -> {DOC}#telegram--mobile-bot")
if os.path.isfile(f"{target}/addons/session-hygiene/session-hygiene.py"):
    try:
        r = subprocess.run([sys.executable, f"{target}/scripts/cron_state_check.py", "session_hygiene", "36"],
                           capture_output=True, text=True, timeout=15)
        why = (r.stdout or r.stderr).strip().splitlines()[-1:] or ["?"]
        print(f"  session-hygiene add-on: {'never ran yet (it waits for the nightly chat backup)' if r.returncode == 3 else why[0]}")
    except Exception as e:
        print(f"  session-hygiene add-on: state unknown ({str(e)[:80]})")
rcheck = f"{target}/addons/reader/reader-check.py"
if os.path.isfile(rcheck):
    try:
        r = subprocess.run([sys.executable, rcheck], capture_output=True, text=True, timeout=15)
        rc, why = r.returncode, (r.stdout or r.stderr).strip()
    except Exception as e:
        rc, why = 1, str(e)[:160]
    print(f"  reader add-on: {why}")   # the "Optional" block: not counted as broken (--no-cron installs do not start it)
if todo:
    print("\nAccounts still to set up (optional; each line points to the how-to):")
    for t in todo:
        print("  -", t)

# system commands the mechanisms call (lib/deps_check.py, the same block install.sh prints at its start). Not counted as
# broken: the hooks still exit 0 - which is exactly why a missing `timeout` is invisible everywhere else.
sys.path.insert(0, os.path.join(REPO, "lib"))
try:
    import deps_check
    # an installed add-on's own needs too (agent-browser: node, npm, a Chrome/Chromium), as install.sh did for its flag
    deps = deps_check.block([a for a in deps_check.ADDON_DEPS if os.path.isdir(f"{target}/addons/{a}")])
except Exception as e:
    deps = [f"deps_check.py failed: {type(e).__name__}: {e}"]
if deps:
    print("\nSystem commands missing (the install still counts as ok; these parts do not work until you install them):")
    for l in deps:
        print("  " + l)

print(f"\n{ok} ok, {len(bad)} missing or broken")
for b in bad:
    print("  -", b)
sys.exit(1 if bad else 0)
