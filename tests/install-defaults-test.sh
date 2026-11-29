#!/usr/bin/env bash
# install.sh installs the whole system by default: a plain install with no stdin, no sudo and no claude on a fresh HOME
# exits 0, puts every part in place (asleep where a token or key is missing), prints "Still needed from you" and
# "Skipped on this machine", and check-install.py ends "0 missing or broken" with the waiting parts as ok.
# --minimal is the core only (what a plain install was before: no add-ons, no git wrapper, no extra crontab lines).
# --dry-run with every part on changes nothing on disk (a fresh HOME stays empty, an installed one byte for byte the
# same), exits 0 and prints every crontab line, the dashboard unit and the commands it would run as root.
# Hermetic: temp HOMEs, CCM_TEST=1, a stand-in crontab (CCM_CRONTAB) and claude, systemctl/loginctl/sudo/npm off PATH.
# INSTALL=<path to install.sh> tests another copy (its folder must be a whole clone). Last line: install-defaults-test: N pass, M fail.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
if [[ -z "${INSTALL:-}" ]]; then
  for c in "${CCM_REPO_DIR:-}" "$HERE/.."; do
    [[ -n "$c" && -f "$c/install.sh" && -f "$c/check-install.py" ]] && { INSTALL="$c/install.sh"; break; }
  done
fi
[[ -n "${INSTALL:-}" ]] || { echo "install-defaults-test: SKIP (no clone with install.sh: set CCM_REPO_DIR=<clone> - nothing was tested)"; exit 0; }
REPO=$(cd "$(dirname "$INSTALL")" && pwd)
T=$(mktemp -d) && [[ -d "$T" && "$T" != / ]] || { echo "install-defaults-test: no temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT   # the temp dir this test made
for v in $(compgen -e | grep -e '^CCM_' -e '^CLAUDE_METHODOLOGY_' -e '^XDG_'); do unset "$v"; done   # this machine's settings would beat the test's
unset TAVILY_API_KEY EXA_API_KEY TELEGRAM_BOT_TOKEN ALLOWED_TG_USERS
export CCM_TEST=1
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; echo "${out:-}" | tail -25 | sed "s/^/   /"; fi; }
LINUX=0; [[ "$(uname -s)" == Linux ]] && LINUX=1

fakebin() {  # fakebin <dir> <names to leave out...> - a symlink to every other command on PATH (first one wins, as in PATH)
  local dir="$1" d f n dirs; shift; mkdir -p "$dir"
  local skip=" $* "
  IFS=: read -ra dirs <<<"$PATH"
  for d in "${dirs[@]}"; do
    [[ -d "$d" ]] || continue
    for f in "$d"/*; do
      n=${f##*/}
      [[ -f "$f" && -x "$f" && ! -e "$dir/$n" ]] || continue
      case "$skip" in *" $n "*) continue ;; esac
      ln -s "$f" "$dir/$n"
    done
  done
}
fakebin "$T/bin" claude sudo systemctl loginctl npm node nodejs crontab
mkdir -p "$T/noapps"; export CCM_MAC_APPS="$T/noapps"
# the stand-in crontab: one file; `crontab -l` without it = "no crontab", as the real one says
{ echo "#!/bin/sh"; printf "T_DIR='%s'\n" "$T"; cat <<'EOF'
f="$T_DIR/crontab.txt"
case "$1" in
  -l) [ -f "$f" ] && exec cat "$f"; echo "no crontab for you" >&2; exit 1 ;;
  -) cat > "$f.new" && mv "$f.new" "$f" ;;   # whole after stdin ends, as the real one does
  *) cat "$1" > "$f" ;;
