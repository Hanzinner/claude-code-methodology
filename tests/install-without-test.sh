#!/usr/bin/env bash
# install.sh --without-<part>: each part, given alone, really leaves that part out (its files, its crontab line, its
# setup step) and only that part (.methodology-installed/parts says "off" for it alone). The control: a default install
# has every one of them. Hermetic: temp HOMEs, CCM_TEST=1, a stand-in crontab (CCM_CRONTAB), systemctl/loginctl
# stand-ins that only log, no claude/sudo/npm on PATH.
# INSTALL=<path to install.sh> tests another copy (its folder must be a whole clone). Last line: install-without-test: N pass, M fail.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
if [[ -z "${INSTALL:-}" ]]; then
  for c in "${CCM_REPO_DIR:-}" "$HERE/.."; do
    [[ -n "$c" && -f "$c/install.sh" && -f "$c/check-install.py" ]] && { INSTALL="$c/install.sh"; break; }
  done
fi
[[ -n "${INSTALL:-}" ]] || { echo "install-without-test: SKIP (no clone with install.sh: set CCM_REPO_DIR=<clone> - nothing was tested)"; exit 0; }
T=$(mktemp -d) && [[ -d "$T" && "$T" != / ]] || { echo "install-without-test: no temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT   # the temp dir this test made
for v in $(compgen -e | grep -e '^CCM_' -e '^CLAUDE_METHODOLOGY_' -e '^XDG_'); do unset "$v"; done   # this machine's settings would beat the test's
unset TAVILY_API_KEY EXA_API_KEY TELEGRAM_BOT_TOKEN ALLOWED_TG_USERS
export CCM_TEST=1
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; echo "${out:-}" | tail -15 | sed "s/^/   /"; fi; }

B="$T/bin"; mkdir -p "$B" "$T/fake"
IFS=: read -ra dirs <<<"$PATH"
for d in "${dirs[@]}"; do
  [[ -d "$d" ]] || continue
  for f in "$d"/*; do n=${f##*/}; case " claude sudo systemctl loginctl crontab npm " in *" $n "*) continue ;; esac
    [[ -f "$f" && -x "$f" && ! -e "$B/$n" ]] && ln -s "$f" "$B/$n"; done
done
cat > "$T/fake/crontab" <<'EOF'
#!/bin/sh
# written whole after stdin ends, as the real one does: a pipeline from crontab -l back into crontab - must not read a truncated file
case "$1" in -l) [ -f "$CRONFILE" ] && exec cat "$CRONFILE"; exit 1 ;; -) cat > "$CRONFILE.new" && mv "$CRONFILE.new" "$CRONFILE" ;; *) cat "$1" > "$CRONFILE" ;; esac
EOF
printf '#!/bin/sh\ncase "$*" in *show-environment*) echo HOME=/x ;; *is-active*) echo active ;; esac\nexit 0\n' > "$T/fake/systemctl"
printf '#!/bin/sh\n[ "$1" = show-user ] && echo yes\nexit 0\n' > "$T/fake/loginctl"
chmod +x "$T/fake/crontab" "$T/fake/systemctl" "$T/fake/loginctl"
export CCM_CRONTAB="$T/fake/crontab" CCM_SYSTEMCTL="$T/fake/systemctl" CCM_LOGINCTL="$T/fake/loginctl"

