#!/usr/bin/env python3
"""remind delivery to the person: the phone bot when configured (sent once, never again on a retry), else a desktop
notification (Linux found the cron way, macOS, Windows), always the letter / the next-message path (--me -> shown once
by surface-flags.sh); the "where it arrives" line matches the configuration. RM=<path> tests another copy.
Sandbox: temp HOME, CCM_TEST=1, stand-ins for tg_reply.sh, notify-send, osascript, powershell, msg and uname on a
PATH of their own; no network, no real notification, nothing outside the temp dir."""
import json, os, shutil, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.join(HERE, "..")
RM = os.environ.get("RM", os.path.join(REPO, "scripts", "remind.py"))
SURFACE = os.path.join(REPO, "hooks", "surface-flags.sh")
TG_REAL = os.path.join(REPO, "addons", "mobile-bot", "scripts", "tg_reply.sh")
R = os.path.realpath(tempfile.mkdtemp(prefix="rm-deliv-test-"))
assert R and os.path.isdir(R)
AG = f"{R}/Agents"; os.makedirs(f"{AG}/Tester")
INBOX = f"{AG}/Tester/inbox.md"; open(INBOX, "w").write("# inbox\n\n## New\n\n## Done\n")
open(f"{AG}/Tester/briefing.md", "w").write("# t\n")
LOGS = f"{R}/stub-logs"; os.makedirs(LOGS)
T0 = int(time.mktime((2026, 10, 7, 10, 0, 0, 0, 0, -1)))
TOKEN = "".join(("1", "2", "3", ":", "x" * 6))   # built at run time: no literal that looks like a key
P = F = S = 0
START = time.monotonic()

STUBS = {   # written by Python, no shell heredoc: nothing in them is expanded at write time
    # TG_SPOOL=stay: the letter lies in the outbox (the bot is down); =move: a stand-in bot takes it to sent/ after 0.3 s
    "tg_reply.sh": ('#!/bin/sh\nprintf "ARGS:%s\\n" "$*" >> "$LOGS/tg.log"\ncat >> "$LOGS/tg.log"\nprintf "\\n" >> "$LOGS/tg.log"\n'
                    'n="$CCM_TG_OUTBOX/9$$_1.json"\nif [ -n "$TG_SPOOL" ]; then printf "{}" > "$n"; fi\n'
                    'if [ "$TG_SPOOL" = move ]; then mkdir -p "$CCM_TG_OUTBOX/sent"; (sleep 0.3; mv "$n" "$CCM_TG_OUTBOX/sent/") >/dev/null 2>&1 & fi\n'
                    'exit "${TG_RC:-0}"\n'),
    "notify-send": '#!/bin/sh\nprintf "notify|%s|%s|%s|%s\\n" "$*" "$DBUS_SESSION_BUS_ADDRESS" "$WAYLAND_DISPLAY" "$DISPLAY" >> "$LOGS/desk.log"\nexit "${DESK_RC:-0}"\n',
    "osascript": '#!/bin/sh\nprintf "osa|%s|%s\\n" "$REMIND_TITLE" "$REMIND_TEXT" >> "$LOGS/desk.log"\n',
    "powershell.exe": '#!/bin/sh\nprintf "ps|%s\\n" "$REMIND_TEXT" >> "$LOGS/desk.log"\nexit "${PS_RC:-0}"\n',
    "msg": '#!/bin/sh\nprintf "msg|%s\\n" "$*" >> "$LOGS/desk.log"\n',
    "uname": '#!/bin/sh\nprintf "%s\\n" "${STUB_UNAME:-Linux}"\n',
    "post.sh": '#!/bin/sh\nprintf -- "- [ ] %s\\n" "$2" >> "$AG/$1/inbox.md"\n',
    "post-bad.sh": '#!/bin/sh\necho busy >&2\nexit 7\n',
}
SRC = f"{R}/stub-src"; os.makedirs(SRC)
# the system tools the scripts need, nothing else: a real notify-send / osascript / powershell here can't leak in
SYS = f"{R}/sys"; os.makedirs(SYS)
for t in ("sh", "bash", "cat", "head", "tail", "wc", "grep", "python3", "date", "chmod", "mv", "mkdir", "readlink", "dirname",
          "basename", "sleep", "printf", "env", "tr", "sed", "cut", "rm", "ls"):
    w = shutil.which(t, path="/usr/bin:/bin")
    if w:
        os.symlink(w, f"{SYS}/{t}")