esac
EOF
} > "$T/bin/crontab-standin"
chmod +x "$T/bin/crontab-standin"
# claude: a stand-in that answers --version (and "mcp" with 0), so the installer goes on without asking
printf '#!/bin/sh\n[ "$1" = --version ] && echo "9.9.9 (Claude Code)"\nexit 0\n' > "$T/bin/claude"; chmod +x "$T/bin/claude"
# systemctl / loginctl stand-ins that only log: a dry run must call neither
mkdir -p "$T/fake"
for c in systemctl loginctl; do printf '#!/bin/sh\necho "$*" >> "%s/%s.log"\nexit 0\n' "$T" "$c" > "$T/fake/$c"; chmod +x "$T/fake/$c"; done
inst() {  # inst <home> <flags...> - no stdin, no terminal: an agent runs it
  local h="$1"; shift
  HOME="$h" PATH="$T/bin" CCM_CRONTAB="${CR-$T/bin/crontab-standin}" "$BASH" "$INSTALL" --user --name tester --workspace "$h/ws" --timezone UTC "$@" </dev/null 2>&1
}
snap() {  # snap <dir>: every path with its type, size and content hash (symlinks: their target)
  ( cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r p; do
      if [ -L "$p" ]; then printf 'L %s -> %s\n' "$p" "$(readlink "$p")"
      elif [ -f "$p" ]; then printf 'F %s %s\n' "$p" "$(cksum < "$p")"
      else printf 'D %s\n' "$p"; fi
    done )
}

# ---- 1. the default: no stdin, no sudo, no claude, a fresh HOME --------------------------------------------------
H1="$T/h1"; mkdir -p "$H1"
out=$(inst "$H1"); rc=$?
C="$H1/.claude"
ok "1 default install, no stdin/sudo: exit 0 with the quick check green (rc=$rc)" \
   '[ $rc = 0 ] && grep -q " 0 missing or broken" <<<"$out" && grep -q "supervisor: 0 problems, 0 broken" <<<"$out"'
ok "2 every add-on is in place" \
   '[ -f "$C/mobile-bot/bot.py" ] && [ -f "$C/addons/offsite-backup/setup-offsite-backup.sh" ] && [ -f "$C/scripts/backup/backup-restic.sh" ] && [ -f "$C/addons/agent-browser/br" ] && [ -f "$C/addons/net-change/net-change" ] && [ -f "$C/addons/dashboard/dashboard.py" ] && [ -f "$C/addons/reader/reader-server.py" ] && [ -f "$C/addons/session-hygiene/session-hygiene.py" ]'
ok "3 the git guard: ~/.local/bin/git is the wrapper and ~/.bashrc puts it first in PATH" \
   '[ "$(python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$H1/.local/bin/git")" = "$(python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$C/bin/git-guard")" ] && grep -q "^# >>> ccm git-guard >>>" "$H1/.bashrc"'
ok "4 the phone bot is asleep: mobile-bot.env from the template (mode 600), no token" \
   '[ -f "$H1/.config/claude-secrets/mobile-bot.env" ] && cmp -s "$H1/.config/claude-secrets/mobile-bot.env" "$REPO/addons/mobile-bot/.env.template" && [ "$(stat -c %a "$H1/.config/claude-secrets/mobile-bot.env" 2>/dev/null || stat -f %Lp "$H1/.config/claude-secrets/mobile-bot.env")" = 600 ]'
need=$(sed -n '/Still needed from you/,/^$/p' <<<"$out")
ok "5 \"Still needed from you\": the bot token, the storage keys, the search keys - each with its file" \
   'grep -q "a Telegram bot token .*→ .*mobile-bot.env .*→ the phone bot" <<<"$need" && grep -q "a storage account .*→ .*restic.env .*→ the hourly encrypted offsite backup" <<<"$need" && grep -q "Tavily and/or Exa API key .*→ .*search.env .*→ web search" <<<"$need"'
skp=$(sed -n '/Skipped on this machine/,/^$/p' <<<"$out")
ok "6 \"Skipped on this machine\": the root parts (a test install runs nothing as root), the engine download, git-snapshot (no repo)" \
   'grep -q "agent-browser engine — a temp dir: no downloads" <<<"$skp" && grep -q "git-snapshot .* is not a git repo of its own" <<<"$skp" && { [ $LINUX = 0 ] || { grep -q "net-change .*nothing run as root\|net-change — no systemd" <<<"$skp" && grep -q "releaser .*nothing run as root" <<<"$skp"; }; }'
ok "7 nothing ran as root, nothing was downloaded, nothing started: no engine, no unit, no reader log" \
   '[ ! -e "$C/addons/agent-browser/engine" ] && [ ! -e "$H1/.config/systemd" ] && [ ! -e "$C/logs/reader.log" ]'
