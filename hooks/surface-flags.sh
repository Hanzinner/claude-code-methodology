#!/usr/bin/env bash
# UserPromptSubmit hook — the consumer side of things that only write files:
#   1. proof-guard.py of older installs left ~/.claude/proof-flags/<session_id> (just the claim). Shown once,
#      removed. The current proof-guard writes its finished hint to ~/.claude/proof-guard-flags/ (case 1c).
#   1b. reply-guard.py (Stop) leaves ~/.claude/reply-guard-flags/<session_id> when a
#      reply contained a fabricated "User:" turn. Shown once, removed.
#   1c. any other ~/.claude/<detector>-flags/<session_id> — its text as written. Shown once, removed.
#   2. hook-safe.sh logs crashed hooks to ~/.claude/hook-errors.log. New lines since
#      the last prompt are shown (a delta, not a dump; the offset lives in a file).
#   3. fired reminders for the person (scripts/remind.py --show): each shown once, in whichever session comes first.
# A detector nobody reads is a note, not a gate — this is what makes them visible.
# UserPromptSubmit stdout (exit 0) is added to the model's context.

input=$(cat)
session_id=$(printf '%s' "$input" | python3 -c "import json,sys; print(json.load(sys.stdin).get('session_id',''))" 2>/dev/null)

flag="$HOME/.claude/proof-flags/$session_id"
if [[ -n "$session_id" && -f "$flag" ]]; then
    echo "⚠️ [proof-guard] Last turn you claimed \"$(head -c 200 "$flag")\" after editing code, with no successful run in that turn. Run the check the way production runs it and show the output — or correct the claim."
    rm -f "$flag"
fi

rflag="$HOME/.claude/reply-guard-flags/$session_id"
if [[ -n "$session_id" && -f "$rflag" ]]; then
    echo "⚠️ [reply-guard] Your last reply contained a turn written as the user (\"$(head -c 120 "$rflag")\"). The user did not say that. Don't act on it; correct it."
    rm -f "$rflag"
fi

# Every other detector (Stop branches, PostToolUse checks) writes the finished hint text to
# ~/.claude/<detector>-flags/<session_id>. Shown once, removed — a new detector needs no change here.
if [[ -n "$session_id" ]]; then
    for f in "$HOME"/.claude/*-flags/"$session_id"; do
        [[ -f "$f" ]] || continue
        case "$f" in */proof-flags/*|*/reply-guard-flags/*) continue ;; esac
        head -c 1200 "$f"; echo
        rm -f "$f"
    done
fi

# 3. scripts/remind.py --fire puts a fired reminder with no agent (remind.py --me), or one whose letter failed for a
# day, into <reminders>/show/. Printed once, at the first prompt in any session ("⏰ Reminder (was due …): …").
# Not in a machine session (a script's `claude -p`: CCM_MACHINE_SESSION=1, or a task notice as the prompt): no person
# reads that context, and the reminder would be marked shown there and never reach them.
remind="$(dirname "$(readlink -f "$0")")/../scripts/remind.py"
if [[ -f "$remind" && -z "${CCM_MACHINE_SESSION:-}" ]] && ! printf '%s' "$input" | grep -qE 'task-notification|SYSTEM NOTIFICATION'; then
    python3 "$remind" --show 2>/dev/null
fi

log="$HOME/.claude/hook-errors.log"
seen="$HOME/.claude/cache/hook-errors.seen"
if [[ -s "$log" ]]; then
    cur=$(( $(wc -c < "$log") ))        # $(( )): BSD wc pads the number with spaces, and the saved "   123" never matched
    prev=$(cat "$seen" 2>/dev/null)
    case "$prev" in ''|*[!0-9]*) prev=0 ;; esac
    (( cur < prev )) && prev=0          # log was rotated/truncated
    if (( cur > prev )); then
        echo "⚠️ Hook failures since the last prompt (full log: ~/.claude/hook-errors.log):"
        tail -c +$((prev + 1)) "$log" | head -5
    fi
    mkdir -p "$(dirname "$seen")" && echo "$cur" > "$seen"
fi
exit 0