for n, body in STUBS.items():
    open(f"{SRC}/{n}", "w").write(body); os.chmod(f"{SRC}/{n}", 0o755)


def ok(n, c, o=""):
    global P, F
    if c: P += 1
    else: F += 1; print("FAIL:", n, str(o)[:400])


def scenario(name, tools=(), bot=None, runtime=()):
    """a fresh reminders dir, a PATH with only the named stand-ins (+ uname), optional bot env file and runtime dir"""
    s = f"{R}/{name}"; os.makedirs(f"{s}/bin"); os.makedirs(f"{s}/run"); os.makedirs(f"{s}/x11")
    for t in ("uname",) + tuple(tools):
        shutil.copy(f"{SRC}/{t}", f"{s}/bin/{t}")
    os.makedirs(f"{s}/sec"); os.makedirs(f"{s}/spool")
    if bot is not None:
        open(f"{s}/sec/mobile-bot.env", "w").write(bot)
    for f in runtime:
        open(f"{s}/run/{f}", "w").close()
    for f in ("tg.log", "desk.log"):
        open(f"{LOGS}/{f}", "w").close()
    return s


def run(s, *a, at=T0, tg=None, **env):
    base = {"HOME": f"{R}/home", "PATH": f"{s}/bin:{SYS}", "CCM_TEST": "1", "LOGS": LOGS, "AG": AG,
            "CLAUDE_METHODOLOGY_CONF": "/nonexistent", "CCM_AGENTS_DIR": AG, "REMIND_DIR": f"{s}/state",
            "REMIND_NOW": str(at), "REMIND_POST": f"{SRC}/post.sh", "REMIND_RESOLVE": f"{R}/no-such-resolver",
            "REMIND_TG_REPLY": tg or f"{SRC}/tg_reply.sh", "CCM_SECRETS_DIR": f"{s}/sec", "CCM_TG_OUTBOX": f"{s}/spool",
            "XDG_RUNTIME_DIR": f"{s}/run", "REMIND_X11_DIR": f"{s}/x11", "CCM_HUMAN_NAME": "Sam", "REMIND_SPOOL_WAIT": "4"}
    r = subprocess.run([sys.executable, RM, *a], capture_output=True, text=True, env={**base, **env})
    return r.returncode, r.stdout + r.stderr


def hook(s, inp='{"session_id":"s1"}', **extra):
    env = {**extra, "HOME": f"{R}/home", "PATH": f"{s}/bin:{SYS}", "CCM_TEST": "1", "CLAUDE_METHODOLOGY_CONF": "/nonexistent",
           "REMIND_DIR": f"{s}/state", "CCM_HUMAN_NAME": "Sam"}
    r = subprocess.run(["bash", SURFACE], input=inp, capture_output=True, text=True, env=env)
    return r.stdout + r.stderr


def tg_calls(): return open(f"{LOGS}/tg.log").read().count("ARGS:")
def desk(): return open(f"{LOGS}/desk.log").read()
def done(s): return [json.load(open(f"{s}/state/done/{f}")) for f in sorted(os.listdir(f"{s}/state/done"))] if os.path.isdir(f"{s}/state/done") else []
def rlog(s): return open(f"{s}/state/remind.log").read() if os.path.isfile(f"{s}/state/remind.log") else ""
def inbox(): return open(INBOX, encoding="utf-8").read()


BOT = f"TELEGRAM_BOT_TOKEN={TOKEN}\nALLOWED_TG_USERS=42\n"
os.makedirs(f"{R}/home")