# inst <name> <flags...>: a fresh HOME whose workspace is a git repo (so git-snapshot has something to snapshot)
inst() {
  local h="$T/$1"; shift; mkdir -p "$h/ws"; git -C "$h/ws" init -q
  HOME="$h" PATH="$B" CRONFILE="$h.cron" "$BASH" "$INSTALL" --user --yes --no-verify --name tester --workspace "$h/ws" --timezone UTC ${WITH2:-} "$@" </dev/null > "$h.out" 2>&1
}
# has <part> <home>: the part's footprint is there (files, crontab line, setup step)
has() {
  local h="$T/$2" C="$T/$2/.claude"
  case $1 in
    mobile-bot)      [ -f "$C/mobile-bot/bot.py" ] && [ -f "$h/.config/claude-secrets/mobile-bot.env" ] ;;
    offsite-backup)  [ -d "$C/addons/offsite-backup" ] && [ -f "$C/scripts/backup/backup-restic.sh" ] ;;
    agent-browser)   [ -f "$C/addons/agent-browser/br" ] ;;
    net-change)      [ -f "$C/addons/net-change/net-change" ] ;;
    dashboard)       [ -f "$C/addons/dashboard/dashboard.py" ] && [ -f "$h/.config/systemd/user/ccm-dashboard.service" ] ;;
    reader)          [ -f "$C/addons/reader/reader-server.py" ] && grep -q "reader-server.py" "$h.cron" ;;
    session-hygiene) [ -f "$C/addons/session-hygiene/session-hygiene.py" ] && grep -q "session_hygiene" "$h.cron" ;;
    git-guard)       [ -L "$h/.local/bin/git" ] && grep -q "ccm git-guard" "$h/.bashrc" 2>/dev/null ;;
    git-snapshot)    grep -q "daily-git-snapshot.sh" "$h.cron" ;;
    releaser)        grep -q "release queue (system user" "$h.out" ;;
    system-packages) grep -q "System packages" "$h.out" ;;
  esac
}
# gone <part> <home>: none of it is there (the opposite of each piece above, not just of the whole)
gone() {
  local h="$T/$2" C="$T/$2/.claude"
  case $1 in
    mobile-bot)      [ ! -e "$C/mobile-bot" ] && [ ! -e "$h/.config/claude-secrets/mobile-bot.env" ] ;;
    offsite-backup)  [ ! -e "$C/addons/offsite-backup" ] && [ ! -e "$C/scripts/backup" ] ;;
    agent-browser)   [ ! -e "$C/addons/agent-browser" ] ;;
    net-change)      [ ! -e "$C/addons/net-change" ] ;;
    dashboard)       [ ! -e "$C/addons/dashboard" ] && [ ! -e "$h/.config/systemd/user/ccm-dashboard.service" ] ;;
    reader)          [ ! -e "$C/addons/reader" ] && ! grep -q "reader-server.py" "$h.cron" ;;
    session-hygiene) [ ! -e "$C/addons/session-hygiene" ] && ! grep -q "session_hygiene" "$h.cron" ;;
    git-guard)       [ ! -e "$h/.local/bin/git" ] && ! grep -q "ccm git-guard" "$h/.bashrc" 2>/dev/null ;;
    git-snapshot)    ! grep -q "daily-git-snapshot.sh" "$h.cron" ;;
    releaser)        ! grep -q "release queue (system user" "$h.out" ;;
    system-packages) ! grep -q "System packages" "$h.out" ;;
  esac
}
PARTS="mobile-bot offsite-backup agent-browser net-change dashboard reader session-hygiene git-guard git-snapshot releaser system-packages"

# the whole system: every part, the two that are off by default (git-snapshot, releaser) asked for; --without wins over them
WITH2="--with-git-snapshot --with-releaser"
inst all; rc=$?
for p in $PARTS; do out=$(cat "$T/all.out"); ok "0 control: the default install has $p (rc=$rc)" "[ $rc = 0 ] && has $p all"; done
for p in $PARTS; do
  inst "no-$p" "--without-$p"; rc=$?; out=$(cat "$T/no-$p.out")
  offs=$(grep -c "	off	" "$T/no-$p/.claude/.methodology-installed/parts" 2>/dev/null)
  others=1; for q in $PARTS; do [ "$q" = "$p" ] || has "$q" "no-$p" || { others=0; echo "   --without-$p also took out $q"; }; done
  ok "--without-$p: exit 0, $p left out, and only it (rc=$rc, off=$offs)" \
     "[ $rc = 0 ] && gone $p no-$p && [ \"\$offs\" = 1 ] && grep -q '^$p	off' \"$T/no-$p/.claude/.methodology-installed/parts\" && [ $others = 1 ]"
done
inst with-old --with-reader --with-mobile-bot; rc=$?; out=$(cat "$T/with-old.out")
ok "the old --with-<part> flags are still accepted (rc=$rc)" '[ $rc = 0 ] && has reader with-old && has mobile-bot with-old'
inst both --with-reader --without-reader; rc=$?; out=$(cat "$T/both.out")
ok "--without wins over --with in any order (rc=$rc)" '[ $rc = 0 ] && gone reader both'
WITH2=""; inst plain; rc=$?; out=$(cat "$T/plain.out")
ok "a plain install: git-snapshot and the releaser are off (recorded off), every other part is in, the end says they come with the first project (rc=$rc)" \
   '[ $rc = 0 ] && gone git-snapshot plain && gone releaser plain && grep -q "^git-snapshot	off" "$T/plain/.claude/.methodology-installed/parts" && grep -q "^releaser	off" "$T/plain/.claude/.methodology-installed/parts" && has reader plain && has git-guard plain && grep -q "come with your first project" "$T/plain.out"'
out=$(HOME="$T/x" PATH="$B" "$BASH" "$INSTALL" --without-nothing 2>&1); rc=$?
ok "an unknown --without-<name> is refused (rc=$rc)" '[ $rc = 2 ] && grep -q "unknown flag: --without-nothing" <<<"$out"'

echo "install-without-test: $pass pass, $fail fail"; [ $fail = 0 ]