ok "8 the two quota/deleting questions stayed No: no cleanup, no consolidation line in the crontab" \
   '! grep -q "trash-guard.py.* --clean\|memory_consolidation.sh\|stats_corrections.py" "$T/crontab.txt"'
ok "9 the crontab (stand-in) has the reader @reboot line and the session-hygiene line" \
   'grep -q "@reboot .*reader-server.py" "$T/crontab.txt" && grep -q "catchup-run.*session_hygiene" "$T/crontab.txt"'
out=$(HOME="$H1" PATH="$T/bin" python3 "$REPO/check-install.py" --user 2>&1); rc=$?
ok "10 check-install.py: exit 0, \"0 missing or broken\"" '[ $rc = 0 ] && grep -q " 0 missing or broken$" <<<"$out"'
ok "11 ... the waiting parts are ok with what they wait for, the skipped ones listed, not counted" \
   'grep -q "^ok   mobile-bot (waiting for a Telegram bot token" <<<"$out" && grep -q "^ok   offsite-backup (waiting for storage keys" <<<"$out" && grep -q "^skip agent-browser — " <<<"$out" && grep -q "^skip git-snapshot — " <<<"$out" && grep -q "^ok   git-guard$" <<<"$out"'
# a token given later: the part waits no more
tk=TELEGRAM_BOT_TOKEN; printf '%s=%s\nALLOWED_TG_USERS=42\n' "$tk" "123:abc" > "$H1/.config/claude-secrets/mobile-bot.env"   # a stand-in value
out=$(HOME="$H1" PATH="$T/bin" python3 "$REPO/check-install.py" --user 2>&1)
ok "12 a token put in later: check-install shows mobile-bot ok without \"waiting\"" 'grep -q "^ok   mobile-bot$" <<<"$out"'

# ---- 2. the answers piped in: name, workspace, time zone, two search keys, cleanup, consolidation, bot token, id ----
H2="$T/h2"; mkdir -p "$H2"
TVK="tvly-test$(printf %s 0123456789)"   # a stand-in key of the real shape, built at run time
out=$(printf '%s\n' "Pat" "$H2/work" "UTC" "$TVK" "" "n" "y" "123456:tok" "777" | HOME="$H2" PATH="$T/bin" CCM_CRONTAB="$T/bin/crontab-standin" \
      "$BASH" "$INSTALL" --user --no-verify 2>&1); rc=$?
E="$H2/.config/claude-secrets"
ok "13 piped answers in the documented order: exit 0, name/workspace taken (rc=$rc)" \
   '[ $rc = 0 ] && grep -q "^CCM_HUMAN_NAME=Pat" "$H2/.claude/methodology.conf" && grep -q "^CCM_WORKSPACE=.*$H2/work" "$H2/.claude/methodology.conf"'
ok "14 ... the search key, the consolidation \"y\" and the bot token + id landed, none of them printed" \
   'grep -qx "TAVILY_API_KEY=$TVK" "$E/search.env" && grep -q "memory_consolidation.sh" "$T/crontab.txt" && grep -qx "TELEGRAM_BOT_TOKEN=123456:tok" "$E/mobile-bot.env" && grep -qx "ALLOWED_TG_USERS=777" "$E/mobile-bot.env" && ! grep -q "$TVK\|123456:tok" <<<"$out"'
ok "15 ... so the bot no longer waits for its token" '! grep -q "a Telegram bot token .*→" <<<"$out"'

# an answer list made for an older order of questions: its "n" lands on the bot token - it is not saved as one
H5="$T/h5"; mkdir -p "$H5"
out=$(printf '%s\n' "Pat" "$H5/work" "UTC" "Pat Smith" "$H5/work" "n" "n" "n" | HOME="$H5" PATH="$T/bin" CCM_CRONTAB="$T/bin/crontab-standin" \
      "$BASH" "$INSTALL" --user --no-verify 2>&1); rc=$?
