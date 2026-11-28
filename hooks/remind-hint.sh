#!/usr/bin/env bash
# UserPromptSubmit: the human asks to be reminded ("remind me in an hour...", "set a reminder for 18:30") -> a hint to the
# agent on HOW that is done: scripts/remind.py sends it to the person at the time (phone bot / desktop, when set up) and
# leaves a letter in the agent's inbox (no named agent: remind.py --me, shown at the next message). Without the hint the agent
# answers "I'll remind you" — and has no mechanism for it (a promise without a mechanism). Every session; the agent
# name comes from the session's identity (~/.claude/agent-identity/<sid>, written by briefing-watchman).
# English phrases always; Ukrainian ones when CCM_LANG_EXTRA contains "uk". Fail-open, silent when nothing matches.
eval "$(python3 "$(dirname "$(readlink -f "$0")")/../lib/ccm_conf.py" --shell 2>/dev/null)" || true
input=$(cat)
. "$(dirname "$(readlink -f "$0")")/../lib/ccm_compat.sh"   # ccm_json_str: BSD grep (macOS) has no -P
sid=$(printf '%s\n' "$input" | ccm_json_str session_id || true)
export HOOK_INPUT="$input" CCM_LANG_EXTRA="${CCM_LANG_EXTRA:-}"
python3 - <<'PY' || exit 0
import json, os, re, sys
try: p = json.loads(os.environ["HOOK_INPUT"]).get("prompt", "") or ""
except ValueError: sys.exit(1)
pats = [r"\bremind me\b", r"\bremind (?:us|him|her|them|the agent)\b", r"\bset (?:me |us )?(?:a |an |the )?(?:reminder|timer)\b",
        r"\b(?:add|create|make|put) (?:me )?(?:a |an )?reminder\b", r"\breminders? (?:for|at|in|on)\b", r"\bping me (?:at|in|on|tomorrow)\b"]
if "uk" in os.environ.get("CCM_LANG_EXTRA", ""):
    pats.append(r"(?<!\w)(?:нагадай|нагадаєш|нагадати мені|нагадуй|постав\w*\s+(?:собі\s+)?нагадування|нагадування (?:на|через|о))(?!\w)")
sys.exit(0 if re.search("|".join(pats), p, re.I) else 1)
PY
ident=""
[ -n "$sid" ] && [ -f "$HOME/.claude/agent-identity/$sid" ] && ident=$(basename "$(cat "$HOME/.claude/agent-identity/$sid")")
[ -n "$ident" ] || ident="--me"      # no named agent: a reminder for the person, shown at the next message in any chat
who="${CCM_HUMAN_NAME:-the user}"
dir="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
echo "⏰ [reminder] $who asks to be reminded. The mechanism: \`$dir/scripts/remind.py $ident <when> \"<what exactly, with context — you may not remember it later>\"\` — <when>: 15m · 2h · 3d · 18:30 · \"2026-10-09 10:00\". At that time it goes to $who's phone or screen when one is set up, and lands where the next message shows it. Don't say \"I'll remind you\" without running this command; in your reply give the time and the \"where it arrives\" line it printed. List: remind.py --list."
exit 0