# 1. the bot is configured: sent once; a retry of the refused letter does not send it again
s = scenario("bot", tools=("notify-send",), bot=BOT, runtime=("bus", "wayland-0"))
rc, o = run(s, "Tester", "15m", "check the deploy")
ok("bot configured -> the line says the phone", rc == 0 and "will arrive on your phone" in o and "Tester's inbox" in o, o)
rc, o = run(s, "--fire", at=T0 + 930, REMIND_POST=f"{SRC}/post-bad.sh", TG_SPOOL="move")
ok("fire with the letter refused -> the phone got it once", tg_calls() == 1 and "ARGS:--reminder Tester" in open(f"{LOGS}/tg.log").read()
   and "check the deploy" in open(f"{LOGS}/tg.log").read(), open(f"{LOGS}/tg.log").read())
ok("the phone worked -> no desktop notification", desk() == "", desk())
run(s, "--fire", at=T0 + 990, REMIND_POST=f"{SRC}/post-bad.sh", TG_SPOOL="move")
rc, o = run(s, "--fire", at=T0 + 1050, TG_SPOOL="move")
ok("two retries later the letter lands; the phone still got it once", tg_calls() == 1 and inbox().count("check the deploy") == 1 and rc == 0, o)
d = done(s)
ok("the record says the phone worked (the bot took it out of the outbox)", len(d) == 1 and d[0]["live"]["channel"] == "phone"
   and d[0]["live"]["tried"]["phone"] == "ok" and d[0]["live"]["confirmed"] is True, d)
ok("the log names the channel", "LIVE" in rlog(s) and "-> phone" in rlog(s), rlog(s))

# 2. the env file without a token is not a configured bot
s = scenario("bot-notoken", bot="".join(("TELEGRAM_BOT", "_TOKEN=", "\n", "ALLOWED_TG_USERS=42\n")))
rc, o = run(s, "Tester", "15m", "x")
ok("env file without a token -> not the phone", rc == 0 and "will arrive on your phone" not in o and "next time you write to Tester" in o, o)

# 3. no bot, a desktop: notify-send found the cron way (no DISPLAY, the bus and a wayland socket in the runtime dir)
s = scenario("desk", tools=("notify-send",), runtime=("bus", "wayland-0", "wayland-0.lock"))
rc, o = run(s, "Tester", "15m", "stretch")
ok("no bot + desktop -> the line says this computer's screen", "will show on this computer's screen" in o, o)
run(s, "--fire", at=T0 + 930, REMIND_POST=f"{SRC}/post-bad.sh"); run(s, "--fire", at=T0 + 990)
ok("desktop shown once, with the bus and the wayland display found", desk().count("notify|") == 1 and f"unix:path={s}/run/bus" in desk()
   and "|wayland-0|" in desk() and "stretch" in desk(), desk())
ok("no phone call without a bot", tg_calls() == 0)
ok("the record: desktop ok, phone skipped", done(s)[0]["live"]["channel"] == "desktop" and done(s)[0]["live"]["tried"]["phone"].startswith("skipped"), done(s))
s = scenario("desk-x11", tools=("notify-send",), runtime=("bus",))
open(f"{s}/x11/X0", "w").close()
run(s, "Tester", "15m", "x11"); run(s, "--fire", at=T0 + 930)
ok("an X socket -> DISPLAY=:0", "notify|" in desk() and desk().rstrip().endswith("|:0"), desk())
s = scenario("desk-nobus", tools=("notify-send",))
rc, o = run(s, "Tester", "15m", "y")
ok("notify-send but no session bus (cron, no graphical login) -> not the screen", "screen" not in o, o)

# 4. the bot send fails -> the desktop; the log says why
s = scenario("bot-fails", tools=("notify-send",), bot=BOT, runtime=("bus", "wayland-0"))
run(s, "Tester", "15m", "fallback"); run(s, "--fire", at=T0 + 930, TG_RC="2")
ok("phone refused -> desktop shown; the log has the phone failure", "fallback" in desk() and "phone: failed: rc=2" in rlog(s)
   and done(s)[0]["live"]["channel"] == "desktop", rlog(s))

