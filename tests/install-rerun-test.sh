#!/usr/bin/env bash
# install.sh on a re-run keeps the parts the person had: a part left out (--without-<part>) stays out on a plain re-run
# (what /update runs), --with-<part> on a later run puts it in, --minimal stays the core only; an install from before
# the parts file (a source stamp), or from before the source stamp (our hooks there), keeps only the parts whose files
# are there and names the others under "Not added". Split out of install-defaults-test.sh (each file has a time cap).
# Hermetic: temp HOMEs, CCM_TEST=1, a stand-in crontab (CCM_CRONTAB) and claude, systemctl/loginctl/sudo/npm off PATH.
# INSTALL=<path to install.sh> tests another copy. Last line: install-rerun-test: N pass, M fail.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
if [[ -z "${INSTALL:-}" ]]; then
  for c in "${CCM_REPO_DIR:-}" "$HERE/.."; do
    [[ -n "$c" && -f "$c/install.sh" && -f "$c/check-install.py" ]] && { INSTALL="$c/install.sh"; break; }
  done
fi
[[ -n "${INSTALL:-}" ]] || { echo "install-rerun-test: SKIP (no clone with install.sh: set CCM_REPO_DIR=<clone> - nothing was tested)"; exit 0; }
REPO=$(cd "$(dirname "$INSTALL")" && pwd)
T=$(mktemp -d) && [[ -d "$T" && "$T" != / ]] || { echo "install-rerun-test: no temp dir" >&2; exit 2; }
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
# an install from before the source stamp existed (2026-06..11): no source, no parts file, but our hooks are there
H8="$T/h8"; mkdir -p "$H8"
out=$(inst "$H8" --yes --no-verify --without-reader --without-dashboard); rc=$?
mkdir -p "$T/old8"; mv "$H8/.claude/.methodology-installed/source" "$H8/.claude/.methodology-installed/parts" "$T/old8/"
out=$(inst "$H8" --yes --no-verify); rc=$?; added=$(sed -n '/Not added/,/^$/p' <<<"$out")
ok "31 an install older than the source stamp (hooks there, no source, no parts): only the parts whose files exist (rc=$rc)" \
   '[ $rc = 0 ] && [ ! -e "$H8/.claude/addons/reader" ] && [ ! -e "$H8/.claude/addons/dashboard" ] && [ -d "$H8/.claude/addons/net-change" ] && grep -q "  - reader" <<<"$added" && grep -q "  - dashboard" <<<"$added"'


# git-snapshot and the releaser: off on a fresh install; once on (--with-*, or the first project) a re-run keeps them
H9="$T/h9"; mkdir -p "$H9/ws"; git -C "$H9/ws" init -q; : > "$T/crontab.txt"
out=$(inst "$H9" --yes --no-verify); rc=$?
ok "32 a fresh install: no nightly workspace commit, both recorded off (rc=$rc)" \
   '[ $rc = 0 ] && ! grep -q daily-git-snapshot "$T/crontab.txt" && grep -q "^git-snapshot	off" "$H9/.claude/.methodology-installed/parts" && grep -q "^releaser	off" "$H9/.claude/.methodology-installed/parts"'
out=$(inst "$H9" --yes --no-verify --with-git-snapshot --with-releaser); rc=$?
ok "33 --with-git-snapshot --with-releaser: the commit is scheduled, both recorded as not off (rc=$rc)" \
   '[ $rc = 0 ] && grep -q daily-git-snapshot "$T/crontab.txt" && grep -q "^git-snapshot	on" "$H9/.claude/.methodology-installed/parts" && ! grep -q "^releaser	off" "$H9/.claude/.methodology-installed/parts"'
out=$(inst "$H9" --yes --no-verify); rc=$?
ok "34 ... a plain re-run keeps them (rc=$rc)" \
   '[ $rc = 0 ] && grep -q daily-git-snapshot "$T/crontab.txt" && grep -q "^git-snapshot	on" "$H9/.claude/.methodology-installed/parts" && ! grep -q "come with your first project" <<<"$out"'
mkdir -p "$T/old9"; mv "$H9/.claude/.methodology-installed/parts" "$T/old9/"
out=$(inst "$H9" --yes --no-verify); rc=$?
ok "35 an older install that already commits the workspace (its crontab line, no parts file) keeps it (rc=$rc)" \
   '[ $rc = 0 ] && grep -q daily-git-snapshot "$T/crontab.txt" && grep -q "^git-snapshot	on" "$H9/.claude/.methodology-installed/parts"'
out=$(inst "$H9" --yes --no-verify --without-git-snapshot); rc=$?
ok "36 --without-git-snapshot takes it out again (rc=$rc)" '[ $rc = 0 ] && ! grep -q daily-git-snapshot "$T/crontab.txt" && grep -q "^git-snapshot	off" "$H9/.claude/.methodology-installed/parts"'

echo "install-rerun-test: $pass pass, $fail fail"; [ $fail = 0 ]
