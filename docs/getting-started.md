# Getting started — after the install

What to do once `./install.sh` has finished and `./check-install.py` says "0 missing or broken".
For a person, not for the agent. Each step says what you do and what you will see.

## 1. The first day

1. **Restart Claude Code.** A running session doesn't pick up new hooks.
2. **`~/.claude/CLAUDE.md` is the rule set your agent works by.** The installing agent told you what is in
   it; add or change anything there whenever you like. An update never overwrites your edits (you get
   `CLAUDE.md.new` next to it).
3. **Check `~/.claude/methodology.conf`.** The installer asked for your name, working folder and time zone;
   the hints agents read use them ("ask <your name>"). Change a line and it applies on the next prompt.
   Installed with `--project <dir>`: the file is `<dir>/.claude/methodology.conf`, and the working folder is
   `~/claude-workspace/<dir's name>`, outside your repo, so none of it lands in your commits.
4. **Optional accounts** — web search (Tavily/Exa), offsite backup, the phone bot: [`accounts.md`](accounts.md)
   lists where to sign up, what is free and which file each key goes into. Nothing else depends on them.
5. **Work as usual.** Section 2 says what changed and why.

## 2. What your agent can do now, and why

Each line: the problem you would otherwise have, what changed, how to use it.

- **Its memory doesn't fill up with guesses and stale notes.** Claude Code remembers you between chats on its own: it
  writes notes and loads their index into every chat. Left alone, that memory collects guesses written down as facts
  and notes that went out of date. Here, once a week, the agent is shown duplicates, broken links and month-old
  unchecked guesses to re-check or delete. Stricter, if you want it: `hooks/memory-write-gate.py` (off by default)
  refuses any note that doesn't say where the fact came from and how sure it is. Say "remember that I …" as usual; `/audit` sweeps everything.
- **Long work doesn't get lost.** When a chat gets very long, Claude Code compresses it and the details are
  gone. Type **`/recap`** before that happens: what is worth keeping goes to memory first. Keep one long chat
  per topic rather than a new chat each time: the working context of a task lives in its chat.
- **It can't say "done" without checking.** An agent will happily say "fixed" without running anything. Now,
  after it edits code, it can't finish the reply with "done" until it has run something that shows the result.
- **It won't break the machine.** Commands that have killed sessions or a whole system before (`pkill -f`,
  deleting system files) are refused.
- **It knows how long you were away.** Every message you send carries the time and the gap since your last
  one, so it doesn't pick up mid-sentence a thing you left three days ago.
- **It writes so you can follow.** An abbreviation it didn't explain, a price or a law without a source, a
  reply that just restates your view back to you: the next reply gets a reminder to fix it.
- **It stops going in circles.** Three failed commands in a row: it is told to stop and look the thing up.
- **It learns from its mistakes.** A mistake it made and fixed goes into a journal (the `CCM_MISTAKES` line of
  `methodology.conf`); three of the same kind mean a mechanism is needed, not a louder rule. Lessons about a
  kind of code (`~/.claude/code-pitfalls/`) are shown to it before it edits that kind of code again.
- **It doesn't send you to rest.** No "shall we stop for today?" at the end of a reply.

**Commands for when you need them:**

- **`/grill`** — before an important decision: it looks for the holes in your plan instead of praising it.
- **`/dossier`** — before a meeting or a deal: it researches a company or a person and tests what you believe
  about them, including looking for evidence against it.
- **`/pulse`** — what people have been saying about a topic lately (Reddit, Hacker News, the web).
- **`/audit`** — once a month or so: months of rules and notes pile up, some contradict each other, some are
  out of date. It finds them.
- **`/edit`** — break a video down by scenes and editing choices.
- **`/verify`** (or "check it with a subagent") — after your agent changed code: a cheaper model runs the tests, and
  the agent may say "done" only with that proof. Running tests no longer eats the quota of the expensive model.
- **`/quality-loop`** (or "loop until clean") — before merging a branch: tests, linters, two independent reviews,
  then every finding fixed, each with a test that fails without the fix, round after round until a review comes back
  clean. **`/fix-findings`** is its fixing half, for findings you already have.
- **`/decision-log`** — every call the agent makes on its own during a task lands in a table at the end, with what
  else it considered; quote a row back to flip it.
- **`/tldr`** — the shortest possible replies for the rest of the chat (`/tldr off` to stop).
- **`/update`** (or just "update the system") — gets the new version, tells you in plain words what is new, installs it
  and checks it.

## 3. If something gets in your way

| You see | What it is | To change it |
|---|---|---|
| `[now: … \| gap since previous: …]` at the top of your messages | the time line above | — |
| A refused command | a gate: that command caused real damage before | intended |
| It won't say "done" after a code edit | proof-guard | `PROOF_GUARD_BLOCK=0` in `methodology.conf` makes it a hint |
| A hint about an abbreviation, a source, restating your view | checks on the finished reply; they flag, nothing is blocked | add terms you know to `CCM_GLOSSARY` |
| A line "hook failures since the last prompt" | a mechanism crashed; nothing was blocked, the error is in `~/.claude/hook-errors.log` | read the log line |

