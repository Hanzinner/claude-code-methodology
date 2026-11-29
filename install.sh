#!/usr/bin/env bash
# Bootstrap installer for claude-code-methodology.
#
# Detects Claude Code, asks where to install (user vs project scope),
# copies hooks/scripts/skills with path-rewriting, generates settings.json and installs every part of the system,
# the add-ons included. A part you do not want: --without-<part>. A part that needs something only you can give (a bot
# token, storage keys, a sudo password) is installed asleep and named at the end under "Still needed from you"; a part
# this machine cannot run (no systemd, not Linux) is named under "Skipped on this machine". Nothing fails for either.
#
# Usage:
#   ./install.sh                 # interactive
#   ./install.sh --user          # install to ~/.claude (non-interactive default)
#   ./install.sh --project DIR   # install to DIR/.claude; the workspace goes OUTSIDE the repo: ~/claude-workspace/<DIR's name>
#   ./install.sh --dry-run       # show what would happen (every crontab line, unit, root command), do nothing
#   ./install.sh --yes           # take every default, ask nothing (CI, scripted installs)
#   ./install.sh --uninstall     # take it back out (with --user / --project DIR; --dry-run shows what would move)
#   --name NAME                  # who the agents work for (shown in their hints)
#   --workspace DIR              # folder the agents work in (journal, agent folders); with --project it may be DIR itself
#   --timezone ZONE              # IANA zone for timestamps, e.g. Europe/Berlin
#   --no-verify                  # skip the checks at the end
#   --verify-all                 # also run every installed test (~5 min) instead of the quick check
#   --enable-cleanup             # also delete trash items older than CCM_TRASH_DAYS and chat-backup copies older than 365 days (off by default; asked)
#   --with-consolidation         # daily memory consolidation + correction stats: each runs a model (your quota) (off by default; asked)
#
# Parts installed by default; each one off with --without-<part>. A re-run keeps the parts of the last install (one left
# out stays out, one new in this version is named, not added); --with-<part> adds one:
#   mobile-bot                   # Telegram bridge to Claude Code, in <dir>/mobile-bot/; token asked (Enter = later); the service (systemd, root) by setup-mobile-bot.sh
#   offsite-backup               # restic backup of your files to S3-compatible storage; scheduled (own crontab block, no root) once restic.env has your keys
#   agent-browser                # a headless browser the agents drive; fetches its engine with npm (no root); service/links = setup-agent-browser.sh (root, optional)
#   net-change                   # safe network changes (snapshot, apply, roll back unless confirmed); Linux with systemd; links into /usr/local/bin (root)
#   dashboard                    # local read-only status page of the agents (127.0.0.1:8765): a systemd --user unit + linger (no root); no systemd: how to start it by hand
#   reader                       # document reader for the workspace (.md/.fb2 in the browser, 127.0.0.1:8001): started now and after a reboot (crontab, no root)
#   session-hygiene              # daily: trim old tool outputs from large inactive chat files (only sessions the nightly chat backup holds as they are; text never touched)
#   git-guard                    # a git wrapper first in PATH (~/.local/bin/git + a PATH block in ~/.bashrc): blocks destructive git in the shared workspace
#   git-snapshot                 # OFF by default (on: --with-git-snapshot, or the first project): daily auto-commit of the workspace (only when it is a git repo)
#   releaser                     # OFF by default (on: --with-releaser, or the first project): release queue, a system user merges into master after gates; /etc/cron.d as root (Linux)
#   system-packages              # poppler-utils, lynx, pandoc, ffmpeg (+ restic for offsite-backup) through apt-get, only the missing ones (root)
#   --minimal                    # all of the --without-<part> at once: the core only (what a plain install did before)
#   --no-cron                    # do not touch the crontab (also automatic for an install under a temp dir)
#   --prune-cron                 # remove OUR crontab blocks whose install dir no longer exists, then exit
#   --schedule-windows           # Windows (Git Bash, no crontab): register the scheduled jobs in Task Scheduler as ccm-<job> tasks
#                                # (without it the schtasks commands are only printed); with --uninstall: remove every ccm-* task, then exit
#
# Root: run as root, or with sudo that needs no password, or on a terminal where sudo may ask once. Otherwise (a pipe, an
# agent, --yes) nothing asks for a password: the exact sudo line goes into "Still needed from you".
# A test install (CCM_TEST=1, or the install dir under a temp dir) downloads nothing, starts nothing in the background,
# runs nothing as root and writes no crontab; it says what it would have done.
#
# Machine-specific settings go to <install dir>/methodology.conf (kept on re-run).
#
# Re-run safe: existing files are backed up to *.bak-<timestamp>.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
DRY_RUN=0
SCOPE=""
PROJECT_DIR=""
YES=0
VERIFY=1
VERIFY_ALL=0
CLEANUP=0
WITH_CONSOLIDATION=0
# the parts installed by default (--without-<part> turns one off, --minimal all of them); WITH_<PART>: "" until decided
PARTS="mobile-bot offsite-backup agent-browser net-change dashboard reader session-hygiene git-guard git-snapshot releaser system-packages"
part_var() { printf 'WITH_%s' "$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"; }
MINIMAL=0
NO_CRON=0
PRUNE_CRON=0
SCHEDULE_WIN=0
UNINSTALL=0
OPT_NAME=""
OPT_WORKSPACE=""
OPT_TZ=""

# ---- arg parse -----------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)        SCOPE="user" ;;
    --project)     [[ $# -ge 2 && -n "$2" ]] || { echo "install.sh: --project requires a DIR argument" >&2; exit 2; }
                   SCOPE="project"; PROJECT_DIR="$2"; shift ;;
    --dry-run)     DRY_RUN=1 ;;
    --yes|-y)      YES=1 ;;
    --no-verify)   VERIFY=0 ;;
    --verify-all)  VERIFY_ALL=1 ;;
    --enable-cleanup) CLEANUP=1 ;;
    --with-consolidation) WITH_CONSOLIDATION=1 ;;
    --minimal)     MINIMAL=1 ;;
    --with-*|--without-*)
                   case "$1" in --without-*) p=${1#--without-} ;; *) p=${1#--with-} ;; esac; case " $PARTS " in *" $p "*) ;; *) echo "unknown flag: $1" >&2; exit 2 ;; esac
                   v=$(part_var "$p")
                   # --without wins over --with whatever the order; --with is the old opt-in, now the default
                   if [[ "$1" == --without-* ]]; then eval "$v=0; LOCK_$v=1"; else eval "[[ \${LOCK_$v:-0} == 1 ]] || $v=1"; fi
                   eval "SET_$v=1" ;;   # said on this run: wins over what the last install recorded
    --no-cron)     NO_CRON=1 ;;
    --prune-cron)  PRUNE_CRON=1 ;;
    --schedule-windows) SCHEDULE_WIN=1 ;;
    --uninstall)   UNINSTALL=1 ;;
    --name|--workspace|--timezone)
                   [[ $# -ge 2 ]] || { echo "install.sh: $1 requires a value" >&2; exit 2; }
                   case "$1" in --name) OPT_NAME="$2" ;; --workspace) OPT_WORKSPACE="$2" ;; --timezone) OPT_TZ="$2" ;; esac
                   shift ;;
    -h|--help)     sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "$0"; exit 0 ;;   # BSD sed: no \?, a ; before }
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
  shift
done
# a fresh install: every part (none with --minimal); a re-run changes these below, once the install dir is known
# off on a fresh install, on with --with-<part>; scripts/new_project.sh turns them on with the first project
DEFAULT_OFF="git-snapshot releaser"
for p in $PARTS; do
  v=$(part_var "$p"); d=$(( MINIMAL ? 0 : 1 )); case " $DEFAULT_OFF " in *" $p "*) d=0 ;; esac
  eval "[[ -n \"\${$v:-}\" ]] || $v=$d"
done
part_on() { local v; v=$(part_var "$1"); eval "[[ \"\${$v}\" == 1 ]]"; }