# 5. the bot looks stopped (old letters lie in its outbox) -> the desktop as well
s = scenario("bot-stalled", tools=("notify-send",), bot=BOT, runtime=("bus", "wayland-0"))
open(f"{s}/spool/1_1.json", "w").write("{}"); os.utime(f"{s}/spool/1_1.json", (T0, T0))
run(s, "Tester", "15m", "stalled"); run(s, "--fire", at=T0 + 930)
ok("stale outbox -> queued AND shown on the desktop", tg_calls() == 1 and "stalled" in desk() and "the bot looks stopped" in rlog(s), rlog(s))

# 6. nothing available, no agent: the next message shows it once
s = scenario("none")
rc, o = run(s, "--me", "15m", "call the bank")
ok("nothing configured, --me -> 'next time you write here'", rc == 0 and "you'll see it the next time you write here" in o and "for you" in o, o)
rc, o = run(s, "--list"); ok("--list shows (you)", "(you): call the bank" in o, o)
rc, o = run(s, "--fire", at=T0 + 930)
ok("fire: no channel -> a show file, rc 0", rc == 0 and len(os.listdir(f"{s}/state/show")) == 1, o)
ok("the log says which channels were skipped and why", "phone: skipped: no phone bot" in rlog(s) and "desktop: skipped: notify-send not found" in rlog(s), rlog(s))
o1 = hook(s); o2 = hook(s)
ok("the next prompt prints it once", "⏰ Reminder (was due 07.10 10:15): call the bank" in o1 and "Sam" in o1, o1)
ok("the prompt after that does not", "call the bank" not in o2, o2)
ok("the show file moved to shown/", not os.listdir(f"{s}/state/show") and len(os.listdir(f"{s}/state/shown")) == 1)

# 7. agent-addressed, nothing available: the inbox letter as before, nothing in show/
s = scenario("agent-none")
rc, o = run(s, "Tester", "15m", "agent only")
ok("agent, nothing configured -> 'next time you write to Tester'", "you'll see it the next time you write to Tester" in o, o)
run(s, "--fire", at=T0 + 930)
ok("agent reminder -> a letter in its inbox, nothing in show/", "agent only" in inbox() and not os.path.isdir(f"{s}/state/show"), inbox())

# 8. macOS by uname
s = scenario("mac", tools=("osascript",))
rc, o = run(s, "--me", "15m", "mac text", STUB_UNAME="Darwin")
ok("macOS + osascript -> the screen", "this computer's screen" in o, o)
run(s, "--fire", at=T0 + 930, STUB_UNAME="Darwin")
ok("osascript got the text in its environment", "osa|⏰ Reminder|mac text" in desk(), desk())
s = scenario("mac-none")
rc, o = run(s, "--me", "15m", "x", STUB_UNAME="Darwin")
ok("macOS without osascript -> next message only", "next time you write here" in o, o)

# 9. Windows (Git Bash) by uname: a toast; a failed toast -> msg
s = scenario("win", tools=("powershell.exe", "msg"))
rc, o = run(s, "Tester", "15m", "win text", STUB_UNAME="MINGW64_NT-10.0-26100")
ok("Windows + powershell -> the screen", "this computer's screen" in o, o)
run(s, "--fire", at=T0 + 930, STUB_UNAME="MINGW64_NT-10.0-26100")
ok("powershell toast got the text", "ps|win text" in desk() and "msg|" not in desk(), desk())
s = scenario("win-msg", tools=("powershell.exe", "msg"))
run(s, "Tester", "15m", "via msg", STUB_UNAME="MSYS_NT-10.0")
run(s, "--fire", at=T0 + 930, STUB_UNAME="MSYS_NT-10.0", PS_RC="1", USERNAME="sam")
ok("toast failed -> msg to the user", "msg|sam ⏰ Reminder · Tester: via msg" in desk() and done(s)[0]["live"]["channel"] == "desktop", desk())

# 10. a letter refused for a day -> the next-message path still shows it
s = scenario("giveup")
run(s, "Tester", "10m", "never delivered")
run(s, "--fire", at=T0 + 700, REMIND_POST=f"{SRC}/post-bad.sh")
run(s, "--fire", at=T0 + 700 + 86500, REMIND_POST=f"{SRC}/post-bad.sh")
ok("gave up after a day -> failed/ and shown at the next message", os.listdir(f"{s}/state/failed") and "never delivered" in hook(s))

