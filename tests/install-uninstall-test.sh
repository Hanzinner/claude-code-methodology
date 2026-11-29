#!/usr/bin/env bash
# install.sh --uninstall: after a full install (every part, the quick check run), only the person's own things are
# left in HOME (memory, methodology.conf, their settings, their own CLAUDE.md, skills, agents, hooks, the lesson they
# added, their tools, secrets with keys, backups, chats); everything of ours is MOVED into one ccm-uninstall-<time>
# folder of the trash; our crontab block and the dashboard's user unit are gone, the person's crontab line stays;
# --dry-run before it changes nothing; a second --uninstall is a no-op with exit 0; the same for --project.
# Hermetic: temp HOMEs, CCM_TEST=1, stand-ins for crontab (CCM_CRONTAB), systemctl and loginctl (they only log).
# INSTALL=<path to install.sh> tests another copy (its folder must be a whole clone). Last line: install-uninstall-test: N pass, M fail.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
if [[ -z "${INSTALL:-}" ]]; then
  for c in "${CCM_REPO_DIR:-}" "$HERE/.."; do
    [[ -n "$c" && -f "$c/install.sh" && -f "$c/lib/ccm_uninstall.py" ]] && { INSTALL="$c/install.sh"; break; }
  done
fi
[[ -n "${INSTALL:-}" ]] || { echo "install-uninstall-test: SKIP (no clone with install.sh: set CCM_REPO_DIR=<clone> - nothing was tested)"; exit 0; }
T=$(mktemp -d) && [[ -d "$T" && "$T" != / ]] || { echo "install-uninstall-test: no temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT   # the temp dir this test made
for v in $(compgen -e | grep -e '^CCM_' -e '^CLAUDE_METHODOLOGY_' -e '^XDG_'); do unset "$v"; done   # this machine's settings would beat the test's
unset TAVILY_API_KEY EXA_API_KEY TELEGRAM_BOT_TOKEN ALLOWED_TG_USERS
export CCM_TEST=1
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; echo "${out:-}" | tail -25 | sed "s/^/   /"; fi; }

B="$T/bin"; mkdir -p "$B" "$T/fake"
IFS=: read -ra dirs <<<"$PATH"
for d in "${dirs[@]}"; do   # every command on PATH except these (first one wins, as in PATH)
  [[ -d "$d" ]] || continue
  for f in "$d"/*; do n=${f##*/}; case " claude sudo systemctl loginctl crontab npm " in *" $n "*) continue ;; esac
    [[ -f "$f" && -x "$f" && ! -e "$B/$n" ]] && ln -s "$f" "$B/$n"; done
done
# claude: answers --version; `mcp get search` names this HOME's search_mcp.py while it is there; every call is logged
{ echo "#!/bin/sh"; printf "T_DIR='%s'\n" "$T"; cat <<'EOF'
echo "$*" >> "$T_DIR/claude.log"
[ "$1" = --version ] && echo "9.9.9 (Claude Code)"
if [ "$1 $2 $3" = "mcp get search" ]; then
  [ -f "$HOME/.claude/mcp/search_mcp.py" ] || exit 1
  if [ -e "$T_DIR/mcp-scope-local" ]; then echo "    Scope: Local config (private to you in this project)"; else echo "    Scope: User config (available in all your projects)"; fi
  echo "    Args: $HOME/.claude/mcp/search_mcp.py"
fi
exit 0
EOF
} > "$B/claude"
{ echo "#!/bin/sh"; printf "T_DIR='%s'\n" "$T"; cat <<'EOF'
f="$T_DIR/crontab.txt"
# written whole after stdin ends, as the real one does: a pipeline from crontab -l back into crontab - must not read a truncated file
case "$1" in -l) [ -f "$f" ] && exec cat "$f"; exit 1 ;; -) cat > "$f.new" && mv "$f.new" "$f" ;; *) cat "$1" > "$f" ;; esac
EOF
} > "$T/fake/crontab"
{ echo "#!/bin/sh"; printf "T_DIR='%s'\n" "$T"; cat <<'EOF'
echo "$*" >> "$T_DIR/systemctl.log"
case "$*" in *show-environment*) echo HOME=/x ;; *is-active*) echo active ;; esac
exit 0
EOF
} > "$T/fake/systemctl"
{ echo "#!/bin/sh"; printf "T_DIR='%s'\n" "$T"; cat <<'EOF'
echo "$*" >> "$T_DIR/loginctl.log"; [ "$1" = show-user ] && echo yes; exit 0
EOF
} > "$T/fake/loginctl"
chmod +x "$B/claude" "$T/fake/crontab" "$T/fake/systemctl" "$T/fake/loginctl"
export CCM_CRONTAB="$T/fake/crontab" CCM_SYSTEMCTL="$T/fake/systemctl" CCM_LOGINCTL="$T/fake/loginctl"
run() { local h="$1"; shift; HOME="$h" PATH="$B" "$BASH" "$INSTALL" "$@" </dev/null 2>&1; }
files() { ( cd "$1" && find . \( -type f -o -type l \) -print | sed 's#^\./##' | grep -v -e '^\.claude-trash/' -e '^ws/' | LC_ALL=C sort ); }
snap() { ( cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r p; do
  if [ -L "$p" ]; then echo "L $p $(readlink "$p")"; elif [ -f "$p" ]; then echo "F $p $(cksum < "$p")"; else echo "D $p"; fi; done ); }