# ---- helpers -------------------------------------------------------------
say()  { printf '\033[1;36m›\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }

ask() {
  local prompt="$1" default="${2:-}" ans
  if [[ $YES -eq 1 ]]; then echo "$default"; return; fi
  if [[ -n "$default" ]]; then prompt="$prompt [$default]"; fi
  printf '%s: ' "$prompt" >&2   # stderr: callers capture stdout as the answer — $(ask …)
  read -r ans
  echo "${ans:-$default}"
}

do_or_show() {  # do_or_show <cmd> <arg>... — arguments are passed as-is, never re-parsed by the shell
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '  DRY:'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}
qcmd() { local s; s=$(printf '%q ' "$@"); printf '%s' "${s% }"; }   # a command line to print or to paste

# What the person still has to give, and what this machine cannot run: collected on the way, printed once at the end.
# NEEDED line = what to give -> which file/command -> what it switches on. PART_LINES = <part>\t<state>\t<detail> for
# check-install.py (.methodology-installed/parts): on | waiting (installed, waits for a token/key/root) | skipped | off.
NEEDED=(); SKIPPED=(); PART_LINES=()
need()    { NEEDED+=("$1"); }
skipped() { SKIPPED+=("$1 — $2"); }
part_state() { PART_LINES+=("$1"$'\t'"$2"$'\t'"${3:-}"); }

# Root without ever hanging on a password prompt: root already, or sudo that needs no password, or a terminal on stdin
# and stderr (a person at the keyboard, no --yes) where sudo may ask once. A pipe, an agent, --yes: no root, the sudo
# line goes into "Still needed from you". A test install never runs anything as root. Commands then run as `sudo -n`.
ROOT_OK=""   # "" = not decided yet, 1 / 0
can_root() {
  [[ -n "$ROOT_OK" ]] && { [[ "$ROOT_OK" == 1 ]]; return; }
  ROOT_OK=0
  if [[ $TEST_INSTALL -eq 1 || $DRY_RUN -eq 1 ]]; then return 1; fi
  if [[ $(id -u) -eq 0 ]]; then ROOT_OK=1; return 0; fi
  command -v sudo >/dev/null 2>&1 || return 1
  if sudo -n true >/dev/null 2>&1; then ROOT_OK=1; return 0; fi
  if [[ $YES -eq 0 && -t 0 && -t 2 ]]; then
    say "Some parts need root ($1 first); sudo asks for your password once (Ctrl-C or a wrong password = they are skipped):"
    # lib/ccm_sudo_once.sh: Ctrl-C at the prompt = no root, and the install goes on (without its INT trap it would stop half-way)
    if ccm_sudo_once; then ROOT_OK=1; return 0; fi
    warn "no root: the parts that need it are listed at the end under \"Still needed from you\""
  fi
  return 1
}
# shellcheck source=lib/ccm_sudo_once.sh
. "$REPO_DIR/lib/ccm_sudo_once.sh"
as_root() { if [[ $(id -u) -eq 0 ]]; then "$@"; else sudo -n "$@"; fi; }
sudo_line() { if [[ $(id -u) -eq 0 ]]; then qcmd "$@"; else printf 'sudo %s' "$(qcmd "$@")"; fi; }

# ---- which Python -------------------------------------------------------------
# On Windows (Git Bash) `python3` is often the Microsoft Store stub: it prints "Python was not found" and exits 9009.
# The real interpreter there is `python` or the launcher `py -3`. A candidate counts only if it runs and is 3.9 or
# newer. The one chosen runs every python call below and goes into the hook commands of settings.json. When it is not
# python3, <install dir>/lib/pyshim/ gets a `python3` that runs it, and hook-safe.sh puts that folder first in PATH,
# so `python3` inside the hooks and scripts works too. On Linux and macOS python3 is chosen and nothing changes.
ON_WINDOWS=0
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) ON_WINDOWS=1 ;; esac
[[ -n "${MSYSTEM:-}" ]] && ON_WINDOWS=1
# Claude Code's own installer puts claude into ~/.local/bin, and only a login shell's profile adds that to PATH: run over
# ssh without one, `command -v claude` missed it and the install went on as if there were no claude (no search server).
# Here, before Python is chosen: every command below then resolves as in a login shell, not python3 from one PATH and
# claude from another. HOME is still the Git Bash form (/c/Users/...) here, so the entry has no drive colon.
ORIG_PATH="$PATH"   # the PATH the person's own shells have: the "add ~/.local/bin to PATH" hint below is judged by it
if [[ -d "$HOME/.local/bin" ]]; then
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH"; export PATH ;; esac
fi
py_works() { "$@" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' </dev/null >/dev/null 2>&1; }
PY=()
for cand in python3 python "py -3"; do
  read -ra words <<<"$cand"
  command -v "${words[0]}" >/dev/null 2>&1 || continue
  if py_works "${words[@]}"; then PY=("${words[@]}"); break; fi
done
if [[ ${#PY[@]} -eq 0 ]]; then
  for cand in python3 python; do
    p=$(command -v "$cand" 2>/dev/null) || continue
    v=$("$cand" -c 'import sys; print("%d.%d" % sys.version_info[:2])' </dev/null 2>&1 | tr -d '\r') || true
    if [[ "$p" == *WindowsApps* || "$v" == *"Microsoft Store"* ]]; then warn "$cand ($p) is the Microsoft Store stub, not Python"
    elif [[ "$v" =~ ^[0-9]+\.[0-9]+$ ]]; then warn "$cand is Python $v - 3.9 or newer is needed"; fi
  done
  [[ $ON_WINDOWS -eq 1 ]] && die "Python 3.9+ is required. Windows: winget install Python.Python.3.12 (or python.org, tick \"Add python.exe to PATH\"), then open a new Git Bash and re-run"
  die "python3 (3.9 or newer) is required (hooks and the installer use it)"
fi
py3() { "${PY[@]}" "$@"; }
PY_CMD=$(printf '%q ' "${PY[@]}"); PY_CMD=${PY_CMD% }   # as a shell command line: "python3", "python", "py -3"
[[ "$PY_CMD" == python3 ]] || ok "Python: $PY_CMD ($(py3 -c 'import sys; print(sys.version.split()[0])' | tr -d '\r')) - python3 here is not a working Python"
if [[ $ON_WINDOWS -eq 1 ]]; then
  # Windows Python reads paths natively: /c/Users/... would be C:\c\Users\... to it. C:/Users/... works for both
  # Git Bash and Python, so every path this installer writes (methodology.conf, settings.json) is built from it.
  HOME=$(cygpath -m "$HOME"); export HOME
  REPO_DIR=$(cygpath -m "$REPO_DIR")
  export PYTHONUTF8=1   # print() of "—" or "→" into a pipe: the Windows code page cannot encode it
  # Python on Windows ends printed lines with \r\n; lib/pyshim/sitecustomize.py makes it \n, so $(python ...) gives
  # "x", not "x\r" (the \r would end up inside every path read from methodology.conf)
  export PYTHONPATH="$(cygpath -m "$REPO_DIR/lib/pyshim")${PYTHONPATH:+;$PYTHONPATH}"
fi

# ---- --schedule-windows --uninstall: every ccm-* task of this Windows user out of Task Scheduler, then exit ----
if [[ $UNINSTALL -eq 1 && $SCHEDULE_WIN -eq 1 ]]; then
  [[ $ON_WINDOWS -eq 1 ]] || die "--schedule-windows --uninstall: this is not Windows (Git Bash) - nothing to remove from Task Scheduler"
  UN=(); [[ $DRY_RUN -eq 1 ]] && UN=(--dry-run)
  py3 "$REPO_DIR/lib/win_schedule.py" uninstall ${UN[@]+"${UN[@]}"} && ok "Task Scheduler: ccm-* tasks removed" || die "Task Scheduler: some ccm-* tasks were not removed (above)"
  exit 0
fi

# the crontab command: under tests (CCM_TEST=1) a stand-in may take its place (CCM_CRONTAB), as CCM_SCHTASKS does for schtasks
CRONTAB_CMD=crontab; [[ "${CCM_TEST:-}" == 1 && -n "${CCM_CRONTAB:-}" ]] && CRONTAB_CMD=$CCM_CRONTAB
crontab_() { "$CRONTAB_CMD" "$@"; }
have_crontab() { command -v "$CRONTAB_CMD" >/dev/null 2>&1; }

# ---- --prune-cron: our marked blocks whose install dir is gone (test installs in /tmp leave them behind) ----
if [[ $PRUNE_CRON -eq 1 ]]; then
  have_crontab || die "no crontab on this machine"
  cur=$(crontab_ -l 2>/dev/null)
  new=$(printf '%s\n' "$cur" | py3 -c '
import os, re, sys
out, skip, dropped = [], False, []
for line in sys.stdin.read().split("\n"):
    m = re.match(r"# >>> claude-code-methodology \((.*)\)$", line)
    if m and not os.path.isdir(m.group(1)):
        skip = True; dropped.append(m.group(1)); continue
    if skip:
        if line.startswith("# <<< claude-code-methodology ("): skip = False
        continue
    out.append(line)
sys.stderr.write("".join(f"  removing block of missing {d}\n" for d in dropped) or "  nothing to remove\n")
print("\n".join(out).rstrip("\n"))')
  if [[ $DRY_RUN -eq 1 ]]; then ok "dry run: crontab unchanged"; else printf '%s\n' "$new" | crontab_ - && ok "crontab pruned"; fi
  exit 0
fi

# ---- system commands the mechanisms call ----------------------------------
# flock, timeout, setsid, crontab are not on a stock macOS; Git Bash on Windows lacks flock, setsid and crontab. Without
# them nothing fails loudly (hooks under hook-safe.sh fail open, jobs are not scheduled), so name each one and what it
# stops, then go on (warn, not die).
# /bin/bash older than 4 (a stock macOS: 3.2) and a newer bash on this machine (Homebrew): the hook commands and the cron
# lines of .sh scripts start THAT bash by its full path - a hook started as "/usr/bin/env bash" gets whatever bash comes
# first in Claude Code's PATH. Empty where /bin/bash and the bash in PATH are 4+ (Linux, Git Bash): nothing changes.
HOOK_BASH=$(py3 "$REPO_DIR/lib/deps_check.py" --hook-bash 2>/dev/null | tr -d '\r') || HOOK_BASH=""
[[ -n "$HOOK_BASH" ]] && ok "hooks and scheduled .sh jobs will run under $HOOK_BASH (bash $("$HOOK_BASH" -c 'echo $BASH_VERSION' 2>/dev/null)): /bin/bash here is older than 4"

# ---- detect claude-code --------------------------------------------------
if [[ $UNINSTALL -eq 1 ]]; then :   # taking it out needs no claude
elif say "Detecting Claude Code…"; command -v claude >/dev/null 2>&1; then
  CLAUDE_VERSION=$(claude --version 2>/dev/null | head -1 || echo unknown)
  ok "claude CLI found: $CLAUDE_VERSION"
else
  warn "claude CLI not found in PATH. Install from https://code.claude.com/docs and re-run."
  if [[ $YES -eq 1 ]]; then yn=y; else read -r -p "Continue anyway? [y/N] " yn || yn=""; fi
  [[ "$yn" =~ ^[Yy]$ ]] || exit 1
fi

# ---- choose scope --------------------------------------------------------
[[ -z "$SCOPE" && $YES -eq 1 ]] && SCOPE="user"
if [[ -z "$SCOPE" ]]; then
  echo
  say "Install scope:"
  echo "  1) user     → ~/.claude/   (active in every project)"
  echo "  2) project  → <dir>/.claude/  (active only in this project)"
  choice=$(ask "Choose 1 or 2" "1")
  case "$choice" in
    1) SCOPE="user" ;;
    2) SCOPE="project" ;;
    *) die "invalid choice" ;;
  esac
fi

if [[ "$SCOPE" == "user" ]]; then
  TARGET="$HOME/.claude"
elif [[ "$SCOPE" == "project" ]]; then
  if [[ -z "$PROJECT_DIR" ]]; then
    PROJECT_DIR=$(ask "Project directory" "$PWD")
  fi
  [[ -d "$PROJECT_DIR" ]] || die "project dir does not exist: $PROJECT_DIR"
  PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd)   # absolute: hooks run with any cwd
  [[ $ON_WINDOWS -eq 1 ]] && PROJECT_DIR=$(cygpath -m "$PROJECT_DIR")   # C:/...: Windows Python reads this path too
  TARGET="$PROJECT_DIR/.claude"
fi

# ---- a test install? -----------------------------------------------------------
# CCM_TEST=1, or the install dir under a temp dir: nothing downloaded, nothing started in the background, nothing run as
# root, no crontab written (a stand-in crontab under CCM_TEST=1 is written: CCM_CRONTAB). What would be done is printed.
# macOS: TMPDIR ends in "/" (/var/folders/xx/T/), so "$TMPDIR"/* never matched a mktemp -d path there
TMPD=${TMPDIR:-/nonexistent}; TMPD=${TMPD%/}; [[ -n "$TMPD" ]] || TMPD=/nonexistent
is_temp() { case "$1" in /tmp/*|/var/tmp/*|"$TMPD"/*) return 0 ;; esac; return 1; }
TEST_INSTALL=0; TEST_WHY=""
if is_temp "$TARGET"; then TEST_INSTALL=1; TEST_WHY="a temp dir"
elif [[ "${CCM_TEST:-}" == 1 ]]; then TEST_INSTALL=1; TEST_WHY="a test install (CCM_TEST=1)"; fi
STANDIN_CRON=0; [[ "${CCM_TEST:-}" == 1 && -n "${CCM_CRONTAB:-}" ]] && STANDIN_CRON=1
ON_LINUX=0; [[ "$(uname -s 2>/dev/null)" == Linux && $ON_WINDOWS -eq 0 ]] && ON_LINUX=1
SYSTEMCTL=${CCM_SYSTEMCTL:-systemctl}
has_systemd() { command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; }   # systemd is PID 1 here


# ---- which parts: a fresh install takes all of them; a re-run keeps what the person had ------------------------------
# .methodology-installed/parts (written at the end of every install) says per part on / waiting / skipped / off. On a
# re-run a part recorded off stays off, a part this version adds is not put in by itself (named at the end), and only
# --with-<part> / --without-<part> on this run changes that. An install from before the parts were recorded (a source
# stamp, no parts file): the parts whose files are already there, nothing else.
PARTS_FILE="$TARGET/.methodology-installed/parts"; PARTS_FROM=""; NEW_PARTS=""
part_present() {   # part_present <part>: its footprint from an install that did not record its parts
  case $1 in
    mobile-bot) [[ -f "$TARGET/mobile-bot/bot.py" ]] ;;
    offsite-backup) [[ -d "$TARGET/addons/offsite-backup" || -f "$TARGET/scripts/backup/backup-restic.sh" ]] ;;
    agent-browser|net-change|dashboard|reader|session-hygiene) [[ -d "$TARGET/addons/$1" ]] ;;
    git-guard) [[ -L "$HOME/.local/bin/git" ]] && grep -qF "# >>> ccm git-guard >>>" "$HOME/.bashrc" 2>/dev/null ;;
    git-snapshot) have_crontab && crontab_ -l 2>/dev/null | grep -qF "$TARGET/scripts/daily-git-snapshot.sh" ;;
    releaser) [[ -f /etc/cron.d/ccm-releaser ]] && grep -qF "$TARGET/scripts/releaser.py" /etc/cron.d/ccm-releaser ;;
    *) return 1 ;;
  esac
}
settings_names_target() {   # settings.json of the install dir has env.CLAUDE_METHODOLOGY_DIR = the install dir (an install of ours)
  [[ -f "$TARGET/settings.json" ]] && py3 - "$TARGET/settings.json" "$TARGET" <<'PYSET2' 2>/dev/null
import json, os, sys
try:
    d = (json.load(open(sys.argv[1], encoding="utf-8")).get("env") or {}).get("CLAUDE_METHODOLOGY_DIR", "")
except (OSError, ValueError, AttributeError):
    sys.exit(1)
n = lambda p: os.path.normpath(os.path.realpath(p)) if p else ""
sys.exit(0 if d and n(d) == n(sys.argv[2]) else 1)
PYSET2
}
if [[ $UNINSTALL -eq 0 && $MINIMAL -eq 0 ]]; then
  if [[ -f "$PARTS_FILE" ]]; then PARTS_FROM="the last install"
  elif [[ -f "$TARGET/.methodology-installed/source" || -f "$TARGET/hooks/hook-safe.sh" ]] || settings_names_target; then
    PARTS_FROM="an install from before the parts were recorded"   # source stamp: since 2026-11-16; older ones have our hooks
  fi
  if [[ -n "$PARTS_FROM" ]]; then
    for p in $PARTS; do
      v=$(part_var "$p"); eval "said=\${SET_$v:-0}"; [[ $said == 1 ]] && continue
      if [[ -f "$PARTS_FILE" ]]; then st=$(awk -F'\t' -v p="$p" '$1 == p { print $2; exit }' "$PARTS_FILE")
      elif part_present "$p"; then st=on; else st=""; fi
      case "$st" in
        on|waiting|skipped) eval "$v=1" ;;
        off) eval "$v=0" ;;
        *) eval "$v=0"   # new in this version, or never had: not added without a word (the two off by default: their own line)
           case " $DEFAULT_OFF " in *" $p "*) ;; *) NEW_PARTS="$NEW_PARTS $p" ;; esac ;;
      esac
    done
    say "Parts as on $PARTS_FROM (--with-<part> adds one, --without-<part> leaves one out)"
  fi
fi

# ---- system commands the mechanisms call (for the parts this run installs) ----
# an add-on's own needs only when it is installed (agent-browser: node, npm, a Chrome/Chromium)
DEPS_ARGS=(); part_on agent-browser && DEPS_ARGS+=(--addon agent-browser)
DEPS_MISSING=""
[[ $UNINSTALL -eq 1 ]] || { DEPS_MISSING=$(py3 "$REPO_DIR/lib/deps_check.py" ${DEPS_ARGS[@]+"${DEPS_ARGS[@]}"} 2>&1) || DEPS_MISSING="deps_check.py failed: $DEPS_MISSING"; }
if [[ -n "$DEPS_MISSING" ]]; then
  warn "Some system commands are missing — the install goes on, but these parts will not work until you install them:"
  printf '%s\n' "$DEPS_MISSING" | sed 's/^/  /' >&2
fi

# ---- --uninstall: take our parts back out; the person's things stay; everything removed goes to the trash ----------
if [[ $UNINSTALL -eq 1 ]]; then
  DRYNOTE=""; [[ $DRY_RUN -eq 1 ]] && DRYNOTE=" (dry run: nothing is changed)"
  say "Uninstalling from: $TARGET$DRYNOTE"
  [[ -d "$TARGET" ]] || { ok "nothing to remove: $TARGET does not exist"; exit 0; }
  # the install dir resolved: ~/.claude may be a symlink (macOS: /var is /private/var), and a setup script that wrote
  # readlink -f into a link or a unit names that path; ours = either spelling
  TARGET_P=$(cd "$TARGET" 2>/dev/null && pwd -P) || TARGET_P=$TARGET
  ours_in() { grep -qF "$TARGET/$1" "$2" 2>/dev/null || grep -qF "$TARGET_P/$1" "$2" 2>/dev/null; }   # ours_in <rel path> <file>
  link_to() {   # link_to <link> <rel path>: the link points at our copy (by either spelling, or resolved)
    [[ -L "$1" ]] || return 1
    local to; to=$(readlink "$1")
    [[ "$to" == "$TARGET/$2" || "$to" == "$TARGET_P/$2" ]] && return 0
    to=$(cd "$(dirname "$1")" 2>/dev/null && cd "$(dirname "$to")" 2>/dev/null && pwd -P)/$(basename "$to")
    [[ "$to" == "$TARGET_P/$2" ]]
  }
  # the trash: CCM_TRASH_DIR from the environment or methodology.conf, else ~/.claude-trash; one folder for this run
  TRASH=$(CLAUDE_METHODOLOGY_CONF="$TARGET/methodology.conf" py3 "$REPO_DIR/lib/ccm_conf.py" CCM_TRASH_DIR 2>/dev/null | tr -d '\r') || TRASH=""
  [[ -n "$TRASH" ]] || TRASH="$HOME/.claude-trash"
  UNTRASH="$TRASH/ccm-uninstall-$(date +%Y%m%d-%H%M%S)"
  UNSEC=$(CLAUDE_METHODOLOGY_CONF="$TARGET/methodology.conf" py3 "$REPO_DIR/lib/ccm_conf.py" CCM_SECRETS_DIR 2>/dev/null | tr -d '\r') || UNSEC=""
  UNPY=(py3 "$REPO_DIR/lib/ccm_uninstall.py")
  UNDRY=(); [[ $DRY_RUN -eq 1 ]] && UNDRY=(--dry-run)
  LIVE=1; [[ $DRY_RUN -eq 1 || $TEST_INSTALL -eq 1 ]] && LIVE=0   # 0: nothing outside the files is stopped or run
  # 1. the reader started by install.sh (no pid file: the processes whose argv names our reader-server.py)
  if [[ -f "$TARGET/addons/reader/reader-server.py" ]]; then
    pids=$("${UNPY[@]}" pids "$TARGET/addons/reader/reader-server.py" "$TARGET_P/addons/reader/reader-server.py" 2>/dev/null) || pids=""
    if [[ -n "$pids" && $LIVE -eq 1 ]]; then kill $pids 2>/dev/null && echo "  stopped the reader (pid $pids)"
    elif [[ -n "$pids" ]]; then echo "  would stop the reader (pid $pids)"; fi
  fi
  # 2. root-level parts: the exact commands; run only when this already is root (never through sudo here)
  ROOT_CMDS=()
  rc_add() { ROOT_CMDS+=("$(qcmd "$@")"); }
  SYSD=/etc/systemd/system
  if [[ -f $SYSD/ccm-mobile-bot.service ]] && ours_in mobile-bot $SYSD/ccm-mobile-bot.service; then
    rc_add systemctl disable --now ccm-mobile-bot.service
    for f in $SYSD/ccm-mobile-bot.service /usr/local/sbin/ccm-bot-inbox /usr/local/sbin/ccm-bot-blocker /etc/sudoers.d/ccm-mobile-bot; do
      [[ -e "$f" ]] && rc_add mv "$f" "$UNTRASH/_system/"
    done
    rc_add systemctl daemon-reload
  fi
  if link_to /usr/local/bin/net-change addons/net-change/net-change; then
    rc_add mv /usr/local/bin/net-change "$UNTRASH/_system/"
  fi
  ab=0
  for n in br br-ask; do
    if link_to /usr/local/bin/$n addons/agent-browser/$n; then rc_add mv /usr/local/bin/$n "$UNTRASH/_system/"; ab=1; fi
  done
  if [[ $ab -eq 1 && -f $SYSD/agent-browser.service ]] && grep -q '^Description=Headless Chrome for agents' $SYSD/agent-browser.service; then
    rc_add systemctl disable --now agent-browser.service; rc_add mv $SYSD/agent-browser.service "$UNTRASH/_system/"; rc_add systemctl daemon-reload
  fi
  if [[ -f /etc/cron.d/ccm-releaser ]] && ours_in scripts/releaser.py /etc/cron.d/ccm-releaser; then
    rc_add mv /etc/cron.d/ccm-releaser "$UNTRASH/_system/"
    [[ -d /var/lib/ccm-release ]] && rc_add mv /var/lib/ccm-release "$UNTRASH/_system/"
    id releaser >/dev/null 2>&1 && rc_add userdel releaser
  fi
  if [[ ${#ROOT_CMDS[@]} -gt 0 ]]; then
    ROOT_CMDS=("$(qcmd mkdir -p "$UNTRASH/_system")" "${ROOT_CMDS[@]}")
    if [[ $LIVE -eq 1 && $(id -u) -eq 0 ]]; then
      say "Root-level parts:"; for c in "${ROOT_CMDS[@]}"; do echo "  + $c"; eval "$c" || warn "failed: $c"; done
    else
      say "Root-level parts (this is not root, so they stay until you run these):"
      for c in "${ROOT_CMDS[@]}"; do echo "  sudo $c"; done
    fi
  fi
  # 3. the dashboard's systemd --user unit (its own --uninstall stops it; the unit file goes to this run's trash)
  DUNIT="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/ccm-dashboard.service"
  if [[ -f "$DUNIT" ]] && ours_in addons/dashboard/dashboard.py "$DUNIT"; then
    if [[ $LIVE -eq 1 || ( "${CCM_TEST:-}" == 1 && -n "${CCM_SYSTEMCTL:-}" && $DRY_RUN -eq 0 ) ]] && [[ -f "$TARGET/addons/dashboard/setup-dashboard.sh" ]]; then
      CCM_TRASH_DIR="$UNTRASH/.config/systemd/user" bash "$TARGET/addons/dashboard/setup-dashboard.sh" --uninstall | grep -v 'Linger is left' || true
    else
      echo "  $([[ $DRY_RUN -eq 1 ]] && echo would run || echo "skipped for $TEST_WHY"): systemctl --user disable --now ccm-dashboard.service"
    fi
    [[ -f "$DUNIT" ]] && "${UNPY[@]}" move --home "$HOME" --trash "$UNTRASH" ${UNDRY[@]+"${UNDRY[@]}"} "$DUNIT"
  fi
  # 4. crontab: our block for this install dir, and the offsite-backup block when it runs scripts from here
  if have_crontab; then
    cur=$(crontab_ -l 2>/dev/null) || cur=""
    if new=$(printf '%s\n' "$cur" | "${UNPY[@]}" cron-strip "$TARGET"); then
      if [[ $DRY_RUN -eq 1 ]]; then echo "  (would remove the block(s) above from the crontab)"
      elif [[ $TEST_INSTALL -eq 1 && $STANDIN_CRON -eq 0 ]]; then echo "  (would remove the block(s) above from the crontab; skipped for $TEST_WHY)"
      else
        mkdir -p "$UNTRASH" && printf '%s\n' "$cur" > "$UNTRASH/crontab.before-uninstall"
        { [[ -z "$new" ]] || printf '%s\n' "$new"; } | crontab_ - && ok "crontab: our lines removed (the old crontab: $UNTRASH/crontab.before-uninstall)"
      fi
    fi
  fi
  # 4b. the search server we registered in Claude Code (~/.claude.json): its script goes to the trash below, so a server
  # left registered would show as failed in every session. Only when it runs our copy; a test install with a real HOME
  # leaves ~/.claude.json alone.
  if command -v claude >/dev/null 2>&1 && ! { [[ $TEST_INSTALL -eq 1 ]] && ! is_temp "$HOME"; }; then
    mget=$(claude mcp get search 2>/dev/null) || mget=""
    if [[ -n "$mget" ]] && { grep -qF "$TARGET/mcp/search_mcp.py" <<<"$mget" || grep -qF "$TARGET_P/mcp/search_mcp.py" <<<"$mget"; }; then
      ours_search=1
    else ours_search=0; fi
    # ours = our script AND the user scope we registered it in; a project/local entry is someone's own choice
    if [[ $ours_search -eq 1 ]] && ! grep -qiE '^[[:space:]]*Scope:[[:space:]]*User' <<<"$mget"; then
      echo "  left: the search server in Claude Code runs our search_mcp.py but is not in the user scope - remove it yourself if you want: claude mcp remove search"
    elif [[ $ours_search -eq 1 ]]; then
      if [[ $DRY_RUN -eq 1 ]]; then echo "  would run: claude mcp remove --scope user search (the web-search server of this install)"
      elif claude mcp remove --scope user search >/dev/null 2>&1; then echo "  removed the web-search server from Claude Code (claude mcp remove --scope user search)"
      else warn "could not remove the search server: claude mcp remove --scope user search"; fi
    fi
  fi
  # 5. Windows: the ccm-* Task Scheduler tasks
  if [[ $ON_WINDOWS -eq 1 ]] && { [[ "${CCM_TEST:-}" != 1 ]] || [[ -n "${CCM_SCHTASKS:-}" ]]; }; then
    py3 "$REPO_DIR/lib/win_schedule.py" uninstall ${UNDRY[@]+"${UNDRY[@]}"} || warn "Task Scheduler: some ccm-* tasks were not removed (above)"
  fi
  # 6. the files: ours into the trash, yours stay (lib/ccm_uninstall.py says which and why)
  say "Files:"
  out=$("${UNPY[@]}" files --repo "$REPO_DIR" --target "$TARGET" --home "$HOME" --trash "$UNTRASH" --scope "$SCOPE" --secrets "$UNSEC" ${UNDRY[@]+"${UNDRY[@]}"}) && rc=0 || rc=$?
  printf '%s\n' "$out" | grep -v '^SUMMARY ' || true   # only the summary = nothing to list
  sumline=$(printf '%s\n' "$out" | sed -n 's/^SUMMARY //p')
  moved=$(printf '%s\n' "$sumline" | sed -n 's/.*moved=\([0-9]*\).*/\1/p'); edited=$(printf '%s\n' "$sumline" | sed -n 's/.*edited=\([0-9]*\).*/\1/p')
  echo
  if [[ "${moved:-0}" == 0 && "${edited:-0}" == 0 ]]; then ok "nothing of ours left in $TARGET"
  elif [[ $DRY_RUN -eq 1 ]]; then ok "dry run: $moved item(s) would go to $UNTRASH"
  else ok "uninstalled: $moved item(s) moved to $UNTRASH (take any of them back from there)"; fi
  echo "  Kept: your memory, methodology.conf, your own CLAUDE.md, skills, agents, hooks and lessons, your reminders and own supervisor checks, your secrets, backups, the workspace, the trash, your chats."
  echo "  A later ./install.sh starts fresh, with every part: the record of the parts you chose went to the trash with .methodology-installed/."
  [[ $rc -eq 0 ]] || die "some files could not be moved (above)"
  exit 0
fi

say "Installing to: $TARGET"
do_or_show mkdir -p "$TARGET"/{hooks,scripts,skills,memory,lib,bin,tests}

# ---- settings for this machine (methodology.conf) -------------------------
CONF="$TARGET/methodology.conf"
if [[ -f "$CONF" ]]; then
  ok "keeping your $CONF (delete it to be asked again)"
else
  say "A few settings for this machine (Enter = default):"
  def_name=""   # the full name from the user database; none in Git Bash (no getent) or macOS - then the login name
  command -v getent >/dev/null 2>&1 && def_name=$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f5 | cut -d, -f1) || true
  [[ -n "$def_name" ]] || def_name=${USERNAME:-$(id -un)}
  # --project: the workspace (AGENTS.md, MISTAKES.md, LIBRARY.md, Agents/, the shared documents) must not land in the
  # person's own repo, where it would show in their git status and get committed. Default: ~/claude-workspace/<name of
  # the project folder>; when that folder already serves another project (its .ccm-project names a different path, or
  # it is not ours), <name>-<8 hex of the project path>. --workspace <the project dir> puts it in the repo on purpose.
  if [[ "$SCOPE" == "project" ]]; then
    def_ws="$HOME/claude-workspace/$(basename "$PROJECT_DIR")"
    if [[ -e "$def_ws" && "$(cat "$def_ws/.ccm-project" 2>/dev/null)" != "$PROJECT_DIR" ]]; then
      def_ws="$def_ws-$(py3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:8])' "$PROJECT_DIR")"
    fi
  else def_ws="$HOME/claude-projects"; fi
  def_tz=$(cat /etc/timezone 2>/dev/null || { command -v timedatectl >/dev/null 2>&1 && timedatectl show -p Timezone --value 2>/dev/null; } || true)
  C_NAME="${OPT_NAME:-$(ask "Your name — agents address their hints to it" "$def_name")}"
  C_WS="${OPT_WORKSPACE:-$(ask "Workspace folder (agent folders, mistakes journal)" "$def_ws")}"
  C_TZ="${OPT_TZ:-$(ask "Time zone (IANA, empty = system)" "$def_tz")}"
  # the workspace must be absolute: hooks run with any cwd, a relative "n" would mean a different folder each time
  case "$C_WS" in
    "~") C_WS="$HOME" ;;
    "~/"*) C_WS="$HOME/${C_WS#\~/}" ;;
    /*|[A-Za-z]:[/\\]*) ;;   # C:/... or C:\... = absolute on Windows
    *) warn "workspace \"$C_WS\" is relative — using $HOME/$C_WS"; C_WS="$HOME/$C_WS" ;;
  esac
  [[ $ON_WINDOWS -eq 1 ]] && C_WS=$(cygpath -m "$C_WS")   # /c/x or C:\x -> C:/x: Windows Python reads this path
  C_TRASH="$HOME/.claude-trash"
  C_SECRETS="$HOME/.config/claude-secrets"
  # a dry run writes it into a temp dir of its own, so everything below reads the settings it would have
  CONF_OUT="$CONF"
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  DRY: would write $CONF (name=$C_NAME, workspace=$C_WS, timezone=$C_TZ)"
    DRY_TMP=$(mktemp -d) && [[ -d "$DRY_TMP" ]] || die "no temp dir for the dry run"
    trap 'rm -rf "${DRY_TMP:?}"' EXIT   # the temp dir this run made
    CONF_OUT="$DRY_TMP/methodology.conf"
  fi
  py3 - "$REPO_DIR/methodology.conf.template" "$CONF_OUT" "$C_NAME" "$C_WS" "$C_TRASH" "$C_SECRETS" "$C_TZ" <<'PYCONF'
import os, shlex, sys
src, dst, name, ws, trash, secrets, tz = sys.argv[1:]
hb = os.path.join(os.path.expanduser("~"), ".claude", "supervisor", "heartbeat")
text = open(src, encoding="utf-8").read()
for key, val in (("__HUMAN_NAME__", name), ("__WORKSPACE__", ws), ("__TRASH_DIR__", trash),
               ("__SECRETS_DIR__", secrets), ("__TIMEZONE__", tz), ("__SUPERVISOR_HEARTBEAT__", hb)):
  text = text.replace('"' + key + '"', shlex.quote(val) if val else '""')
open(dst, "w", encoding="utf-8").write(text)
PYCONF
  [[ $DRY_RUN -eq 1 ]] || ok "wrote $CONF"
  do_or_show mkdir -p "$C_WS" "$C_TRASH" "$C_SECRETS"
  do_or_show chmod 700 "$C_SECRETS"
  # which project this default workspace belongs to: a second project with the same folder name gets its own
  [[ "$SCOPE" == "project" && "$C_WS" == "$def_ws" && $DRY_RUN -eq 0 ]] && echo "$PROJECT_DIR" > "$C_WS/.ccm-project"
fi

# a setting from methodology.conf. A dry run has copied nothing: the repo's lib/ reads the file it would have written.
EFF_CONF="$CONF"; [[ $DRY_RUN -eq 1 && ! -f "$CONF" ]] && EFF_CONF="$CONF_OUT"
conf() {
  if [[ $DRY_RUN -eq 1 ]]; then CCM_CLAUDE_DIR="$TARGET" CLAUDE_METHODOLOGY_CONF="$EFF_CONF" py3 "$REPO_DIR/lib/ccm_conf.py" "$@"
  else py3 "$TARGET/lib/ccm_conf.py" "$@"; fi
}
# the scripts a step runs: the installed copies; on a dry run nothing is copied, so the repo's own copies stand in
if [[ $DRY_RUN -eq 1 ]]; then SCR_DIR="$REPO_DIR/scripts"; MB_DIR="$REPO_DIR/addons/mobile-bot"; AD_DIR="$REPO_DIR/addons"
  export CLAUDE_METHODOLOGY_CONF="$EFF_CONF" CCM_CLAUDE_DIR="$TARGET"   # for those copies: the settings of this install
else SCR_DIR="$TARGET/scripts"; MB_DIR="$TARGET/mobile-bot"; AD_DIR="$TARGET/addons"; fi

# ---- backup existing -----------------------------------------------------
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
backup_if_exists() {  # backup_if_exists <installed path> [repo source] — no backup when it is identical to the source
  local path="$1" src="${2:-}"
  if [[ -e "$path" ]]; then
    [[ -n "$src" ]] && diff -rq "$src" "$path" >/dev/null 2>&1 && return 0
    do_or_show cp -a "$path" "${path}.bak-${TIMESTAMP}"
    warn "backed up existing $path → ${path}.bak-${TIMESTAMP}"
  fi
}

# ---- copy core files -----------------------------------------------------
say "Copying CLAUDE.md (operating core)…"
# CLAUDE.md is meant to be edited (the personal-taste sections). Overwrite it only if it is
# exactly what we installed last time; otherwise keep the user's file and put ours next to it.
STAMP_DIR="$TARGET/.methodology-installed"
sha_of() { py3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
# CLAUDE.md: never overwrite a file the user wrote or edited. Our rules then go next to it (CLAUDE.md.new) together with
# CLAUDE.md.changes = what changed in OUR rules since the version this user last merged (.methodology-installed/
# CLAUDE.md.base; no base = the whole file). The installing agent merges by meaning: keep the user's notes, add ours,
# ask the user on contradictions, and on an update apply only the changes. Gluing files mechanically (or an @import)
# would load contradicting rules side by side and bring a rejected rule back on every update.
BASE="$STAMP_DIR/CLAUDE.md.base"
claude_md_given() { if [[ $DRY_RUN -eq 0 ]]; then mkdir -p "$STAMP_DIR"; sha_of "$TARGET/CLAUDE.md" > "$STAMP_DIR/CLAUDE.md.sha256"; cp "$REPO_DIR/CLAUDE.md" "$BASE"; fi; }
if [[ ! -e "$TARGET/CLAUDE.md" ]] || \
   [[ -f "$STAMP_DIR/CLAUDE.md.sha256" && "$(sha_of "$TARGET/CLAUDE.md")" == "$(cat "$STAMP_DIR/CLAUDE.md.sha256")" ]]; then
  do_or_show cp "$REPO_DIR/CLAUDE.md" "$TARGET/CLAUDE.md"
  claude_md_given
elif cmp -s "$REPO_DIR/CLAUDE.md" "$TARGET/CLAUDE.md"; then
  [[ -f "$BASE" ]] || claude_md_given   # already current
elif [[ -f "$BASE" ]] && cmp -s "$REPO_DIR/CLAUDE.md" "$BASE"; then
  :   # the user already merged this version of our rules into their own file
else
  do_or_show cp "$REPO_DIR/CLAUDE.md" "$TARGET/CLAUDE.md.new"
  if [[ $DRY_RUN -eq 0 ]]; then
    mkdir -p "$STAMP_DIR"
    if [[ -f "$BASE" ]]; then diff -u --label "our rules, last merged" --label "our rules, now" "$BASE" "$REPO_DIR/CLAUDE.md" > "$TARGET/CLAUDE.md.changes" || true
    else { echo "# First merge: all of our rules are new to this CLAUDE.md"; cat "$REPO_DIR/CLAUDE.md"; } > "$TARGET/CLAUDE.md.changes"; fi
  fi
  warn "CLAUDE.md is your own — not touched. Our rules are in CLAUDE.md.new, what changed in them is CLAUDE.md.changes."
  warn "  Merge (the installing agent does it): keep everything in CLAUDE.md, add from CLAUDE.md.changes what it lacks,"
  warn "  ask the user one line for each rule that contradicts theirs, show the result; then mark it merged:"
  warn "  mv $TARGET/CLAUDE.md.new $BASE   (CLAUDE.md.changes can go to the trash)"
fi

say "Copying hooks…"
for f in "$REPO_DIR"/hooks/*.sh "$REPO_DIR"/hooks/*.py; do
  [[ -f "$f" ]] || continue
  name=$(basename "$f")
  backup_if_exists "$TARGET/hooks/$name" "$f"
  do_or_show cp "$f" "$TARGET/hooks/$name"
  do_or_show chmod +x "$TARGET/hooks/$name"
done

say "Copying scripts…"
for f in "$REPO_DIR"/scripts/*; do
  [[ -f "$f" ]] || continue
  name=$(basename "$f")
  backup_if_exists "$TARGET/scripts/$name" "$f"
  do_or_show cp "$f" "$TARGET/scripts/$name"
  case "$name" in *.sh|*.py) do_or_show chmod +x "$TARGET/scripts/$name" ;;
    *.md|*.txt) ;;
    *) [[ "$(head -c 2 "$f")" == "#!" ]] && do_or_show chmod +x "$TARGET/scripts/$name" ;; esac
done

say "Copying shared library, tools and tests…"
for f in "$REPO_DIR"/lib/*.py "$REPO_DIR"/lib/*.sh; do
  [[ -f "$f" ]] || continue
  do_or_show cp "$f" "$TARGET/lib/$(basename "$f")"
done
# Windows, or python3 is not a working Python: lib/pyshim/ (see "which Python" at the top). env.sh is sourced by
# hook-safe.sh before every hook; python3 there runs the chosen Python; sitecustomize.py (Windows only) gives \n line ends.
SHIM="$TARGET/lib/pyshim"
if [[ $ON_WINDOWS -eq 1 || "$PY_CMD" != python3 ]]; then
  if [[ $DRY_RUN -eq 1 ]]; then echo "  DRY: would write $SHIM/ (python3 -> $PY_CMD, env.sh)"
  else
    mkdir -p "$SHIM"
    shim_u="$SHIM"; [[ $ON_WINDOWS -eq 1 ]] && shim_u=$(cygpath -u "$SHIM")   # a PATH entry: C:/ would split at the colon
    { echo "# Written by install.sh: sourced by hooks/hook-safe.sh before every hook. Re-run install.sh to change it."
      printf 'CCM_PYSHIM=%q\n' "$shim_u"
      echo 'case ":$PATH:" in *":$CCM_PYSHIM:"*) ;; *) PATH="$CCM_PYSHIM:$PATH" ;; esac'
      if [[ $ON_WINDOWS -eq 1 ]]; then
        cp "$REPO_DIR/lib/pyshim/sitecustomize.py" "$SHIM/sitecustomize.py"
        printf 'CCM_PYSHIM_W=%q\n' "$(cygpath -m "$SHIM")"
        echo 'case ";${PYTHONPATH:-};" in *";$CCM_PYSHIM_W;"*) ;; *) PYTHONPATH="$CCM_PYSHIM_W${PYTHONPATH:+;$PYTHONPATH}" ;; esac'
        echo 'PYTHONUTF8=1; export PYTHONPATH PYTHONUTF8'
      fi
      echo 'export PATH CCM_PYSHIM'; } > "$SHIM/env.sh"
    # python3 = the chosen Python, looked up in PATH without this folder (so python3 as the choice is not this file);
    # PATH itself stays as it is, so a bash script the Python starts still finds this python3.
    { echo '#!/usr/bin/env bash'
      echo "# Written by install.sh: python3 on this machine runs $PY_CMD. Re-run install.sh to change it."
      echo '. "$(dirname "$0")/env.sh"'
      echo 'p=":$PATH:"; p=${p//":$CCM_PYSHIM:"/:}'
      echo "real=\$(PATH=\${p:1:\${#p}-2} command -v ${PY[0]}) || { echo \"python3 (lib/pyshim): ${PY[0]} is not in PATH\" >&2; exit 127; }"
      echo "exec \"\$real\"${PY[1]:+ ${PY[*]:1}} \"\$@\""; } > "$SHIM/python3"
    chmod +x "$SHIM/python3"
    . "$SHIM/env.sh"   # from here on, what this installer starts (supervisor, checks, add-on setup) finds it too
    ok "lib/pyshim: python3 in hooks and scripts runs $PY_CMD"
  fi
fi
for f in "$REPO_DIR"/bin/*; do
  [[ -f "$f" ]] || continue
  name=$(basename "$f")
  backup_if_exists "$TARGET/bin/$name" "$f"
  do_or_show cp "$f" "$TARGET/bin/$name"
  do_or_show chmod +x "$TARGET/bin/$name"
done
for f in "$REPO_DIR"/tests/*; do
  [[ -f "$f" ]] || continue
  do_or_show cp "$f" "$TARGET/tests/$(basename "$f")"
  do_or_show chmod +x "$TARGET/tests/$(basename "$f")"
done
if [[ "$SCOPE" == "user" ]] && compgen -G "$TARGET/bin/*" >/dev/null; then
  do_or_show mkdir -p "$HOME/.local/bin"
  BIN_MARK="# claude-code-methodology: runs"
  for f in "$TARGET"/bin/*; do
    l="$HOME/.local/bin/$(basename "$f")"
    [[ -e "$l" && ! -L "$l" ]] && ! grep -qs "^$BIN_MARK" "$l" && { warn "~/.local/bin/$(basename "$f") exists and is not ours — left alone"; continue; }
    do_or_show ln -sfn "$f" "$l"
    # Git Bash without developer mode: ln -s makes a COPY. A copy is never updated and finds no ../lib, so a small script
    # that runs the installed tool goes there instead (marked, so a re-run knows it is ours)
    if [[ $DRY_RUN -eq 0 && ! -L "$l" ]]; then
      { echo '#!/usr/bin/env bash'; echo "$BIN_MARK $f (ln -s copies on this system)"
        [[ -f "$SHIM/env.sh" ]] && printf '. %q\n' "$SHIM/env.sh"
        printf 'exec %q "$@"\n' "$f"; } > "$l" && chmod +x "$l"
    fi
  done
  case ":$ORIG_PATH:" in *":$HOME/.local/bin:"*) ;; *) warn "add ~/.local/bin to PATH for the tools (secret-scan, swap-live, creds, rename-ref)" ;; esac
fi

say "Supervisor registry…"
do_or_show mkdir -p "$TARGET/config"
for f in "$REPO_DIR"/config/*; do
  [[ -f "$f" ]] || continue
  do_or_show cp "$f" "$TARGET/config/$(basename "$f")"
done
if [[ $DRY_RUN -eq 0 && -f "$TARGET/scripts/supervisor.py" ]]; then
  py3 "$TARGET/scripts/supervisor.py" --init "$TARGET/config/supervisor-checks.template.json" 2>&1 | tail -1 || warn "supervisor --init failed"
fi

say "Copying MCP servers…"
do_or_show mkdir -p "$TARGET/mcp"
for f in "$REPO_DIR"/mcp/*.py; do
  [[ -f "$f" ]] || continue
  do_or_show cp "$f" "$TARGET/mcp/$(basename "$f")"
done
# Web search keys (Tavily, Exa): asked once, empty = skip; --yes skips (or takes TAVILY_API_KEY / EXA_API_KEY from
# the environment). Keys go to <secrets>/search.env (0600), never into the workspace. With a key and the claude CLI,
# the server is registered right away — a key without the registration would leave the agent with no search at all.
[[ $DRY_RUN -eq 1 ]] && echo "  DRY: would ask for Tavily / Exa keys (Enter = skip) and register the search server"
if [[ -f "$REPO_DIR/mcp/search_mcp.py" && $DRY_RUN -eq 0 ]]; then
  SECRETS=$(conf CCM_SECRETS_DIR); SENV="$SECRETS/search.env"
  t_key="${TAVILY_API_KEY:-}"; e_key="${EXA_API_KEY:-}"
  if [[ $YES -eq 0 && ! -s "$SENV" ]]; then
    echo; say "Web search for agents (optional; free tiers exist): paste keys, Enter to skip"
    read -r -s -p "  Tavily API key: " t_key || t_key=""; echo   # no stdin (an agent runs this) = skip, not abort under set -e
    read -r -s -p "  Exa API key: " e_key || e_key=""; echo
  fi
  # a key is one word of letters, digits, - and _, 16 or more long; a name, a path or a "y" (a script answering another
  # list of questions) is not saved as a key and does not register the server
  key_ok() { [[ "$1" =~ ^[A-Za-z0-9_-]{16,}$ ]]; }
  if [[ -n "$t_key" ]] && ! key_ok "$t_key"; then warn "that is not a Tavily key - not saved"; t_key=""; fi
  if [[ -n "$e_key" ]] && ! key_ok "$e_key"; then warn "that is not an Exa key - not saved"; e_key=""; fi
  if [[ -n "$t_key$e_key" ]]; then
    mkdir -p "$SECRETS" && chmod 700 "$SECRETS"
    ( umask 077; : > "$SENV"   # if-blocks, not `[[ ]] && echo`: an empty last key made the subshell fail under set -e
      if [[ -n "$t_key" ]]; then echo "TAVILY_API_KEY=$t_key" >> "$SENV"; fi
      if [[ -n "$e_key" ]]; then echo "EXA_API_KEY=$e_key" >> "$SENV"; fi )
    ok "search keys written to $SENV (mode 600)"
  fi
  if [[ -s "$SENV" ]]; then
    if [[ $TEST_INSTALL -eq 1 ]] && ! is_temp "$HOME"; then
      echo "  would register the search server (claude mcp add --scope user search; skipped for $TEST_WHY with a real HOME: ~/.claude.json left alone)"
    elif command -v claude >/dev/null 2>&1; then
      if claude mcp get search >/dev/null 2>&1; then ok "search MCP server already registered"
      elif claude mcp add --scope user search -- "${PY[@]}" "$TARGET/mcp/search_mcp.py" >/dev/null 2>&1; then ok "search MCP server registered (claude mcp add --scope user search)"
      else warn "could not register the search server: claude mcp add --scope user search -- $PY_CMD \"$TARGET/mcp/search_mcp.py\""; fi
    else
      warn "keys saved; register the search server once the claude CLI is installed: claude mcp add --scope user search -- $PY_CMD \"$TARGET/mcp/search_mcp.py\""
    fi
  else
    need "a Tavily and/or Exa API key (free tiers exist) → $SENV (TAVILY_API_KEY=..., EXA_API_KEY=...; docs/accounts.md) → web search for the agents; then ./install.sh again registers it"
  fi
fi

say "Copying skills…"
for d in "$REPO_DIR"/skills/*/; do
  [[ -d "$d" ]] || continue
  name=$(basename "$d")
  # a backup must NOT stay in skills/: Claude Code loads every folder there, so skills/x.bak-* = a duplicate skill
  if [[ -d "$TARGET/skills/$name" ]] && ! diff -rq "$d" "$TARGET/skills/$name" >/dev/null 2>&1; then
    bk="$TARGET/.methodology-installed/backups/$TIMESTAMP/skills"
    do_or_show mkdir -p "$bk"
    do_or_show cp -a "$TARGET/skills/$name" "$bk/$name"
    warn "backed up your changed skills/$name → $bk/$name"
  fi
  do_or_show mkdir -p "$TARGET/skills/$name"
  do_or_show cp -r "$d." "$TARGET/skills/$name/"   # "$d." — copy the contents; "$d" into an existing dir nests it
