---
name: update
description: Update the installed methodology (hooks, rules, scripts, skills) from its git repo, tell the person in plain words what is new, reinstall the same way, merge CLAUDE.md if needed, check. Use when the user says "/update", "update the system", "update yourself", "pull the new version" (in any language). Not for updating Claude Code itself (that is `claude update`).
---

# update

The person wants the new version of the system they installed. Do the whole thing; they should only have to read
what is new and restart.

If the person only said "update" and it is not clear whether they mean this system or Claude Code itself, ask one
line: "the system (rules, hooks, commands) or Claude Code itself?". Claude Code itself: `claude update`.

## Steps

1. **Where it came from.** Read `~/.claude/.methodology-installed/source` (for a project install:
   `<project>/.claude/.methodology-installed/source`): `repo=` (the clone), `commit=` (the installed version),
   `scope=` (`user` or `project`), `project=`. No file (installed before this command existed): the repo is
   `~/claude-code-methodology`, the installed version is that clone's current `HEAD`, scope `user`.
2. **Get the new version.** In the repo: `git pull --ff-only`. If it refuses (local changes, a diverged
   branch), stop and show the person the message; do not reset or stash anything yourself. If it refuses because the histories diverged ("forced update" in the fetch, or git asks who you are to make a
   merge): the repo's history was rewritten once (a clone from before 2026-11-16). Check `git status --short` is
   empty and `git log origin/main..HEAD` holds no commits of the person's own; then tell them in one line that the
   copy will be reset to the new version and nothing of theirs is in it, and on their "yes" run
   `git reset --hard origin/main`. Local changes or own commits: stop and show them. Never install from a second, temporary clone instead: the install records where it came from, and the next update looks there.
   Nothing new (`HEAD` equals the installed commit) → say "already up to date" and stop.
3. **What is new, for a person.** `git log --format='%s%n%b' <installed commit>..HEAD` and
   `git diff <installed commit>..HEAD -- docs/getting-started.md README.md`. Tell the person only what changes
   something for them, at most about seven lines, each as the problem it removes, then what it does, then how to
   use it; a tool's name only after that. Skip internal fixes, tests and refactoring, or sum them up in one line
   ("plus N fixes inside"). A new optional add-on: say what they would get from it and the flag, and ask whether
   they want it.
   **No `source` file in step 1** (installed before this command existed): the person most likely never heard what
   the system does. After the install (step 5), give them the full tour instead of "what is new": read
   `docs/getting-started.md` sections 2, 4 and 5 and tell them what the system now does for them, each thing as what
   it gives in practice, with an example from what they actually do; for agents (section 4) start with agents getting
   work done between themselves, then each agent being a specialist in its own area. Then offer to create their
   first agent.
4. **Parts the person does not have.** The installer keeps the parts they had: `.methodology-installed/parts` (next
   to `source`) has one line per part, and a part marked `off` stays out on a re-run. Before installing, name each
   part they do not have yet: the `off` lines, and every part `./install.sh --help` lists that is not in the file
   (new in this version; with no `parts` file, every part whose folder is not in the install dir). One line each:
   what it gives them in practice. Ask; add `--with-<part>` only for a "yes". Never add a part without one.
5. **Install the same way.** `./install.sh --user` (or `--project <dir>` from step 1), plus any `--with-<part>` the
   person just said yes to. It keeps their memory, settings, own hooks, CLAUDE.md edits and the parts they left out.
6. **Check.** `./check-install.py --user` (or `--project <dir>`). Not done until it ends with
   "0 missing or broken"; fix and re-run.
7. **CLAUDE.md.** If the install left `CLAUDE.md.new` and `CLAUDE.md.changes` next to the person's own
   `CLAUDE.md`, merge by meaning: keep everything of theirs, add what is new in `CLAUDE.md.changes`, ask one line
   about each new rule that contradicts theirs. Then mark it merged as the installer said
   (`mv CLAUDE.md.new .methodology-installed/CLAUDE.md.base`) and run the check again.
8. **Tell them to restart Claude Code**: a running session does not pick up new hooks.

Never delete or move anything in `~/.claude` yourself beyond step 7. Keys never go into the chat.