# ---- the person's machine before: their own CLAUDE.md, settings, a chat, a tool, a crontab line ----
H="$T/home"; C="$H/.claude"; mkdir -p "$C/projects/p" "$H/.local/bin"
echo "# my own rules" > "$C/CLAUDE.md"
printf '{"model": "mine", "env": {"MY_VAR": "1"}, "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo mine"}]}]}}\n' > "$C/settings.json"
echo '{"chat": 1}' > "$C/projects/p/s.jsonl"; echo '{}' > "$C/history.jsonl"
printf '#!/bin/sh\necho mine\n' > "$H/.local/bin/mytool"; chmod +x "$H/.local/bin/mytool"
echo "0 1 * * * echo mine" > "$T/crontab.txt"
out=$(run "$H" --user --name tester --workspace "$H/ws" --timezone UTC); rc=$?
# rc 3 here = the one check that is red by design: the person's own CLAUDE.md waits for the merge of ours (CLAUDE.md.new)
ok "1 the full install (every part, the quick check) -> only the CLAUDE.md merge is pending (rc=$rc)" \
   '[ $rc = 3 ] && [ "$(grep -c "^MISS" <<<"$out")" = 1 ] && grep -q "^MISS CLAUDE.md: our rules merged into yours" <<<"$out" && grep -q "supervisor: 0 problems, 0 broken" <<<"$out"'
ok "2 ... with our crontab block, the dashboard unit, the git wrapper, the bot's secrets file" \
   'grep -q "^# >>> claude-code-methodology ($C)" "$T/crontab.txt" && [ -f "$H/.config/systemd/user/ccm-dashboard.service" ] && [ -L "$H/.local/bin/git" ] && [ -f "$H/.config/claude-secrets/mobile-bot.env" ]'