done

say "Copying subagents…"
# only our own files in agents/; yours are not touched. A backup goes outside agents/ for the same reason as skills
do_or_show mkdir -p "$TARGET/agents"
for f in "$REPO_DIR"/agents/*.md; do
  [[ -f "$f" ]] || continue
  name=$(basename "$f")
  if [[ -f "$TARGET/agents/$name" ]] && ! cmp -s "$f" "$TARGET/agents/$name"; then
    bk="$TARGET/.methodology-installed/backups/$TIMESTAMP/agents"
    do_or_show mkdir -p "$bk"
    do_or_show cp -p "$TARGET/agents/$name" "$bk/$name"
    warn "backed up your changed agents/$name → $bk/$name"
  fi
  do_or_show cp "$f" "$TARGET/agents/$name"
done

say "Copying code pitfalls…"
do_or_show mkdir -p "$TARGET/code-pitfalls"
for f in "$REPO_DIR"/code-pitfalls/*.md; do
  [[ -f "$f" ]] || continue
  name=$(basename "$f")
  if [[ -f "$TARGET/code-pitfalls/$name" ]]; then
    warn "code-pitfalls/$name exists — kept yours (lessons are yours to grow)"
  else
    do_or_show cp "$f" "$TARGET/code-pitfalls/$name"
  fi
done
# what we gave, as given: --uninstall moves a lesson file or an agent only while it is still exactly that
if [[ $DRY_RUN -eq 0 ]]; then py3 "$REPO_DIR/lib/ccm_uninstall.py" record --repo "$REPO_DIR" --target "$TARGET" || warn "could not record the given files (uninstall will keep them all)"; fi

# ---- shared swarm files in the workspace (only what is missing; your files are never overwritten) ----
say "Swarm files in the workspace…"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "  DRY: would copy missing files of swarm-template/ into the workspace and <agents dir>/_example-agent/"
  echo "  DRY: would put CODING-STANDARD.md, PROJECT-WORK.md, DEV-METHODOLOGY.md, PO-INTERFACE.md, WEB-PLAYBOOK.md, DOC-SLOP.md into the workspace (yours kept, ours as .new)"
else
  WS=$(conf CCM_WORKSPACE); AG=$(conf CCM_AGENTS_DIR)
  added=0
  while IFS= read -r -d '' f; do
    rel=${f#"$REPO_DIR/swarm-template/"}
    [[ "$rel" == README.md ]] && continue
    case "$rel" in Agents/*) dst="$AG/${rel#Agents/}" ;; *) dst="$WS/$rel" ;; esac
    [[ -e "$dst" ]] && continue
    mkdir -p "$(dirname "$dst")" && cp "$f" "$dst" && added=$((added + 1))
  done < <(find "$REPO_DIR/swarm-template" -type f -print0)
  ok "workspace $WS: $added file(s) added from swarm-template (existing ones kept)"
  # the documents every agent follows (CODING-STANDARD, PROJECT-WORK, DEV-METHODOLOGY, PO-INTERFACE, WEB-PLAYBOOK, DOC-SLOP): links rewritten
  # to the workspace; an edited one is kept and the new version goes next to it as .new (+ .changes), like CLAUDE.md
  while IFS= read -r l; do
    case "$l" in "  "*"is yours"*) warn "${l#  }" ;; "  "*) say "${l#  }" ;; *) ok "$l" ;; esac
  done < <(py3 "$REPO_DIR/lib/ws_docs.py" install "$REPO_DIR" "$WS" "$STAMP_DIR" || echo "  ws_docs.py failed - workspace documents not updated")
fi

# Memory = the folder Claude Code's own auto memory loads MEMORY.md from and writes to. Without autoMemoryDirectory in
# settings it uses ~/.claude/projects/<cwd>/memory/, and our memory-template, memory-write-gate and curation would sit on
# a folder Claude never reads. So: a folder the person already set wins; otherwise <install dir>/memory, written into
# settings.json below. Every mechanism finds it through lib/ccm_conf.py (CCM_MEMORY_DIR).
# Python compares (memory_dir_set): on Windows its path is C:/x/.claude\memory, which a string compare here took for
# "the person's own folder" - and autoMemoryDirectory was never written
read -r MEM_SET MEMDIR < <(py3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import ccm_conf
d, own = ccm_conf.memory_dir_set(sys.argv[2]); print(int(own), d)' "$REPO_DIR/lib" "$TARGET")
say "Copying memory template into ${MEMDIR}…"
do_or_show mkdir -p "$MEMDIR"
if [[ ! -f "$MEMDIR/MEMORY.md" ]]; then
  do_or_show cp -r "$REPO_DIR/memory-template/"* "$MEMDIR/"
  ok "memory initialized from template"
else
  warn "$MEMDIR/MEMORY.md already exists — not overwritten. See $REPO_DIR/memory-template/ for reference."
fi
[[ $MEM_SET -eq 1 ]] && ok "memory folder: $MEMDIR (your autoMemoryDirectory, kept)"
# memory Claude's built-in auto memory already wrote elsewhere before this install: shown, never moved
while IFS= read -r d; do
  warn "Claude's built-in memory has files in $d (written before autoMemoryDirectory pointed to $MEMDIR) — move what you want to keep into $MEMDIR and add a line to its MEMORY.md"
done < <(for d in "$HOME"/.claude/projects/*/memory; do
           [[ -d "$d" && "$(cd "$d" && pwd -P)" != "$(cd "$MEMDIR" 2>/dev/null && pwd -P)" ]] && compgen -G "$d/*.md" >/dev/null && echo "$d"
         done | head -5)