To turn one mechanism off: remove its line from `~/.claude/settings.json` (hooks) or from
`~/.claude/hooks/stop-dispatch.sh` (the checks on finished replies). An update puts our lines back, so
keep a note, or leave the line and empty its list in `methodology.conf` where it has one.

## 4. More than one agent

An agent is a helper for one narrow area: its own chat (one long chat is the normal way to work with it), folder,
briefing, notes and to-do list.

What it gives you in practice:

1. **Agents get work done between themselves while you do something else.** You tell one agent "pass this to
   the developer". It writes a letter to that agent's inbox; the developer does the work and writes back; the
   first agent checks the result and tells you it is done. You said one sentence: you never opened the second
   chat and never copied anything from one to the other. An agent with an alarm wakes up on a letter by itself,
   so this goes on while you are away.
2. **Each agent is a specialist in its area and only its area.** Its briefing says what it owns and how you want
   that work done, and every correction you make goes there. So it gets better at its job week by week: you
   correct it once, and it stays corrected. A rule for your accounting agent never turns up in your travel
   planning, and the shared memory stays short instead of filling with narrow lessons from every topic.
3. **What it knows lives in files, not in the chat.** Your clients, how you like a report, what was decided last
   month: when the long chat gets compressed, the agent still knows its role and its rules, because they are in
   its briefing and memory.
4. **You don't keep anything in your head.** Each agent keeps its own to-do list and works through it; come
   back after a week and it tells you what is still open. With ten agents you track nothing yourself.