ok "15b a stray \"n\" on the token prompt: exit 0, not saved (the file is still the template), said so, no id asked (rc=$rc)" \
   '[ $rc = 0 ] && cmp -s "$H5/.config/claude-secrets/mobile-bot.env" "$REPO/addons/mobile-bot/.env.template" && grep -q "not a bot token" <<<"$out" && ! grep -q "Your Telegram user id" <<<"$out" && grep -q "a Telegram bot token .*→" <<<"$out" && [ ! -e "$H5/.config/claude-secrets/search.env" ] && grep -q "not a Tavily key" <<<"$out" && grep -q "not an Exa key" <<<"$out"'

# ---- 3. --minimal = the core only, what a plain install did before -----------------------------------------------
: > "$T/crontab.txt"
H3="$T/h3"; mkdir -p "$H3"
out=$(inst "$H3" --minimal --yes); rc=$?
M="$H3/.claude"
ok "16 --minimal: exit 0, check green (rc=$rc)" '[ $rc = 0 ] && grep -q " 0 missing or broken" <<<"$out"'
ok "17 ... no add-on, no mobile-bot, no git wrapper, no ~/.bashrc, no bot secrets" \
   '[ ! -e "$M/addons" ] && [ ! -e "$M/mobile-bot" ] && [ ! -e "$M/scripts/backup" ] && [ ! -e "$H3/.local/bin/git" ] && [ ! -e "$H3/.bashrc" ] && [ ! -e "$H3/.config/claude-secrets/mobile-bot.env" ]'
ok "18 ... the crontab is the core block only (no reader, session-hygiene, snapshot, cleanup, consolidation lines)" \
   'grep -q "remind.py" "$T/crontab.txt" && ! grep -q "reader-server\|session_hygiene\|daily-git-snapshot\|--clean\|memory_consolidation" "$T/crontab.txt"'
ok "19 ... no root step, no package step, every part listed as left out" \
   '! grep -q "would run as root\|System packages\|release queue" <<<"$out" && grep -q "(left out on request: mobile-bot offsite-backup agent-browser net-change dashboard reader session-hygiene git-guard git-snapshot releaser system-packages)" <<<"$out"'
# the same tree as the default install minus exactly the parts: nothing else changed between the two
strip() { sed -e "s#^\\(.\\) ./#\\1 #" | grep -v -e ' \.claude/addons' -e ' \.claude/mobile-bot' -e ' \.claude/scripts/backup' -e ' \.local/bin/git ' \
  -e ' \.local/bin/git$' -e ' \.bashrc' -e 'claude-secrets/mobile-bot.env' -e 'claude-secrets/restic.env.template' -e ' ws' -e ' \.claude/supervisor' \
  -e ' \.claude/cache' -e ' \.claude/waiting-line' -e ' \.claude/cost-guard' -e ' \.claude/compaction-log' -e ' \.claude/agent-identity' -e ' \.claude/briefing-watchman' \
  -e ' \.claude/hook-errors.log' -e ' \.claude/.methodology-installed' -e ' \.claude/settings.json' -e ' \.claude/methodology.conf' -e ' \.claude-trash' | awk '{print $1, $2}'; }
d=$(diff <(snap "$H1" | strip) <(snap "$H3" | strip))
ok "20 --minimal and the default differ only in the parts (same core files)" '[ -z "$d" ]' || echo "$d" | head -10

# ---- 4. --dry-run with every part on changes nothing ----------------------------------------------------------------
H4="$T/h4"; mkdir -p "$H4"; : > "$T/crontab.txt"
out=$(CR="" CCM_SYSTEMCTL="$T/fake/systemctl" CCM_LOGINCTL="$T/fake/loginctl" inst "$H4" --dry-run --with-git-snapshot --with-releaser --with-git-guard); rc=$?
ok "21 --dry-run on a fresh HOME: exit 0, no Python error (rc=$rc)" \
   '[ $rc = 0 ] && ! grep -q "can.t open file\|Traceback\|unbound variable" <<<"$out" && grep -q "Dry run complete: nothing was changed" <<<"$out"'
ok "22 ... the HOME is still empty, the crontab untouched, systemctl and loginctl never called" \
   '[ -z "$(ls -A "$H4")" ] && [ ! -s "$T/crontab.txt" ] && [ ! -e "$T/systemctl.log" ] && [ ! -e "$T/loginctl.log" ]'