# 12. the bot is down: the letter just queued is still in the outbox after the wait -> "queued, not sent", the desktop too
s = scenario("bot-down", tools=("notify-send",), bot=BOT, runtime=("bus", "wayland-0"))
run(s, "Tester", "15m", "bot is down"); run(s, "--fire", at=T0 + 930, TG_SPOOL="stay", REMIND_SPOOL_WAIT="1")
r0 = done(s)[0]["live"]
ok("bot down -> phone 'queued, not sent', desktop shown, channel desktop", tg_calls() == 1 and "bot is down" in desk()
   and r0["tried"]["phone"].startswith("queued, not sent") and r0["channel"] == "desktop", r0)

# 13. the bot under its own account: the secrets dir is 0700 and someone else's -> still the phone
if hasattr(os, "geteuid") and os.geteuid() != 0:
    s = scenario("bot-own-account", bot=BOT)
    os.chmod(f"{s}/sec", 0)
    rc, o = run(s, "--me", "15m", "own account")
    ok("secrets dir not searchable (the bot's own account) -> still configured: the phone", "will arrive on your phone" in o, o)
    run(s, "--fire", at=T0 + 930, TG_SPOOL="move")
    ok("... and the phone is used", tg_calls() == 1 and done(s)[0]["live"]["channel"] == "phone", done(s))
    os.chmod(f"{s}/sec", 0o700)
    s = scenario("bot-file-0", bot=BOT); os.chmod(f"{s}/sec/mobile-bot.env", 0)
    ok("env file unreadable (0600 of the bot's account) -> the phone", "will arrive on your phone" in run(s, "--me", "15m", "x")[1])
    os.chmod(f"{s}/sec/mobile-bot.env", 0o600)
else:   # root opens any dir, Windows has no 0700: the case can't be made here
    S += 1; print("SKIP: the bot's own account (needs a non-root POSIX user)")
s = scenario("bot-nofile")
ok("no env file at all -> not the phone", "will arrive on your phone" not in run(s, "--me", "15m", "x")[1])

# 14. REMIND_TG_REPLY="" switches the phone off even with the bot configured
s = scenario("tg-off", bot=BOT)
rc, o = run(s, "--me", "15m", "x", REMIND_TG_REPLY="")
ok("REMIND_TG_REPLY empty -> not the phone", "will arrive on your phone" not in o and "next time you write here" in o, o)

# 15. a machine session (a script's claude -p) does not take the reminder; the person's next prompt does
s = scenario("machine")
run(s, "--me", "15m", "for the person"); run(s, "--fire", at=T0 + 930)
o1 = hook(s, CCM_MACHINE_SESSION="1")
ok("CCM_MACHINE_SESSION=1 -> not shown, still pending", "for the person" not in o1 and len(os.listdir(f"{s}/state/show")) == 1, o1)
o2 = hook(s, inp='{"session_id":"s2","prompt":"<task-notification>done</task-notification>"}')
ok("a task notice as the prompt -> not shown, still pending", "for the person" not in o2 and len(os.listdir(f"{s}/state/show")) == 1, o2)
o3 = hook(s)
ok("then the person's prompt shows it", "for the person" in o3, o3)

# 16. what is claimed: Linux notify-send is confirmed, macOS / Windows are best effort
s = scenario("claim-linux", tools=("notify-send",), runtime=("bus", "wayland-0"))
run(s, "--me", "15m", "linux shown"); run(s, "--fire", at=T0 + 930)
ok("Linux notify-send rc 0 -> --show says it was shown on the screen", "(it was also shown on the screen)" in hook(s))
s = scenario("claim-mac", tools=("osascript",))
rc, o = run(s, "--me", "15m", "mac maybe", STUB_UNAME="Darwin")
ok("macOS: the line says best effort, the next message is the promise", "should also pop up" in o and "best effort" in o
   and "next time you write here" in o and "will show" not in o, o)
run(s, "--fire", at=T0 + 930, STUB_UNAME="Darwin")
lv = done(s)[0]["live"]; sh = hook(s)
ok("macOS: recorded as not confirmable, --show claims nothing", lv["confirmed"] is False and "not confirmable" in lv["tried"]["desktop"]
   and "mac maybe" in sh and "shown on the screen" not in sh, (lv, sh))