# ---- generate settings.json ---------------------------------------------
say "Generating settings.json…"
SETTINGS="$TARGET/settings.json"
backup_if_exists "$SETTINGS"
# Re-running (an update) MERGES into an existing settings.json: the user's permissions, env,
# model and their own hooks stay; only the hook entries that point into $TARGET/hooks/ are replaced.

# Substitute the install target into the template
if [[ $DRY_RUN -eq 0 ]]; then
  # JSON-safe substitution: a path containing " \ | & would break a plain sed replacement
  # --project with the workspace outside the project: Claude Code asks before every edit outside the folder it runs in,
  # so the workspace goes into permissions.additionalDirectories (the agents write their journal and inboxes there)
  EXTRA_DIR=""
  if [[ "$SCOPE" == "project" ]]; then
    EXTRA_DIR=$(conf CCM_WORKSPACE)
    case "$EXTRA_DIR/" in "$PROJECT_DIR/"*) EXTRA_DIR="" ;; esac
  fi
  py3 - "$REPO_DIR/settings.template.json" "$SETTINGS" "$TARGET" "$MEMDIR" "$MEM_SET" "$EXTRA_DIR" "$PY_CMD" "$ON_WINDOWS" "$HOOK_BASH" <<'PYSUB'
import json, re, sys
src, dst, target, memdir, mem_set, extra_dir, py_cmd, on_windows, hook_bash = sys.argv[1:]
# in commands the path sits inside shell double quotes → escape \ " $ ` for the shell first
sh = target.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`")
text = open(src).read()
text = text.replace("__CLAUDE_DIR_RAW__", json.dumps(target)[1:-1])
text = text.replace("__CLAUDE_DIR__", json.dumps(sh)[1:-1])
ours = json.loads(text)  # fail loudly if the template didn't render to valid JSON
# python3 is not a working Python here (Windows: the Microsoft Store stub): a hook that is a .py file runs through the
# Python install.sh chose - "<dir>/hooks/hook-safe.sh" python "<dir>/hooks/x.py". On Linux and macOS (python3) the
# commands stay as they are and the .py runs by its #! line.
if py_cmd != "python3":
    for groups in ours["hooks"].values():
        for g in groups:
            for h in g.get("hooks", []):
                m = re.match(r'(\s*(?:"[^"]*/hook-safe\.sh"\s+)?)("[^"]*\.py"(?:\s.*)?)$', h.get("command", ""))
                if m:
                    h["command"] = m.group(1) + py_cmd + " " + m.group(2)
if on_windows == "1":   # print() of "—" or "→" into a pipe: the Windows code page cannot encode it
    ours.setdefault("env", {})["PYTHONUTF8"] = "1"
    # a command that starts with a .sh runs through bash by name: whoever runs it (Claude Code, check-install, a test)
    # does not depend on how Windows starts a script by its #! line, and the command always has a space in it
    for groups in ours["hooks"].values():
        for g in groups:
            for h in g.get("hooks", []):
                h["command"] = re.sub(r'^(\s*)("[^"]*\.sh")', r"\1bash \2", h.get("command", ""))
elif hook_bash:   # /bin/bash < 4 here (stock macOS) and a newer bash exists: a .sh hook command starts through it
    qb = '"' + hook_bash.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`") + '"'
    for groups in ours["hooks"].values():
        for g in groups:
            for h in g.get("hooks", []):
                h["command"] = re.sub(r'^(\s*)("[^"]*\.sh")', lambda m: m.group(1) + qb + " " + m.group(2), h.get("command", ""))