ok "23 ... every crontab line is printed, also for a temp dir" \
   'grep -q "DRY: crontab (would add; skipped for a temp dir):" <<<"$out" && grep -q "remind.py --fire" <<<"$out" && grep -q "@reboot .*reader-server.py" <<<"$out" && grep -q "session_hygiene" <<<"$out"'
ok "24 ... the dashboard unit and the commands it would run as root are printed" \
   'grep -q "would write .*ccm-dashboard.service" <<<"$out" && grep -q "ExecStart=" <<<"$out" && { [ $LINUX = 0 ] || { grep -q "would run as root: bash .*setup-mobile-bot.sh" <<<"$out" && grep -q "would run as root: bash .*setup-releaser.sh" <<<"$out" && grep -q "would run as root: bash .*setup-net-change.sh" <<<"$out"; }; }'
before=$(snap "$H1"); cron_before=$(cat "$T/crontab.txt")
out=$(inst "$H1" --dry-run); rc=$?
ok "25 --dry-run over an installed HOME: exit 0, every file byte for byte the same, crontab too (rc=$rc)" \
   '[ $rc = 0 ] && [ "$(snap "$H1")" = "$before" ] && [ "$(cat "$T/crontab.txt")" = "$cron_before" ]'


# ---- 5. asleep is quiet, and a re-run keeps the parts the person chose ----------------------------------------------
# the bot's service check counts only once the unit is enabled (a token is there): a unit installed asleep is no alarm
R="$H1/.claude/supervisor/checks.json"
ok "26 the bot's service check waits for the enabled unit (multi-user.target.wants), not for the unit file" \
   '[ $LINUX = 0 ] || { grep -q "multi-user.target.wants/ccm-mobile-bot.service" "$R" && ! grep -q "\"/etc/systemd/system/ccm-mobile-bot.service\"" "$R"; }'
H6="$T/h6"; mkdir -p "$H6"; : > "$T/crontab.txt"
out=$(inst "$H6" --yes --no-verify --without-reader --without-git-guard); rc=$?
out=$(inst "$H6" --yes --no-verify); rc=$?
ok "27 a re-run with no flags (what /update runs) keeps --without-reader --without-git-guard out (rc=$rc)" \
   '[ $rc = 0 ] && [ ! -e "$H6/.claude/addons/reader" ] && [ ! -e "$H6/.local/bin/git" ] && ! grep -q reader-server "$T/crontab.txt" && [ -d "$H6/.claude/addons/dashboard" ] && grep -q "^reader	off" "$H6/.claude/.methodology-installed/parts" && grep -q "Parts as on the last install" <<<"$out"'
out=$(inst "$H6" --yes --no-verify --with-reader); rc=$?
ok "28 ... --with-reader on a later run puts the reader in, the git guard stays out (rc=$rc)" \
   '[ $rc = 0 ] && [ -d "$H6/.claude/addons/reader" ] && [ ! -e "$H6/.local/bin/git" ] && grep -q "^reader	on\|^reader	skipped" "$H6/.claude/.methodology-installed/parts"'
mkdir -p "$T/old"; mv "$H6/.claude/.methodology-installed/parts" "$T/old/parts"   # an install from before parts were recorded
out=$(inst "$H6" --yes --no-verify); rc=$?; added=$(sed -n '/Not added/,/^$/p' <<<"$out")
ok "29 an older install (a source stamp, no parts file): the parts already there stay, the others are named, not added (rc=$rc)" \
   '[ $rc = 0 ] && [ -d "$H6/.claude/addons/reader" ] && [ -d "$H6/.claude/addons/dashboard" ] && [ ! -e "$H6/.local/bin/git" ] && grep -q "  - git-guard" <<<"$added" && grep -q "^git-guard	off" "$H6/.claude/.methodology-installed/parts"'
H7="$T/h7"; mkdir -p "$H7"
out=$(inst "$H7" --yes --no-verify --minimal); out=$(inst "$H7" --yes --no-verify); rc=$?
ok "30 --minimal, then a plain re-run: still the core only (rc=$rc)" '[ $rc = 0 ] && [ ! -e "$H7/.claude/addons" ] && [ ! -e "$H7/.claude/mobile-bot" ] && [ ! -e "$H7/.local/bin/git" ]'

echo "install-defaults-test: $pass pass, $fail fail"; [ $fail = 0 ]