# what the person adds afterwards: a lesson, an agent, a skill, a hook of their own, memory, keys
echo "- my own lesson" >> "$C/code-pitfalls/shell.md"
printf -- '---\nname: mine\ndescription: my agent\n---\nx\n' > "$C/agents/mine.md"
mkdir -p "$C/skills/mine"; printf -- '---\nname: mine\ndescription: my skill\n---\nx\n' > "$C/skills/mine/SKILL.md"
printf '#!/bin/sh\nexit 0\n' > "$C/hooks/mine.sh"
echo "- a memory of mine" >> "$C/memory/MEMORY.md"
echo "TAVILY_API_KEY=k" > "$H/.config/claude-secrets/search.env"; echo "RESTIC_REPOSITORY=s3:x" > "$H/.config/claude-secrets/restic.env"
# their own hook registered in settings.json, a reminder they set, a supervisor check of their own
python3 - "$C/settings.json" "$C/hooks/mine.sh" "$C/supervisor/checks.json" <<'PY'
import json, sys
p, h, r = sys.argv[1:]
s = json.load(open(p)); s.setdefault("hooks", {}).setdefault("Stop", []).append({"hooks": [{"type": "command", "command": '"' + h + '"'}]})
json.dump(s, open(p, "w"), indent=2)
reg = json.load(open(r)); reg["checks"].append({"name": "my own check", "kind": "cmd", "cmd": "true"})
json.dump(reg, open(r, "w"), indent=2)
PY
mkdir -p "$C/reminders"; echo '{"what": "call the dentist"}' > "$C/reminders/r1.json"
out=$(run "$H" --user --yes --no-verify --name tester --workspace "$H/ws" --timezone UTC); rc=$?
hk=$(python3 -c 'import json,sys; print(sum(h["command"] == chr(34) + sys.argv[2] + chr(34) for gs in json.load(open(sys.argv[1]))["hooks"].values() for g in gs for h in g["hooks"]))' "$C/settings.json" "$C/hooks/mine.sh")
ok "2b a re-run of the installer keeps the person's own hook in <dir>/hooks/ registered, once (rc=$rc, entries=$hk)" '[ $rc = 0 ] && [ "$hk" = 1 ]'
MINE="CLAUDE.md settings.json projects/p/s.jsonl history.jsonl code-pitfalls/shell.md agents/mine.md skills/mine/SKILL.md hooks/mine.sh memory/MEMORY.md methodology.conf reminders/r1.json"
mkdir -p "$T/before"; for f in $MINE; do mkdir -p "$T/before/$(dirname "$f")"; cp -p "$C/$f" "$T/before/$f"; done
cp -p "$H/.local/bin/mytool" "$T/before/mytool"

s0=$(snap "$H"); c0=$(cat "$T/crontab.txt"); : > "$T/systemctl.log"
out=$(run "$H" --uninstall --user --dry-run); rc=$?
ok "3 --uninstall --dry-run: exit 0, lists what would move, changes nothing (files, crontab, no systemctl call, no mcp remove) (rc=$rc)" \
   '[ $rc = 0 ] && grep -q "would move: $C/hooks" <<<"$out" && [ "$(snap "$H")" = "$s0" ] && [ "$(cat "$T/crontab.txt")" = "$c0" ] && [ ! -s "$T/systemctl.log" ] && ! grep -q "mcp remove" "$T/claude.log" && grep -q "would run: claude mcp remove --scope user search" <<<"$out"'

out=$(run "$H" --uninstall --user); rc=$?
TR=$(ls -d "$H"/.claude-trash/ccm-uninstall-* 2>/dev/null | head -1)
ok "4 --uninstall: exit 0, one ccm-uninstall-<time> folder in the trash (rc=$rc)" '[ $rc = 0 ] && [ -n "$TR" ] && [ "$(ls -d "$H"/.claude-trash/ccm-uninstall-* | wc -l | tr -d " ")" = 1 ]'
allowed='^\.claude/(CLAUDE\.md|settings\.json|settings\.json\.bak-[0-9-]+|methodology\.conf|history\.jsonl|projects/p/s\.jsonl|memory/.*|code-pitfalls/shell\.md|agents/mine\.md|skills/mine/SKILL\.md|hooks/mine\.sh|\.methodology-installed/backups/.*|reminders/r1\.json|supervisor/checks\.json)$|^\.local/bin/mytool$|^\.config/claude-secrets/(search|restic)\.env$'
extra=$(files "$H" | grep -Ev "$allowed")
ok "5 only the person's files and backups are left in HOME (outside the trash and the workspace)" '[ -z "$extra" ]' || echo "$extra" | head -20 | sed 's/^/   left: /'
same_mine=1; for f in $MINE; do [[ "$f" == settings.json ]] && continue; cmp -s "$T/before/$f" "$C/$f" || { same_mine=0; echo "   changed: $f"; }; done
ok "6 ... each of them byte for byte as it was: the added lesson, own agent, own skill, own hook, memory, own CLAUDE.md, chats" \
   '[ $same_mine = 1 ] && cmp -s "$T/before/mytool" "$H/.local/bin/mytool"'