s = scenario("claim-win", tools=("powershell.exe",))
rc, o = run(s, "Tester", "15m", "win maybe", STUB_UNAME="MINGW64_NT-10.0")
ok("Windows: best effort, the inbox letter is the promise", "should also pop up" in o and "Tester's inbox" in o, o)

# 11. the real tg_reply.sh --reminder: a JSON the bot sends privately, no agent folder needed
s = scenario("tg-real", bot=BOT)
p = subprocess.run(["bash", TG_REAL, "--reminder"], input="call the bank", capture_output=True, text=True,
                   env={"HOME": f"{R}/home", "PATH": SYS, "CLAUDE_METHODOLOGY_CONF": "/nonexistent",
                        "CCM_TG_OUTBOX": f"{s}/spool", "CCM_AGENTS_DIR": AG})
fs = [f for f in os.listdir(f"{s}/spool") if f.endswith(".json")]
item = json.load(open(f"{s}/spool/{fs[0]}")) if fs else {}
ok("tg_reply.sh --reminder -> kind reminder, private, empty label", p.returncode == 0 and item.get("kind") == "reminder"
   and item.get("private") is True and item.get("agent") == "" and item.get("text") == "call the bank", p.stderr + str(item))
p = subprocess.run(["bash", TG_REAL, "--reminder", "../x"], input="x", capture_output=True, text=True,
                   env={"HOME": f"{R}/home", "PATH": "/usr/bin:/bin", "CLAUDE_METHODOLOGY_CONF": "/nonexistent", "CCM_TG_OUTBOX": f"{s}/spool"})
ok("tg_reply.sh --reminder with a path-like label -> refused", p.returncode == 2)
# BSD date (stock macOS) has no %N: a stand-in that prints it literally, as BSD date does. The name must still be the
# one the bot sends (<digits>_<digits>.json); a "...N_123.json" was skipped by the bot and lay in the outbox forever.
s = scenario("tg-bsd-date", bot=BOT)
open(f"{s}/bin/date", "w").write('#!/bin/sh\ncase "$*" in *%N*) echo 1764000000N ;; *) exec ' + (shutil.which("date", path="/usr/bin:/bin") or "/bin/date") + ' "$@" ;; esac\n')
os.chmod(f"{s}/bin/date", 0o755)
p = subprocess.run(["bash", TG_REAL, "--reminder"], input="bsd", capture_output=True, text=True,
                   env={"HOME": f"{R}/home", "PATH": f"{s}/bin:{SYS}", "CLAUDE_METHODOLOGY_CONF": "/nonexistent", "CCM_TG_OUTBOX": f"{s}/spool"})
names = [f for f in os.listdir(f"{s}/spool") if f.endswith(".json")]
ok("tg_reply.sh under BSD date semantics: the spool name is still <digits>_<digits>.json", p.returncode == 0 and len(names) == 1
   and __import__("re").match(r"^\d+_\d+\.json$", names[0]) is not None, (p.stderr, names))
# remind.py through the real tg_reply.sh
run(s, "Tester", "15m", "through the real script", tg=TG_REAL); run(s, "--fire", at=T0 + 930, tg=TG_REAL, REMIND_SPOOL_WAIT="1")
items = [json.load(open(f"{s}/spool/{f}")) for f in os.listdir(f"{s}/spool") if f.endswith(".json")]
ok("remind.py -> the real tg_reply.sh -> a reminder JSON labelled with the agent", any(i.get("agent") == "Tester" and i.get("kind") == "reminder"
   and i.get("text") == "through the real script" for i in items), items)

took = time.monotonic() - START
ok(f"the whole test stays quick ({took:.0f} s < 120 s): it runs 4-parallel inside home-isolation-test.sh under CI's 300 s", took < 120)
shutil.rmtree(R, ignore_errors=True)
print(f"remind delivery: {P} pass, {F} fail" + (f", {S} skip" if S else "")); raise SystemExit(1 if F else 0)
