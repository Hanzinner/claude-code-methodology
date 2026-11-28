#!/usr/bin/env bash
# An agent answers the human in the Telegram bot chat.
# Usage: tg_reply.sh <your agent name> <<'EOF'  ⏎ text ⏎  EOF
# Why: a letter "📱 from <human> (Telegram bot)" came from a phone - the answer must go to the same place.
# The agent does NOT get the bot token: it drops a JSON file into the outbox spool (CCM_TG_OUTBOX); the bot
# picks it up every ~5 s, sends it with the header "📨 from <agent>" (into the agent's topic if there is a
# group) and moves it to sent/. The human replies to that message -> a letter lands in this agent's inbox again.
# tg_reply.sh --reminder [<label>]: scripts/remind.py at a reminder's time - the bot sends it to the private chat with
# a "⏰ Reminder" header (the label, an agent name or empty, is only shown); no agent folder is required.
set -euo pipefail
HERE="$(dirname "$(readlink -f "$0")")"
for rel in ../../lib ../../../lib ../lib; do   # installed: <install dir>/mobile-bot/scripts; in the repo: addons/mobile-bot/scripts
  [[ -f "$HERE/$rel/ccm_conf.py" ]] && { eval "$(python3 "$HERE/$rel/ccm_conf.py" --shell)"; break; }
done
SPOOL="${CCM_TG_OUTBOX:-/var/spool/ccm-tg-outbox}"
AGENTS="${CCM_AGENTS_DIR:-$HOME/claude-projects/Agents}"

kind=""
if [[ "${1:-}" == "--reminder" ]]; then kind=reminder; shift; fi
if [[ -n "$kind" ]]; then
  [[ $# -le 1 ]] || { echo "usage: tg_reply.sh --reminder [<label>]   (the text is on stdin)" >&2; exit 2; }
  a="${1:-}"
  case "$a" in .*|-*|*/*|*\\*|*..*|*[[:cntrl:]]*) echo "tg_reply: invalid label: '$a'" >&2; exit 2 ;; esac
else
  [[ $# -eq 1 ]] || { echo "usage: tg_reply.sh <agent>   (the text is on stdin)" >&2; exit 2; }
  a="$1"
  case "$a" in ""|.*|-*|*/*|*\\*|*..*) echo "tg_reply: invalid agent name: '$a'" >&2; exit 2 ;; esac
  compgen -G "$AGENTS/$a/briefing.md" >/dev/null || compgen -G "$AGENTS/[!_]*/$a/briefing.md" >/dev/null \
    || compgen -G "$AGENTS/$a/inbox.md" >/dev/null \
    || { echo "tg_reply: no agent '$a' (the exact folder name from the agents dir)" >&2; exit 2; }
fi
[[ -d "$SPOOL" && -w "$SPOOL" ]] || { echo "tg_reply: the outbox $SPOOL does not exist or is not writable (run setup-mobile-bot.sh --with-swarm)" >&2; exit 2; }

raw=$(head -c 20001)
[[ $(printf '%s' "$raw" | wc -c) -le 20000 ]] || { echo "tg_reply: too long (>20 KB) - put it in a file and give the human the path" >&2; exit 2; }
[[ -n "${raw//[[:space:]]/}" ]] || { echo "tg_reply: empty text" >&2; exit 2; }
SECRET_RE="-----BEGIN [A-Z ]*PRIV""ATE KEY-----|[0-9]{8,10}:A""A[A-Za-z0-9_-]{30,}|s""k-ant-[A-Za-z0-9_-]{20,}|g""h[pousr]_[A-Za-z0-9]{30,}|AK""IA[0-9A-Z]{16}|xo""x[baprs]-[A-Za-z0-9-]{10,}"   # assembled from parts: a publish gate must not mistake this detector for a secret
if printf '%s' "$raw" | grep -qE -- "$SECRET_RE"; then
  echo "tg_reply: the text looks like a secret (a key/token) - not sending" >&2; exit 2
fi

name="$(python3 -c 'import time; print(time.time_ns())')_$$"   # not date +%s%N: BSD date (macOS) prints a literal N, and the bot skips a name that is not <digits>_<digits>.json
tmp="$SPOOL/.$name.tmp"
A="$a" T="$raw" K="$kind" python3 -c 'import json,os,sys,time; d={"agent":os.environ["A"],"text":os.environ["T"],"ts":int(time.time())}; d.update({"kind":os.environ["K"],"private":True} if os.environ["K"] else {}); json.dump(d, sys.stdout, ensure_ascii=False)' > "$tmp"
chmod 0644 "$tmp"
mv -- "$tmp" "$SPOOL/$name.json"
echo "tg_reply: ✅ queued for Telegram (the bot sends within ~5 s)"