sj=$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); c=[h["command"] for gs in s.get("hooks",{}).values() for g in gs for h in g["hooks"]]
print(s.get("model"), s.get("env",{}).get("MY_VAR"), "CLAUDE_METHODOLOGY_DIR" in s.get("env",{}), c)' "$C/settings.json" 2>&1)
exp="mine 1 False ['echo mine', '\"$C/hooks/mine.sh\"']"
ok "7 settings.json: our hooks and CLAUDE_METHODOLOGY_DIR gone; the person's model, env, own hook and own hook in <dir>/hooks/ stay" '[ "$sj" = "$exp" ]' || echo "   $sj"
ok "8 crontab: our block gone, the person's line stays" '[ "$(cat "$T/crontab.txt")" = "0 1 * * * echo mine" ]' || sed 's/^/   crontab: /' "$T/crontab.txt" | head -5
ok "9 the dashboard: stopped through systemctl --user, its unit moved into the trash" \
   'grep -qx -- "--user disable --now ccm-dashboard.service" "$T/systemctl.log" && [ ! -e "$H/.config/systemd/user/ccm-dashboard.service" ] && [ -n "$(find "$TR" -name "ccm-dashboard.service*" | head -1)" ]'
ok "10 the removed things are in the trash: hooks, lib, add-ons, our CLAUDE.md.new, the git link, the old settings.json, our state" \
   '[ -f "$TR/.claude/hooks/hook-safe.sh" ] && [ -f "$TR/.claude/lib/ccm_conf.py" ] && [ -f "$TR/.claude/mobile-bot/bot.py" ] && [ -f "$TR/.claude/CLAUDE.md.new" ] && [ -L "$TR/.local/bin/git" ] && [ -f "$TR/.claude/settings.json.before-uninstall" ] && [ -d "$TR/.claude/supervisor" ] && [ -f "$TR/.config/claude-secrets/mobile-bot.env" ]'
ok "9b the web-search server registered from this install is removed from Claude Code" 'grep -qx "mcp remove --scope user search" "$T/claude.log"'
ok "9d the end says a later install starts fresh (the parts record went to the trash)" 'grep -q "A later ./install.sh starts fresh" <<<"$out"'
ck=$(python3 -c 'import json,sys; print([c["name"] for c in json.load(open(sys.argv[1]))["checks"]])' "$C/supervisor/checks.json" 2>&1)
ok "9c the person's reminder and their own supervisor check stay; ours are gone from checks.json" "[ \"\$ck\" = \"['my own check']\" ] && [ -f \"\$C/reminders/r1.json\" ]" || echo "   $ck"
ok "11 the output says what stayed and why" 'grep -q "left: $C/code-pitfalls/shell.md — you changed it" <<<"$out" && grep -q "left: $C/hooks/mine.sh — not from this repo" <<<"$out" && grep -q "left: $C/CLAUDE.md — your own" <<<"$out"'
s1=$(snap "$H"); c1=$(cat "$T/crontab.txt")
out=$(run "$H" --uninstall --user); rc=$?
ok "12 a second --uninstall: exit 0, nothing to do, nothing changed, no new trash folder (rc=$rc)" \
   '[ $rc = 0 ] && grep -q "nothing of ours left in $C" <<<"$out" && [ "$(snap "$H")" = "$s1" ] && [ "$(cat "$T/crontab.txt")" = "$c1" ]'

# ---- --project: the project's .claude keeps only the person's settings and memory; ~/.claude is not touched ----
H2="$T/home2"; P="$T/code/proj"; mkdir -p "$H2/.claude" "$P"; git -C "$P" init -q
echo '{"theirs": 1}' > "$H2/.claude/settings.json"; : > "$T/crontab.txt"
out=$(run "$H2" --project "$P" --yes --no-verify --name tester --timezone UTC); rc=$?
ok "13 --project install -> exit 0 (rc=$rc)" '[ $rc = 0 ] && [ -f "$P/.claude/hooks/hook-safe.sh" ]'
u0=$(snap "$H2/.claude")
out=$(run "$H2" --uninstall --project "$P"); rc=$?
left=$(cd "$P/.claude" && find . -type f | sed 's#^\./##' | grep -Ev '^(settings\.json|methodology\.conf|memory/.*)$')
ok "14 --uninstall --project: exit 0, the project's .claude keeps only settings, conf, memory; ~/.claude untouched (rc=$rc)" \
   '[ $rc = 0 ] && [ -z "$left" ] && [ "$(snap "$H2/.claude")" = "$u0" ] && ! grep -q "claude-code-methodology ($P/.claude)" "$T/crontab.txt"' || echo "$left" | head | sed 's/^/   left: /'