try:
    have = json.load(open(dst))
    if not isinstance(have, dict):
        raise ValueError
except FileNotFoundError:
    have = {}
except ValueError:
    print(f"  ! {dst} is not valid JSON — replaced (the .bak copy has it)", file=sys.stderr)
    have = {}
mine = (target.rstrip("/") + "/hooks/", sh.rstrip("/") + "/hooks/")
merged = dict(have)
for k, v in ours.items():
    if k == "hooks":
        continue
    if k == "env" and isinstance(have.get("env"), dict):
        merged["env"] = {**have["env"], **v}      # our variables are refreshed, theirs stay
    else:
        merged.setdefault(k, v)                   # anything the user set wins
if mem_set != "1":   # the person's own autoMemoryDirectory (here or in settings.local.json) is never touched
    merged.setdefault("autoMemoryDirectory", memdir)
if extra_dir:        # added once; the person's own entries stay
    perms = merged.get("permissions") if isinstance(merged.get("permissions"), dict) else {}
    dirs = perms.get("additionalDirectories") if isinstance(perms.get("additionalDirectories"), list) else []
    if extra_dir not in dirs:
        dirs = dirs + [extra_dir]
    merged["permissions"] = {**perms, "additionalDirectories": dirs}
# an entry of ours = every <dir>/hooks/<file> its command names is a hook this repo ships (or an earlier install gave:
# given.sha256); a hook of the person's own in <dir>/hooks/ stays registered, also when wrapped in our hook-safe.sh
import os
names = set(os.listdir(os.path.join(os.path.dirname(os.path.abspath(src)), "hooks")))
try:
    names |= {l.split("\t", 1)[1].strip()[len("hooks/"):] for l in open(os.path.join(target, ".methodology-installed", "given.sha256"), encoding="utf-8")
              if "\thooks/" in l}
except OSError:
    pass
def ours_cmd(cmd):
    found = [f for m in mine for f in re.findall(re.escape(m) + r'([^"\'\s/]+)', cmd)]
    return bool(found) and all(f in names for f in found)
hooks = {}
for event, groups in (have.get("hooks") or {}).items():
    for g in groups:
        keep = [h for h in g.get("hooks", []) if not ours_cmd(h.get("command", ""))]
        if keep:
            hooks.setdefault(event, []).append({**g, "hooks": keep})
for event, groups in ours["hooks"].items():
    hooks.setdefault(event, []).extend(groups)
merged["hooks"] = hooks
tmp = dst + ".tmp"
with open(tmp, "w") as f:
    json.dump(merged, f, indent=2)
    f.write("\n")
json.load(open(tmp))
import os
os.replace(tmp, dst)
PYSUB
  ok "wrote $SETTINGS"
else
  echo "  DRY: would write $SETTINGS with __CLAUDE_DIR__=$TARGET"
fi