5. **You don't make technical decisions.** Which library, how to structure it, how to test it: the agent decides
   and does it. What reaches you is only what is yours to decide (taste, priority, anything that can't be undone),
   one line each, in one file per agent.

One chat is enough for one question or one small thing. Agents pay off once several areas run at once, or one
area is big enough for a team (a lead, a developer, testing).

The installer has
already put the shared files into your working folder (`CCM_WORKSPACE`): `AGENTS.md` (the registry),
`MISTAKES.md` (one mistakes journal for all agents), `LIBRARY.md` (the catalog of mechanisms),
`CODING-STANDARD.md` (the rules for agents that write code), `Agents/_example-agent/` (the template) and four briefings for the agents that keep the system itself running: `_coordinator-example` (your main chat), `_method-example` (the rules), `_technic-example` (the machine and the system's code), `_archivist-example` (registry, mistakes review). Ask your agent which to start with. Files you already had are not touched.

1. **Create an agent:** in any chat, type **`/register-as <Name>`** (letters, digits, `-`, `_`). It copies the
   template to `Agents/<Name>/` (briefing, inbox, the agent's own todo, your todo for it) and adds a row to
   `AGENTS.md`. Running it again for the same name changes nothing.
2. **Say what it owns.** After the first real conversation the agent fills `briefing.md`: its role in one line,
   what it owns, what it doesn't touch, where its tasks come from. Check the registry row. Ownership is the part
   that matters: two agents owning one file is how work gets lost. An agent that writes code also reads
   `CODING-STANDARD.md` and confirms it in its briefing (`Standard: v<N> read <date>`); with the file listed in its
   `.watchlist`, it is shown what changed whenever the standard gets a new version.
3. **Open it:** start a new chat whose **first message is just the agent's name** (`Docs`, `docs-agent`, `Docs v2`
   all work). From then on that chat is that agent: on every message it is shown its briefing again when the
   briefing has changed, and the letters in its inbox that are still open. You never paste a briefing by hand.
   Want to call it by another word? Put it on a line in `Agents/<Name>/.aliases`.
   To rename an agent: `scripts/rename_agent.sh <old> <new>` shows the plan, the same with `--apply` does it (folder,
   registry, the team's briefings; history is not rewritten, the old name keeps working). Then restart its chat.
   One agent = one chat. Don't start a second session of the same agent in the background to "listen": it acts
   where you can't see it, and the chat you talk to stays silent.
   A briefing holds what stays true (role, ownership, rules). Anything that changes on its own (who is busy, what
   version, what is next) goes to git, a log or a queue, and the briefing only says where to look: written state
   goes stale within hours, and the watchman keeps delivering it.
4. **Agents pass work to each other, not through you.** Each agent has an inbox. Any agent (or you) drops a letter there:
   `scripts/inbox_post.sh <Name> "<text>"`. The receiver sees open letters on every message it gets, and one that
   arrives while it is mid-task right after its current step; it does the thing, or moves it to its to-do list,
   and closes the letter (`scripts/inbox_done.sh`). Writing into someone else's inbox by hand is refused, so a
   letter can't get garbled or lost. You can give an agent a task the same way without opening its chat.
   Two helpers keep letters honest and moving: a number in a letter ("21/21 pass") has to be in what the agent
   actually ran, or it is told to check before sending; and an urgent letter that a live agent has not picked up
   tells its sender to wake that agent.
5. **What needs you is in one place.** Each agent keeps a `human-TODO.md` in its folder: only what only you can decide (taste, product, priority,
   anything that can't be undone), one line each. The rest it decides and does itself. How agents filter what
   reaches you: [`po-interface.md`](po-interface.md).
6. **Reminders.** "Remind me at 18:30 to …" — the agent runs `scripts/remind.py`, and at that time the reminder comes
   to you: on your phone if the mobile bot is set up, else as a notification on this computer's screen, and always
   at your next message (a letter in the agent's inbox, or with no named agent `remind.py --me`, shown in whichever
   chat you write to first). When it sets one, the agent tells you which of these it will be. An agent that promises
   "I'll get back to it" without setting one is flagged.
7. **Agents that work without you prodding** (off until you name them at the end of `methodology.conf`, section
   "several agents"): they pick up letters and their to-do list without you writing to them.
   `CCM_WORK_GUARD_AGENTS` (a file, one agent name per line): these agents can't end a reply while letters are
   unprocessed or their to-do has open items (unless the reply says `STATE: waiting for …`), and they leave an
   alarm running (`scripts/inbox_wait.sh`), so a new letter wakes the chat by itself.
   `CCM_STATUS_GUARD_AGENTS`: these agents can't tell you "story X is done / waiting for you" without checking first.
8. **When a project needs a team** (a lead agent, developers, QA): `scripts/new_project.sh --own-repo <Name>` (a code project
   with its own git repo) or `--no-code <Name>` (a folder in the shared one) creates the project files (roadmap,
   blockers, release settings) and the agents `<Name>-HQ` (the lead) and `<Name>-Dev`; [`project-work.md`](project-work.md) is the standard the team follows,
   [`dev-methodology.md`](dev-methodology.md) is what the agent that starts a project does. The release queue (a separate system
   user merges into the main branch only after the tests pass; Linux, root) and the git wrapper (blocks
   history-destroying commands in the shared folder) are installed by default; without root the release queue's
   `sudo` line is in the installer's "Still needed from you". Not wanted: `./install.sh --without-releaser`,
   `./install.sh --without-git-guard`.

## 5. What looks after the system (upkeep)

Runs from the crontab block the installer added; nothing to start by hand.

- **The supervisor** (every 15 min) runs 20 checks of whether the mechanisms still do their job: hooks present
  and not timing out, the watchman alive, reminders delivered, an agent not stuck on an API error. What is red
  is in `~/.claude/supervisor/summary.json`; the two that need you (an agent can't answer after your message; a cut-off
  write left empty objects in git) appear as one line at the top of your next message to any agent. After the machine was off,
  the "nothing updated for N minutes" checks stay quiet until they can be judged again.
- **Who fixes it:** by default nobody gets a letter — findings stay in files. Put an agent's name into the
  "upkeep and supervision" keys at the end of `methodology.conf` (`CCM_INFRA_AGENT`, `CCM_MISTAKES_KEEPER`,
  …) and that agent gets the finding in its inbox. The weekly mistakes-journal review, for example, tells its
  keeper which kind of mistake repeated three times and needs a mechanism.
- **Your quota:** `scripts/quota_status.py` shows how much of your plan is used (it asks Anthropic with your
  own login, read only); a daily token report is written to a file, not sent anywhere.
- **A copy of your chats:** every night at 03:10 the Claude Code transcripts are copied to
  `~/.claude-backups/<date>/` (unchanged files share disk space). Nothing is deleted unless you enabled cleanup,
  then copies older than a year. The supervisor turns red if the copy is older than a day.
  When your working folder is a git repo of its own, it is also committed every night at 04:00 (the installer sets
  it up then; `--without-git-snapshot` leaves it out). Not a repo yet: `git init` there and run `./install.sh` again.
- **History of the mechanisms' code:** every 10 minutes the installed hooks and scripts are committed into a
  separate git (`~/.claude/mech.git`), so "what changed in this gate since yesterday" has an answer.
- **Publishing a repo:** `scripts/public_gate.sh <dir>` refuses a push to anywhere public if the repo or any
  commit in its history has a secret, a name from `CCM_PUBLIC_GATE_NAMES`, an internal swarm file (inbox,
  briefing, mistakes journal) or Cyrillic text. The last two are defaults for a private swarm: for a repo that
  ships such files on purpose, set `CCM_PUBLIC_GATE_CYRILLIC=0` or narrow `CCM_PUBLIC_GATE_INTERNAL`.
- **Spends a model's quota, so off by default:** daily memory consolidation and correction stats — the installer
  asks (default No), or `./install.sh --with-consolidation`.

## 6. Keeping it up to date

Tell your agent **"update the system"** (`/update`): it pulls the new version, tells you what is new, installs it the
way you installed it and checks it. By hand: `cd ~/claude-code-methodology && git pull && ./install.sh`, then
`./check-install.py --user`.
Your memory, lessons, permissions, model, own hooks and `CLAUDE.md` edits are kept; anything replaced is
backed up next to itself as `*.bak-<time>` (skills under `~/.claude/.methodology-installed/backups/`, so
Claude Code doesn't load a copy as a second skill). Chats and history are never touched.
Nothing that deletes files runs unless you enabled it (`--enable-cleanup`, or "y" when the installer asks).
To take it all out again: `./install.sh --uninstall --user` (everything of ours goes to the trash folder; your
memory, settings, lessons, workspace and secrets stay).