out=$(run "$H2" --uninstall --project "$P"); rc=$?
ok "15 ... and a second one is a no-op (rc=$rc)" '[ $rc = 0 ] && grep -q "nothing of ours left" <<<"$out"'

# ---- ~/.claude is a symlink (macOS: /var is /private/var): what a setup wrote by the resolved path is ours too ----
H3="$T/home3"; mkdir -p "$H3" "$T/real3"; ln -s "$T/real3" "$H3/.claude"; : > "$T/crontab.txt"
out=$(run "$H3" --user --yes --no-verify --name tester --workspace "$H3/ws" --timezone UTC); rc=$?
touch "$T/mcp-scope-local"; : > "$T/claude.log"   # here the search server is a local-scope entry: not ours to remove
out=$(run "$H3" --uninstall --user); rc2=$?
ok "16b a search server in another scope than user is left, and the output says so" '! grep -q "mcp remove" "$T/claude.log" && grep -q "left: the search server in Claude Code runs our search_mcp.py but is not in the user scope" <<<"$out"'
mv "${T:?}/mcp-scope-local" "$T/mcp-scope-local.done"
ok "16 ~/.claude a symlink: install and uninstall exit 0; the git link, its .bashrc block, the dashboard unit are gone (rc=$rc/$rc2)" \
   '[ $rc = 0 ] && [ $rc2 = 0 ] && [ ! -e "$H3/.local/bin/git" ] && ! grep -q "ccm git-guard" "$H3/.bashrc" 2>/dev/null && [ ! -e "$H3/.config/systemd/user/ccm-dashboard.service" ] && [ ! -e "$T/real3/hooks/hook-safe.sh" ]'
# the reader is stopped by its own command line only: an editor or pager with reader-server.py open is left alone
pv=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import ccm_uninstall as u; w = {"/x/reader-server.py"}
print(u.server_argv(["/usr/bin/python3", "-u", "/x/reader-server.py"], w), u.server_argv(["python3.12", "/x/reader-server.py"], w),
      u.server_argv(["vim", "/x/reader-server.py"], w), u.server_argv(["less", "-R", "/x/reader-server.py"], w), u.server_argv(["python3", "/x/other.py", "/x/reader-server.py"], w))' "$(dirname "$INSTALL")/lib" 2>&1)
ok "17 the reader's pid: python running it = yes; vim, less, python with it as a later argument = no" '[ "$pv" = "True True False False False" ]' || echo "   $pv"
# macOS has no /proc: the pids come from `ps -axww -o pid=,command=`, where the framework Python is .../MacOS/Python
cat > "$T/ps-probe.py" <<'PY'
import os, subprocess, sys, types
sys.path.insert(0, sys.argv[1]); import ccm_uninstall as u
real_isdir = os.path.isdir
os.path.isdir = lambda p: False if p == "/proc/self" else real_isdir(p)
lines = ("  101 /Library/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python /x/reader-server.py\n"
         "  102 /usr/bin/vim /x/reader-server.py\n  103 /opt/homebrew/bin/python3.12 -u /x/reader-server.py\n")
subprocess.run = lambda *a, **k: types.SimpleNamespace(stdout=lines, returncode=0)
u.cmd_pids(types.SimpleNamespace(paths=["/x/reader-server.py"]))
PY
pv=$(python3 "$T/ps-probe.py" "$(dirname "$INSTALL")/lib" 2>&1)
ok "17b no /proc (macOS): a stand-in ps line - the framework Python and python3.12 are the reader, vim is not" '[ "$pv" = "101 103" ]' || echo "   $pv"

echo "install-uninstall-test: $pass pass, $fail fail"; [ $fail = 0 ]