# ---- system packages (part system-packages) ----------------------------------
# poppler-utils (PDF extraction), lynx + pandoc (HTML to text/markdown), ffmpeg (video frames, voice) and, with the
# offsite backup, restic: only the missing ones, through apt-get as root. No apt-get (macOS, Windows): the line to run.
# Python packages (faster-whisper, yt-dlp for the phone bot) stay a pip install of your own choice.
echo
if part_on system-packages; then
  say "System packages (PDF/HTML extraction, video frames)…"
  PKGS=()
  for pair in pdftotext:poppler-utils lynx:lynx pandoc:pandoc ffmpeg:ffmpeg; do
    command -v "${pair%%:*}" >/dev/null 2>&1 || PKGS+=("${pair#*:}")
  done
  if part_on offsite-backup && ! command -v restic >/dev/null 2>&1; then PKGS+=(restic); fi
  if [[ ${#PKGS[@]} -eq 0 ]]; then
    ok "system packages: all there"; part_state system-packages on
  elif ! command -v apt-get >/dev/null 2>&1; then
    if [[ $ON_WINDOWS -eq 1 ]]; then why="Windows has no apt-get: winget or choco, or WSL"
    else why="no apt-get here; macOS: brew install $(printf '%s\n' ${PKGS[@]+"${PKGS[@]}"} | sed 's/^poppler-utils$/poppler/' | paste -sd' ' -)"; fi
    skipped "system packages (${PKGS[*]})" "$why"; part_state system-packages skipped "no apt-get"
  elif [[ $DRY_RUN -eq 1 || $TEST_INSTALL -eq 1 ]]; then
    tnote=""; [[ $DRY_RUN -eq 0 ]] && tnote=" (skipped for $TEST_WHY)"
    echo "  would run as root: apt-get update -qq && apt-get install -y ${PKGS[*]}$tnote"
    if [[ $DRY_RUN -eq 0 ]]; then skipped "system packages (${PKGS[*]})" "$TEST_WHY: nothing run as root"; part_state system-packages skipped "$TEST_WHY"; fi
  elif can_root "system packages"; then
    if as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq && as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${PKGS[@]+"${PKGS[@]}"}; then
      ok "system packages installed: ${PKGS[*]}"; part_state system-packages on
    else
      skipped "system packages (${PKGS[*]})" "apt-get failed (no network?); later: $(sudo_line apt-get install -y ${PKGS[@]+"${PKGS[@]}"})"
      part_state system-packages skipped "apt-get failed"
    fi
  else
    rnote=""; [[ " ${PKGS[*]} " == *" restic "* ]] && rnote=", restic for the offsite backup"
    need "a sudo password → $(sudo_line apt-get install -y ${PKGS[@]+"${PKGS[@]}"}) → PDF/HTML extraction, video frames$rnote"
    part_state system-packages waiting "root: apt-get install ${PKGS[*]}"
  fi
else part_state system-packages off; fi

# ---- scheduled jobs (cron) ---------------------------------------------------
# One marked block in the user's crontab, replaced on every run (no duplicates; other lines untouched).
CRON_BEGIN="# >>> claude-code-methodology ($TARGET)"
CRON_END="# <<< claude-code-methodology ($TARGET)"
q() { printf '%q' "$1"; }
# quota every minute, one run at a time: flock where there is one (none on macOS/Windows: the run is short, timeout 50 caps it)
QLOCK=""; command -v flock >/dev/null 2>&1 && QLOCK="flock -n $(q "$HOME/.claude/quota.lock")"
# its time cap: timeout; else gtimeout by full path (Homebrew is not in cron's PATH); else perl's alarm (a stock macOS)
if command -v timeout >/dev/null 2>&1; then QTMO="timeout 50"
elif command -v gtimeout >/dev/null 2>&1; then QTMO="$(q "$(command -v gtimeout)") 50"
elif command -v perl >/dev/null 2>&1; then QTMO="perl -e 'alarm shift; exec @ARGV' 50"
else QTMO=""; fi
# a .sh job runs through the newer bash where /bin/bash is 3.2 and one was found (HOOK_BASH above); else by its #! line
SH=""; [[ -n "$HOOK_BASH" ]] && SH="$(q "$HOOK_BASH") "
# Nothing that DELETES is scheduled unless asked: trash cleanup needs --enable-cleanup or a "y" here.
if [[ $CLEANUP -eq 0 && $YES -eq 0 ]]; then
  yn=$(ask "Delete trash items (older than CCM_TRASH_DAYS) and chat-backup copies (older than 365 days) automatically, daily? (y/N)" "N")
  [[ "$yn" =~ ^[Yy]$ ]] && CLEANUP=1
fi
# Nothing that spends the model quota is scheduled unless asked: --with-consolidation or a "y" here.
if [[ $WITH_CONSOLIDATION -eq 0 && $YES -eq 0 ]]; then
  yn=$(ask "Run the daily jobs that spend your model quota (memory consolidation, correction stats)? (y/N)" "N")
  [[ "$yn" =~ ^[Yy]$ ]] && WITH_CONSOLIDATION=1
fi
CRON_LINES="$CRON_BEGIN
*/10 * * * * $PY_CMD $(q "$TARGET/hooks/trash-guard.py") --measure >/dev/null 2>&1
55 * * * * $PY_CMD $(q "$TARGET/hooks/abbr-guard.py") --build-vocab >/dev/null 2>&1
* * * * * $PY_CMD $(q "$TARGET/scripts/remind.py") --fire >/dev/null 2>&1
*/15 * * * * $PY_CMD $(q "$TARGET/scripts/blockers.py") run >/dev/null 2>&1
*/15 * * * * $PY_CMD $(q "$TARGET/scripts/supervisor.py") >/dev/null 2>&1
* * * * * $QLOCK ${QTMO:+$QTMO }$PY_CMD $(q "$TARGET/scripts/quota_status.py") --json --out $(q "$HOME/.claude/quota-status.json") 2>>$(q "$HOME/.claude/quota.err")
7 * * * * $PY_CMD $(q "$TARGET/scripts/quota_log_line.py") >/dev/null 2>&1
15 * * * * $PY_CMD $(q "$TARGET/scripts/token_daily_report.py") --after 8 >/dev/null 2>&1
*/10 * * * * $SH$(q "$TARGET/scripts/mech_snapshot.sh") >/dev/null 2>&1
35 * * * * $PY_CMD $(q "$TARGET/scripts/stats_collect.py") >/dev/null 2>&1
40 * * * * $PY_CMD $(q "$TARGET/scripts/stats_adoption.py") >/dev/null 2>&1
45 * * * * $PY_CMD $(q "$TARGET/scripts/stats_orphan_docs.py") >/dev/null 2>&1
*/15 * * * * $PY_CMD $(q "$TARGET/scripts/stats_projects.py") >/dev/null 2>&1
35 12 * * 0 mkdir -p $(q "$HOME/.claude/logs") && $SH$(q "$TARGET/scripts/mistakes_review.sh") >> $(q "$HOME/.claude/logs/mistakes-review.log") 2>&1
@reboot sleep 300 && $SH$(q "$TARGET/scripts/mistakes_review_catchup.sh") >/dev/null 2>&1
52 12 * * * $PY_CMD $(q "$TARGET/scripts/library_check.py") >/dev/null 2>&1
50 12 * * * $SH$(q "$TARGET/scripts/swarm_tools_check.sh") >/dev/null 2>&1
@reboot sleep 120 && $SH$(q "$TARGET/scripts/git_empty_objects_check.sh") >/dev/null 2>&1
25 5 * * * $SH$(q "$TARGET/scripts/public_gate_selftest.sh") >/dev/null 2>&1
30 12 * * 0 $SH$(q "$TARGET/scripts/prune_watchman_state.sh") >/dev/null 2>&1
10 3 * * * mkdir -p $(q "$HOME/.claude/logs") && RETENTION_DAYS=$([[ $CLEANUP -eq 1 ]] && echo 365 || echo 0) $SH$(q "$TARGET/scripts/backup-chats.sh") >> $(q "$HOME/.claude/logs/chat-backup.log") 2>&1"
# the chat backup is a COPY (rsync with hard links): it deletes nothing unless cleanup is on, then day-folders > 365 days
[[ $WITH_CONSOLIDATION -eq 1 ]] && CRON_LINES="$CRON_LINES
20 * * * * $SH$(q "$TARGET/scripts/memory_consolidation.sh") >/dev/null 2>&1
20 * * * * $PY_CMD $(q "$TARGET/scripts/stats_corrections.py") --days 3 --after 6 >/dev/null 2>&1"
# the workspace's own repo only (its top level, not a repo it happens to sit in): a non-repo would log FAIL every night
if part_on git-snapshot; then
  WS_SNAP=$(conf CCM_WORKSPACE)
  top=$(git -C "$WS_SNAP" rev-parse --show-toplevel 2>/dev/null) || top=""
  if [[ -n "$top" && "$(cd "$top" 2>/dev/null && pwd -P)" == "$(cd "$WS_SNAP" 2>/dev/null && pwd -P)" ]]; then
    CRON_LINES="$CRON_LINES
0 4 * * * mkdir -p $(q "$HOME/.claude/logs") && LOG=$(q "$HOME/.claude/logs/git-snapshot.log") $SH$(q "$TARGET/scripts/daily-git-snapshot.sh") $(q "$WS_SNAP") >/dev/null 2>&1"
    part_state git-snapshot on
  else
    skipped "git-snapshot (a nightly commit of the workspace)" "$WS_SNAP is not a git repo of its own: git init there, then run ./install.sh again"
    part_state git-snapshot skipped "the workspace is not a git repo"
  fi
else part_state git-snapshot off; fi
# the reader add-on is started after a reboot from here (no root, no service manager needed); install.sh starts it now too
part_on reader && CRON_LINES="$CRON_LINES
@reboot sleep 30 && mkdir -p $(q "$HOME/.claude/logs") && $PY_CMD $(q "$TARGET/addons/reader/reader-server.py") >> $(q "$HOME/.claude/logs/reader.log") 2>&1"
# session hygiene rewrites chat files: only from 04:00 (after the 03:10 chat backup), retried hourly by catchup-run while
# that backup is not fresh (rc 75); it touches only sessions the backup holds exactly as they are now
part_on session-hygiene && CRON_LINES="$CRON_LINES
7 * * * * $SH$(q "$TARGET/bin/catchup-run") session_hygiene daily --after 4 -- $PY_CMD $(q "$TARGET/addons/session-hygiene/session-hygiene.py")"
[[ $CLEANUP -eq 1 ]] && CRON_LINES="$CRON_LINES
35 4 * * * $PY_CMD $(q "$TARGET/hooks/trash-guard.py") --clean >/dev/null 2>&1"
CRON_LINES="$CRON_LINES
$CRON_END"
echo
if [[ $CLEANUP -eq 1 ]]; then say "Scheduled jobs: supervisor, quota, reports, stats, journal checks, reminders, blockers, trash size, chat backup + cleanup (on: trash, chat copies > 365 days)"
else say "Scheduled jobs: supervisor, quota, reports, stats, journal checks, reminders, blockers, trash size, chat backup — a copy, nothing deleted (cleanup off: --enable-cleanup)"; fi
[[ $WITH_CONSOLIDATION -eq 1 ]] || echo "  (the jobs that spend your model quota are off: --with-consolidation turns them on)"
CRON_WHY=""; [[ $NO_CRON -eq 1 ]] && CRON_WHY="--no-cron"
if [[ $TEST_INSTALL -eq 1 && $STANDIN_CRON -eq 0 ]]; then   # a test install must not schedule jobs
  [[ $NO_CRON -eq 1 || $DRY_RUN -eq 1 ]] || warn "$TEST_WHY — crontab left alone (a test install must not schedule jobs)"
  NO_CRON=1; [[ -n "$CRON_WHY" ]] || CRON_WHY="$TEST_WHY"
fi
BG_WHY="$CRON_WHY"; [[ -n "$BG_WHY" ]] || BG_WHY="$TEST_WHY"   # why nothing is started in the background
# --schedule-windows: the same block as Task Scheduler tasks (Windows has no crontab). A temp install dir or --no-cron
# registers nothing (a test install must not schedule jobs) - except under tests with a stand-in schtasks (CCM_SCHTASKS).
win_sched() {   # win_sched plan|apply
  printf '%s\n' "$CRON_LINES" | py3 "$REPO_DIR/lib/win_schedule.py" "$1" --target "$TARGET" \
    --bash "$(cygpath -w "$(command -v bash)" 2>/dev/null || command -v bash)" --env "$SHIM/env.sh" --home "$HOME"
}
if [[ $DRY_RUN -eq 1 ]]; then   # every line, also where nothing would be written
  if [[ $NO_CRON -eq 1 ]]; then printf '  DRY: crontab (would add; skipped for %s):\n%s\n' "$CRON_WHY" "$CRON_LINES"
  else printf '  DRY: would put into crontab:\n%s\n' "$CRON_LINES"; fi
elif [[ $NO_CRON -eq 1 ]]; then
  say "crontab not touched ($CRON_WHY)"
elif have_crontab; then
  { crontab_ -l 2>/dev/null | awk -v b="$CRON_BEGIN" -v e="$CRON_END" '$0==b{skip=1;next} $0==e{skip=0;next} !skip'
    printf '%s\n' "$CRON_LINES"; } | crontab_ - && ok "crontab updated ($(crontab_ -l | grep -cF "$TARGET") lines)"
else
  warn "no crontab on this machine — these scheduled jobs will not run until you add them to your scheduler by hand:"
  printf '%s\n' "$CRON_LINES" >&2
  if [[ $ON_WINDOWS -eq 1 && $SCHEDULE_WIN -eq 0 ]]; then
    warn "Windows: Task Scheduler can run them - re-run with --schedule-windows and they are registered as ccm-* tasks:"
    win_sched plan >&2 || true
  fi
fi
if [[ $SCHEDULE_WIN -eq 1 ]]; then
  if [[ $ON_WINDOWS -eq 0 ]]; then warn "--schedule-windows: this is not Windows (Git Bash) - the crontab above runs the jobs"
  elif [[ $DRY_RUN -eq 1 ]]; then win_sched plan || true
  elif [[ $NO_CRON -eq 1 && ! ( "${CCM_TEST:-}" == 1 && -n "${CCM_SCHTASKS:-}" ) ]]; then
    warn "--schedule-windows: nothing registered (--no-cron or a temp install dir); the commands would be:"; win_sched plan >&2 || true
  elif win_sched apply; then ok "Task Scheduler: scheduled jobs registered as ccm-* tasks (schtasks /Query /TN ccm-remind to look; remove: ./install.sh --schedule-windows --uninstall)"
  else warn "Task Scheduler: some jobs were not registered (above) - the rest stand"; fi
fi

# ---- the parts (each on unless --without-<part>) ------------------------------
# An add-on is copied to <dir>/addons/<name>/ (mobile-bot: <dir>/mobile-bot/) and its supervisor entries are merged into
# the registry by name (missing ones added, existing ones never touched). What a part needs from the person (a token,
# keys, a sudo password) or what this machine lacks is collected for the end; nothing here waits for an answer it
# cannot get. A part that needs root runs only as root, through sudo that needs no password, or after the one sudo
# prompt on a terminal (can_root above).
REGISTRY="$(conf CCM_SUPERVISOR_DIR 2>/dev/null || echo "$HOME/.claude/supervisor")/checks.json"
SETUP_DRY=(); [[ $DRY_RUN -eq 1 ]] && SETUP_DRY=(--dry-run)
ADDONS_DONE=()
SEC=$(conf CCM_SECRETS_DIR 2>/dev/null || echo "$HOME/.config/claude-secrets")

copy_addon() {  # copy_addon <name> <dest dir>
  do_or_show mkdir -p "$2"
  do_or_show cp -r "$REPO_DIR/addons/$1/." "$2/"   # "/." copies dotfiles too (.env.template)
  ADDONS_DONE+=("$1")
}
merge_checks() {  # merge_checks <name> — supervisor-checks.json of the add-on into the registry, by "name"; existing entries stay
  local src="$REPO_DIR/addons/$1/supervisor-checks.json"
  [[ -f "$src" ]] || return 0
  if [[ $DRY_RUN -eq 1 ]]; then echo "  DRY: would merge the supervisor checks of $1 into $REGISTRY"; return 0; fi
  py3 - "$src" "$REGISTRY" "$1" <<'PYMERGE' || warn "could not merge the supervisor checks of $1 into $REGISTRY"
import json, os, sys
src, dst, name = sys.argv[1:]
new = json.load(open(src, encoding="utf-8")).get("checks", [])
try:
    reg = json.load(open(dst, encoding="utf-8"))
except FileNotFoundError:
    reg = {"checks": []}
have = {c.get("name") for c in reg.get("checks", [])}
added = [c for c in new if c.get("name") not in have]
reg.setdefault("checks", []).extend(added)
if added:
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(reg, f, indent=2, ensure_ascii=False); f.write("\n")
    os.replace(tmp, dst)
print(f"  supervisor: {name}: {len(added)} check(s) added, {len(new) - len(added)} already there")
PYMERGE
}
# root_part <part> <what it switches on> <script> <args...>: run the setup as root, or note the exact sudo line for the
# end. RP_RC: 0 ran fine · 1 it failed · 2 waits for root · 3 not run (a dry run or a test install). Always returns 0.
RP_RC=0
root_part() {
  local part="$1" what="$2"; shift 2
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  would run as root: $(qcmd bash "$@")"; bash "$@" --dry-run || warn "dry run of $(basename "$1") failed — see above"; RP_RC=3
  elif [[ $TEST_INSTALL -eq 1 ]]; then
    echo "  would run as root: $(qcmd bash "$@") (skipped for $TEST_WHY)"; skipped "$part ($what)" "$TEST_WHY: nothing run as root"; RP_RC=3
  elif can_root "$part"; then
    if as_root bash "$@"; then RP_RC=0
    else warn "$(basename "$1") failed — see above"; skipped "$part ($what)" "its setup failed (above); again: $(sudo_line bash "$@")"; RP_RC=1; fi
  else need "a sudo password → $(sudo_line bash "$@") → $what"; RP_RC=2; fi
  return 0
}
rp_state() {  # rp_state <part>: the part's state from RP_RC
  case $RP_RC in 0) part_state "$1" on ;; 1) part_state "$1" skipped "its setup failed" ;; 2) part_state "$1" waiting "root (the sudo line above)" ;;
    *) [[ $DRY_RUN -eq 1 ]] || part_state "$1" skipped "$TEST_WHY" ;; esac
}
# KEY=value present and not empty in an env file (the value is never printed)
env_has() { [[ -f "$1" ]] && py3 - "$1" "${@:2}" <<'PYHAS'
import sys
keys, have = sys.argv[2:], {}
for l in open(sys.argv[1], encoding="utf-8", errors="replace"):
    if "=" in l and not l.lstrip().startswith("#"):
        k, v = l.split("=", 1)
        have[k.strip()] = v.strip().strip("\"'")
sys.exit(0 if all(have.get(k) for k in keys) else 1)
PYHAS
}

if part_on mobile-bot; then
  echo; say "mobile-bot (Telegram bridge to Claude Code)…"
  copy_addon mobile-bot "$TARGET/mobile-bot"
  # its supervisor checks only where the bot can run (Linux: runuser, systemd); elsewhere the gate check is red forever
  [[ $ON_LINUX -eq 1 ]] && merge_checks mobile-bot
  MENV="$SEC/mobile-bot.env"
  # the secrets file: from the template, mode 600, only when it is not there (never overwritten, a value never printed)
  if [[ ! -f "$MENV" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then echo "  DRY: would create $MENV from .env.template (mode 600)"
    else mkdir -p "$SEC" && chmod 700 "$SEC" && ( umask 077; cp "$REPO_DIR/addons/mobile-bot/.env.template" "$MENV" ) && chmod 600 "$MENV"; fi
  fi
  if ! env_has "$MENV" TELEGRAM_BOT_TOKEN ALLOWED_TG_USERS && [[ $DRY_RUN -eq 0 ]]; then
    t="${TELEGRAM_BOT_TOKEN:-}"; u="${ALLOWED_TG_USERS:-}"
    have_t=0; env_has "$MENV" TELEGRAM_BOT_TOKEN && have_t=1
    have_u=0; env_has "$MENV" ALLOWED_TG_USERS && have_u=1
    # only what the file still lacks is asked; no stdin (an agent runs this) = later, not an abort under set -e
    if [[ $YES -eq 0 && -z "$t" && $have_t -eq 0 ]]; then
      say "The phone bot needs a Telegram bot token (from @BotFather) and your Telegram user id: Enter = later"
      read -r -s -p "  Telegram bot token: " t || t=""; echo
    fi
    # a token is <digits>:<letters, digits, _ or ->, an id a number (several: comma-separated); anything else (a stray
    # "n" from a script that answers an older list of questions) is not written: the part waits as before
    if [[ -n "$t" && ! "$t" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then warn "that is not a bot token (digits:letters) - not saved, the bot waits"; t=""; fi
    if [[ $YES -eq 0 && -z "$u" && $have_u -eq 0 ]] && [[ -n "$t" || $have_t -eq 1 ]]; then
      read -r -p "  Your Telegram user id (a number, from @userinfobot): " u || u=""
    fi
    if [[ -n "$u" && ! "$u" =~ ^[0-9]+(,[0-9]+)*$ ]]; then warn "that is not a Telegram user id (a number) - not saved, the bot waits"; u=""; fi
    if [[ -n "$t$u" ]]; then
      MB_TOKEN="$t" MB_USERS="$u" py3 - "$MENV" <<'PYSET' && ok "written to $MENV (mode 600)"
import os, sys
p, set_ = sys.argv[1], {"TELEGRAM_BOT_TOKEN": os.environ["MB_TOKEN"], "ALLOWED_TG_USERS": os.environ["MB_USERS"]}
lines = open(p, encoding="utf-8").read().split("\n")
for k, v in set_.items():
    if not v:
        continue
    for i, l in enumerate(lines):
        if l.split("=", 1)[0].strip() == k and not l.lstrip().startswith("#"):
            lines[i] = f"{k}={v}"; break
    else:
        lines.append(f"{k}={v}")
tmp = p + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write("\n".join(lines))
os.replace(tmp, p)
PYSET
    fi
    unset t u
  fi
  MB_READY=0; env_has "$MENV" TELEGRAM_BOT_TOKEN ALLOWED_TG_USERS && MB_READY=1
  MB_ARGS=(); [[ $MB_READY -eq 1 ]] || MB_ARGS=(--no-start)   # no token yet: the unit is installed, not started
  RP_RC=3
  if [[ $ON_LINUX -eq 0 ]]; then
    skipped "mobile-bot service" "a systemd service on Linux only; run the bot by hand: see $TARGET/mobile-bot/README.md"; svc=skip
  elif [[ $DRY_RUN -eq 0 ]] && ! has_systemd; then
    skipped "mobile-bot service" "no systemd here (a container?); run the bot by hand: see $TARGET/mobile-bot/README.md"; svc=skip
  else root_part mobile-bot "the phone bot as a service, also after a reboot" "$MB_DIR/setup-mobile-bot.sh" ${MB_ARGS[@]+"${MB_ARGS[@]}"}; svc=run; fi
  if [[ $MB_READY -eq 0 ]]; then
    after=""; [[ $svc == run && $RP_RC -eq 0 ]] && after="; then: $(sudo_line systemctl enable --now ccm-mobile-bot.service)"
    need "a Telegram bot token (@BotFather) and your Telegram user id (@userinfobot) → $MENV (TELEGRAM_BOT_TOKEN, ALLOWED_TG_USERS) → the phone bot: talk to your agents, get their reminders$after"
    part_state mobile-bot waiting "a Telegram bot token and your user id in $MENV"
  elif [[ $svc == skip ]]; then part_state mobile-bot skipped "no systemd service here"
  else rp_state mobile-bot; fi
  echo "  details: $TARGET/mobile-bot/README.md (/setpin, optional --with-swarm for letters to agents)"
else part_state mobile-bot off; fi

if part_on offsite-backup; then
  echo; say "offsite-backup (encrypted restic backup to S3-compatible storage)…"
  copy_addon offsite-backup "$TARGET/addons/offsite-backup"
  OB_SETUP="$TARGET/addons/offsite-backup/setup-offsite-backup.sh"
  # its settings from this install (the add-on reads them from the environment first; a dry run has no installed lib/)
  OB=(env CCM_CLAUDE_DIR="$TARGET" CCM_SECRETS_DIR="$SEC" bash "$AD_DIR/offsite-backup/setup-offsite-backup.sh" ${SETUP_DRY[@]+"${SETUP_DRY[@]}"} --dest "$TARGET/scripts/backup")
  OB_KEYS=0; [[ -s "$SEC/restic.env" ]] && OB_KEYS=1
  # scheduled only with your keys there (a backup with none would fail every hour), never by a test install: the
  # add-on writes the real crontab itself
  [[ $OB_KEYS -eq 1 && $NO_CRON -eq 0 && $TEST_INSTALL -eq 0 ]] && have_crontab || OB+=(--no-cron)
  obrc=0; "${OB[@]}" || obrc=$?
  merge_checks offsite-backup
  ob_state=on
  if [[ $obrc -eq 3 ]]; then
    ob_state=waiting
    if command -v apt-get >/dev/null 2>&1 && part_on system-packages; then :   # restic is in the system packages line
    else skipped "offsite-backup schedule" "restic is not installed (macOS: brew install restic); then: bash $OB_SETUP"; fi
  elif [[ $obrc -ne 0 ]]; then
    skipped "offsite-backup" "its setup stopped (rc $obrc, above); again: bash $OB_SETUP"; ob_state=skipped
  fi
  if [[ $OB_KEYS -eq 0 ]]; then
    need "a storage account (B2, R2 or any S3) and its keys → $SEC/restic.env (from restic.env.template next to it; docs/accounts.md) → the hourly encrypted offsite backup; then: bash $OB_SETUP"
    part_state offsite-backup waiting "storage keys in $SEC/restic.env"
  elif [[ $ob_state == waiting ]]; then part_state offsite-backup waiting "restic"
  elif [[ $ob_state == skipped ]]; then part_state offsite-backup skipped "its setup stopped"
  elif [[ $NO_CRON -eq 1 || $TEST_INSTALL -eq 1 ]]; then skipped "offsite-backup schedule" "not scheduled ($BG_WHY)"; part_state offsite-backup skipped "not scheduled ($BG_WHY)"
  elif ! have_crontab; then skipped "offsite-backup schedule" "no crontab here: run $TARGET/scripts/backup/backup-restic.sh from your own scheduler"; part_state offsite-backup skipped "no crontab"
  else part_state offsite-backup on; fi
else part_state offsite-backup off; fi

if part_on agent-browser; then
  echo; say "agent-browser (a headless browser the agents drive)…"
  copy_addon agent-browser "$TARGET/addons/agent-browser"
  merge_checks agent-browser
  IE="$AD_DIR/agent-browser/install-engine.sh"; IE_T="$TARGET/addons/agent-browser/install-engine.sh"
  if [[ $DRY_RUN -eq 1 ]]; then bash "$IE" --dry-run || true
  elif [[ $ON_WINDOWS -eq 1 ]]; then
    skipped "agent-browser engine" "no build for Windows; in WSL it works"; part_state agent-browser skipped "no engine build for Windows"
  elif [[ $TEST_INSTALL -eq 1 ]]; then
    echo "  would fetch the engine with npm (skipped for $TEST_WHY: no downloads)"
    skipped "agent-browser engine" "$TEST_WHY: no downloads"; part_state agent-browser skipped "$TEST_WHY"
  elif ! command -v npm >/dev/null 2>&1; then
    skipped "agent-browser engine" "no npm here (install Node.js); then: bash $IE_T"; part_state agent-browser skipped "no npm"
  elif bash "$IE"; then part_state agent-browser on
  else skipped "agent-browser engine" "the download failed (no network?); again: bash $IE_T"; part_state agent-browser skipped "the engine download failed"; fi
  echo "  optional, root: sudo bash $TARGET/addons/agent-browser/setup-agent-browser.sh --link --browser-service   (br in /usr/local/bin, a headless Chrome as a service; skip it if you run Chrome with remote debugging yourself and set CCM_BR_CDP)"
else part_state agent-browser off; fi

if part_on net-change; then
  echo; say "net-change (network changes with an automatic roll-back)…"
  copy_addon net-change "$TARGET/addons/net-change"
  # its supervisor check calls systemctl: only where net-change can run at all
  [[ $ON_LINUX -eq 1 ]] && { [[ $DRY_RUN -eq 1 ]] || has_systemd; } && merge_checks net-change
  if [[ $ON_LINUX -eq 0 ]]; then skipped "net-change" "Linux with systemd only (the roll-back is a systemd timer)"; part_state net-change skipped "not Linux"
  elif [[ $DRY_RUN -eq 0 ]] && ! has_systemd; then skipped "net-change" "no systemd here (the roll-back is a systemd timer)"; part_state net-change skipped "no systemd"
  else root_part net-change "net-change in /usr/local/bin" "$AD_DIR/net-change/setup-net-change.sh"; rp_state net-change; fi
else part_state net-change off; fi

if part_on dashboard; then
  echo; say "dashboard (read-only status page of the agents, 127.0.0.1:8765)…"
  copy_addon dashboard "$TARGET/addons/dashboard"
  # a systemd --user unit + linger, so the page outlives this shell and a reboot; no systemd -> how to start it by hand
  DB=(bash "$AD_DIR/dashboard/setup-dashboard.sh" ${SETUP_DRY[@]+"${SETUP_DRY[@]}"} --python "$PY_CMD")
  DB_HAND="$PY_CMD $TARGET/addons/dashboard/dashboard.py &"
  # under tests both stand-ins, never one: a real loginctl would turn linger on for whoever runs the test
  if [[ $DRY_RUN -eq 0 ]] && [[ $NO_CRON -eq 1 || $TEST_INSTALL -eq 1 ]] && [[ ! ( "${CCM_TEST:-}" == 1 && -n "${CCM_SYSTEMCTL:-}" && -n "${CCM_LOGINCTL:-}" ) ]]; then
    warn "dashboard not started ($BG_WHY: nothing runs in the background). Start it: $DB_HAND  - as a service: bash $TARGET/addons/dashboard/setup-dashboard.sh"
    skipped "dashboard service" "not started ($BG_WHY: nothing runs in the background)"; part_state dashboard skipped "not started ($BG_WHY)"
  else
    dbrc=0; dout=$("${DB[@]}" 2>&1) || dbrc=$?
    printf '%s\n' "$dout"
    [[ $DRY_RUN -eq 1 && ( $NO_CRON -eq 1 || $TEST_INSTALL -eq 1 ) ]] && echo "  (the dashboard service would be set up; skipped for $BG_WHY)"
    if [[ $DRY_RUN -eq 1 ]]; then :
    elif [[ $dbrc -ne 0 ]]; then skipped "dashboard service" "its setup failed (above); start it by hand: $DB_HAND"; part_state dashboard skipped "setup failed"
    elif grep -q -e "no systemd on this machine" -e "user manager is not reachable" <<<"$dout"; then
      skipped "dashboard service" "no systemd user manager here; start it by hand: $DB_HAND"; part_state dashboard skipped "no systemd user manager"
    else part_state dashboard on; fi
    grep -q "Run once: sudo loginctl enable-linger" <<<"$dout" && need "a sudo password → sudo loginctl enable-linger $(id -un) → the dashboard keeps running after you log out and after a reboot"
  fi
else part_state dashboard off; fi

if part_on reader; then
  echo; say "reader (documents of the workspace in the browser, 127.0.0.1:8001)…"
  copy_addon reader "$TARGET/addons/reader"
  merge_checks reader
  RD=("${PY[@]}" "$AD_DIR/reader/reader-server.py")
  if [[ $DRY_RUN -eq 1 ]]; then
    bgnote=""; [[ $NO_CRON -eq 1 || $TEST_INSTALL -eq 1 ]] && bgnote="  (would start; skipped for $BG_WHY)"
    echo "  DRY: would start: ${RD[*]} >> $HOME/.claude/logs/reader.log 2>&1 &$bgnote"
  elif [[ $NO_CRON -eq 1 || $TEST_INSTALL -eq 1 ]]; then
    warn "reader not started ($BG_WHY: nothing runs in the background). Start it: ${RD[*]} &"
    skipped "reader" "not started ($BG_WHY: nothing runs in the background)"; part_state reader skipped "not started ($BG_WHY)"
  elif py3 "$AD_DIR/reader/reader-check.py" >/dev/null 2>&1; then ok "reader already answers — left as it is"; part_state reader on
  else
    mkdir -p "$HOME/.claude/logs"
    if command -v setsid >/dev/null 2>&1; then nohup setsid "${RD[@]}" >> "$HOME/.claude/logs/reader.log" 2>&1 < /dev/null &
    else nohup "${RD[@]}" >> "$HOME/.claude/logs/reader.log" 2>&1 < /dev/null & disown; fi   # no setsid (macOS, Git Bash): it outlives this installer all the same
    if py3 "$AD_DIR/reader/reader-check.py" --wait 5 >/dev/null; then
      ok "reader started: $(py3 "$AD_DIR/reader/reader-check.py" | sed 's/^reader answers: //; s#/api/last$#/#')  (after a reboot: the crontab line)"
      part_state reader on
    else
      skipped "reader" "it did not start — see $HOME/.claude/logs/reader.log (port taken? set CCM_READER_PORT in methodology.conf)"
      part_state reader skipped "it did not start"
    fi
  fi
  say "  reader: this machine only by default. CCM_READER_BIND=0.0.0.0 opens it to the network with NO password — use a proxy that asks for one"
  say "  reader: a folder for documents agents leave for you to read = CCM_READER_SHARED in methodology.conf (empty = no such section)"
else part_state reader off; fi

if part_on session-hygiene; then
  echo; say "session-hygiene (trims old tool outputs from large inactive chats)…"
  copy_addon session-hygiene "$TARGET/addons/session-hygiene"
  merge_checks session-hygiene
  if [[ $NO_CRON -eq 1 ]]; then
    warn "session-hygiene: not scheduled ($BG_WHY). By hand: $PY_CMD $TARGET/addons/session-hygiene/session-hygiene.py --dry-run"
    skipped "session-hygiene" "not scheduled ($CRON_WHY)"; part_state session-hygiene skipped "not scheduled ($CRON_WHY)"
  else
    ok "session-hygiene: daily from 04:00 (crontab), log ~/.claude/cron-logs/session_hygiene.log; it waits for the nightly chat backup and never touches a session the backup does not hold as it is"
    part_state session-hygiene on
  fi
else part_state session-hygiene off; fi

if part_on git-guard; then
  echo; say "git guard (a git wrapper first in PATH)…"
  if [[ $ON_WINDOWS -eq 1 ]]; then skipped "git-guard" "Windows: ln -s copies there, so the wrapper cannot stand in for git"; part_state git-guard skipped "Windows"
  elif [[ $TEST_INSTALL -eq 1 ]] && ! is_temp "$HOME"; then
    skipped "git-guard" "$TEST_WHY with a real HOME: ~/.bashrc and ~/.local/bin left alone"; part_state git-guard skipped "$TEST_WHY"
  elif [[ $DRY_RUN -eq 1 ]]; then bash "$SCR_DIR/setup-git-guard.sh" --dry-run --rc-file "$HOME/.bashrc" || true
  elif bash "$SCR_DIR/setup-git-guard.sh" --rc-file "$HOME/.bashrc"; then part_state git-guard on
  else warn "git guard setup failed — see above"; skipped "git-guard" "its setup refused (above); again: bash $TARGET/scripts/setup-git-guard.sh --rc-file ~/.bashrc"; part_state git-guard skipped "its setup refused"; fi
else part_state git-guard off; fi

if part_on releaser; then
  echo; say "release queue (system user, state dir, root cron)…"
  if [[ $ON_LINUX -eq 0 ]]; then skipped "releaser" "Linux only (a system user, /etc/cron.d)"; part_state releaser skipped "not Linux"
  else
    RL=("$SCR_DIR/setup-releaser.sh" --cron); [[ $(id -u) -eq 0 && $DRY_RUN -eq 0 ]] || RL+=(--owner "$(id -un)")
    root_part releaser "the release queue: a system user merges into master after the gates" "${RL[@]}"; rp_state releaser
  fi
else part_state releaser off; fi

# the parts and their state, for check-install.py (a part waiting for a key is installed, not missing)
if [[ $DRY_RUN -eq 0 ]]; then
  mkdir -p "$STAMP_DIR"
  { echo "# written by install.sh: <part> <TAB> on|waiting|skipped|off <TAB> what it waits for / why"
    for l in ${PART_LINES[@]+"${PART_LINES[@]}"}; do printf '%s\n' "$l"; done; } > "$STAMP_DIR/parts"
fi

# ---- verify: run the installed tests against the installed copies -----------
# Quick by default (seconds): check-install item by item + one supervisor run, PASS = 0 problems + 0 broken.
# --verify-all: every installed test (~5 min; each runs in its own temp sandbox).
TESTS_FAILED=0
if [[ $VERIFY -eq 1 && $DRY_RUN -eq 0 ]]; then
  if [[ "$SCOPE" == "user" ]]; then CHECK=(--user); else CHECK=(--project "$PROJECT_DIR"); fi
  echo
  say "Checking the installation item by item…"
  if out=$(py3 "$REPO_DIR/check-install.py" "${CHECK[@]}" 2>&1); then ok "$(printf '%s\n' "$out" | grep -E 'ok, .* missing' | tail -1)"
  else TESTS_FAILED=$((TESTS_FAILED + 1)); printf '%s\n' "$out" | grep -E '^MISS|missing or broken' | head -12 >&2; fi
  if [[ -f "$TARGET/scripts/supervisor.py" ]]; then
    say "One supervisor run on the fresh install…"
    py3 "$TARGET/scripts/supervisor.py" >/dev/null 2>&1
    sv=$(py3 -c 'import json,os,sys
p=os.path.join(os.path.expanduser("~"),".claude","supervisor","summary.json")
try: d=json.load(open(p))
except Exception as e: print("no summary:", type(e).__name__); sys.exit(1)
pr,br=d.get("problems",[]),d.get("broken_checks",[])
print(f"supervisor: {len(pr)} problems, {len(br)} broken" + ("" if not pr+br else " - " + "; ".join(pr+br)))
sys.exit(1 if pr or br else 0)' 2>&1) && ok "$sv" || { TESTS_FAILED=$((TESTS_FAILED + 1)); warn "$sv"; }
  fi
fi
if [[ $VERIFY -eq 1 && $VERIFY_ALL -eq 1 && $DRY_RUN -eq 0 ]] && compgen -G "$TARGET/tests/*-test.*" >/dev/null; then
  echo
  say "Checking the installed mechanisms (each test runs in a temp sandbox)…"
  for t in "$TARGET"/tests/*-test.*; do
    case "$t" in *.py) runner=py3 ;; *.sh) runner=bash ;; *) continue ;; esac
    if out=$(CCM_REPO_DIR="$REPO_DIR" "$runner" "$t" 2>&1); then   # a test that needs the repo's docs/ finds the clone here
      ok "$(printf '%s\n' "$out" | tail -1)"
    else
      TESTS_FAILED=$((TESTS_FAILED + 1))
      warn "$(basename "$t") FAILED:"; printf '%s\n' "$out" | tail -8 >&2
    fi
  done
fi

if [[ $VERIFY -eq 1 && $VERIFY_ALL -eq 1 && $DRY_RUN -eq 0 ]]; then
  # add-on tests: addons/<name>/tests/*-test.*  and  mobile-bot/tests/test_*.py (each runs from its own folder, in a temp sandbox)
  ADDON_TESTS=()
  for t in "$TARGET"/addons/*/tests/*-test.* "$TARGET"/mobile-bot/tests/test_*.py; do [[ -f "$t" ]] && ADDON_TESTS+=("$t"); done
  if [[ ${#ADDON_TESTS[@]} -gt 0 ]]; then
    echo
    say "Checking the installed add-ons…"
    for t in ${ADDON_TESTS[@]+"${ADDON_TESTS[@]}"}; do
      case "$t" in *.py) runner=py3 ;; *.sh) runner=bash ;; *) continue ;; esac
      if out=$(cd "$(dirname "$t")/.." && "$runner" "$t" 2>&1); then
        ok "$(basename "$(dirname "$(dirname "$t")")"): $(printf '%s\n' "$out" | tail -1)"
      else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        warn "$t FAILED:"; printf '%s\n' "$out" | tail -8 >&2
      fi
    done
  fi
fi

# what was installed, from where: /update reads it to say what is new and to install the same way again
if [[ $DRY_RUN -eq 0 ]]; then
  mkdir -p "$STAMP_DIR"
  { echo "repo=$REPO_DIR"; echo "commit=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "scope=$SCOPE"; [[ "$SCOPE" == "project" ]] && echo "project=$PROJECT_DIR"; echo "date=$(date -u +%Y-%m-%dT%H:%MZ)"; } > "$STAMP_DIR/source"
fi

# ---- done ---------------------------------------------------------------
echo
if [[ $DRY_RUN -eq 1 ]]; then
  ok "Dry run complete: nothing was changed."
elif [[ $TESTS_FAILED -gt 0 ]]; then
  warn "Installed, but $TESTS_FAILED check(s) failed — see above. The failing mechanism may not work on this machine."
else
  ok "Install complete."
fi
[[ -z "$DEPS_MISSING" ]] || warn "Missing system commands: $(printf '%s\n' "$DEPS_MISSING" | sed -n 's/^missing: \([^ ]*\) .*/\1/p' | paste -sd' ' -) — see \"missing:\" at the top"
[[ $VERIFY_ALL -eq 1 ]] || echo "  (quick check done; every mechanism's own test: ./install.sh --verify-all … — about 5 min)"
if [[ $DRY_RUN -eq 0 ]]; then
  WS_END=$(conf CCM_WORKSPACE)
  echo; say "Workspace (agent folders, mistakes journal, shared documents): $WS_END"
  if [[ "$SCOPE" == "project" ]]; then
    case "$WS_END/" in "$PROJECT_DIR/"*) echo "  (inside your project: these files show up in its git status)" ;;
      *) echo "  (outside $PROJECT_DIR, so none of it shows up in your project's git)" ;; esac
  fi
fi
# what only the person can give, and what this machine cannot run: the two lists, last, so they do not scroll away
if [[ ${#NEEDED[@]} -gt 0 ]]; then
  echo; say "Still needed from you (what to give → where it goes → what it switches on):"
  for l in ${NEEDED[@]+"${NEEDED[@]}"}; do echo "  - $l"; done
fi
if [[ ${#SKIPPED[@]} -gt 0 ]]; then
  echo; say "Skipped on this machine:"
  for l in ${SKIPPED[@]+"${SKIPPED[@]}"}; do echo "  - $l"; done
fi
off=""; for p in $PARTS; do part_on "$p" || case " $NEW_PARTS $DEFAULT_OFF " in *" $p "*) ;; *) off="$off $p" ;; esac; done
[[ -z "$off" ]] || echo "  (left out on request:$off)"
laterp=""; for p in $DEFAULT_OFF; do part_on "$p" || laterp="$laterp --with-$p"; done
[[ -z "$laterp" ]] || echo "  (the nightly workspace commit and the release queue come with your first project: scripts/new_project.sh turns them on; now: ./install.sh$laterp)"
if [[ -n "$NEW_PARTS" ]]; then
  echo; say "Not added (new in this version, or not on your last install); each one only if you want it: ./install.sh --with-<part>"
  for p in $NEW_PARTS; do echo "  - $p"; done
fi
echo
echo "Next steps:"
echo "  1) Start a new Claude Code session (existing sessions won't pick up the new config)"
echo "  2) Later, to update: tell your agent \"update the system\" (/update)"
echo "  3) Read $REPO_DIR/docs/getting-started.md (first day) and docs/accounts.md (optional accounts: search, backup, phone bot)"
echo
echo "To undo: ./install.sh --uninstall $([[ "$SCOPE" == project ]] && printf -- '--project %q' "$PROJECT_DIR" || echo --user)   (everything of ours moves to the trash; your memory,"
echo "settings, CLAUDE.md, lessons, workspace and secrets stay; --dry-run first shows the list). The *.bak-${TIMESTAMP} copies are your earlier files."
[[ $TESTS_FAILED -eq 0 ]] || exit 3
