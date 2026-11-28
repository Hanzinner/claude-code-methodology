#!/usr/bin/env python3
"""remind — a reminder that reaches the person at its time ("remind me at <time>"), and a letter in an agent's inbox.

  remind.py <agent> <when> <text>     set one for an agent. <when>: 15m | 2h | 3d | 1h30m | 18:30 (today; already past —
                                      tomorrow) | "2026-10-09 10:00" | anything GNU `date -d` understands ("tomorrow 09:00")
  remind.py --me <when> <text>        set one for the person, with no named agent: shown at their next message in any chat
  remind.py --list [agent]            what is pending
  remind.py --cancel <id>             cancel (the file goes to done/ with a mark)
  remind.py --fire                    cron, every minute: everything whose time has come is delivered
  remind.py --show                    UserPromptSubmit (surface-flags.sh): print the fired --me reminders, once

At its time a reminder goes to the first live channel that works: the phone bot (the mobile-bot add-on: tg_reply.sh,
a writable outbox spool, and its env file in CCM_SECRETS_DIR with a token and an allowed user; a secrets dir or file
this account may not see, because the bot runs under its own account, counts), else a desktop notification on this
machine (Linux notify-send when a graphical session is reachable, macOS osascript, Windows a PowerShell toast or msg).
A channel that is not there is skipped. The phone counts as reached only when the bot takes the letter out of its
outbox within REMIND_SPOOL_WAIT s (20); still there = the bot is down, and the desktop is tried too. On macOS and
Windows rc 0 does not prove the notification was shown: there it is best effort and is never claimed. Always as well: a letter in the agent's inbox, or for --me a file in
<reminders>/show/ printed at the person's next message. Which channel worked and why the others did not goes into the
reminder's record (done/) and the log. A live send happens once per reminder (marked before it is tried), so the
per-minute retries of a refused letter never repeat it. Setting one prints where it will arrive, judged from what is
configured now.

A reminder is a file in the reminders dir (config CCM_REMINDERS_DIR, default ~/.claude/reminders) — it survives a
reboot and a session compaction; the agent may remember nothing. If the machine was off at the time, it goes in the
first minute after start, with a note "late". A letter that could not be delivered (the mail script refused)
stays as a file, the next minute tries again; after a day of failures it goes to failed/, a line to the log, and the
reminder to show/ (the person still sees it at the next message).
The letter only LANDS in the inbox: the tab wakes by itself only if a live alarm inbox_wait.sh is running in it.

Cron (user crontab):  * * * * * python3 <install dir>/scripts/remind.py --fire >/dev/null 2>&1
The addressee is a folder name under the agents dir (config CCM_AGENTS_DIR); scripts/inbox_resolve.sh is used when
it is installed next to this file, otherwise the same lookup is done here. Delivery goes through scripts/inbox_post.sh."""
import glob, json, os, re, shutil, subprocess, sys, time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
from ccm_conf import conf  # noqa: E402
import ccm_fs  # noqa: E402  (os.replace that waits out a file held open on Windows)
from ccm_proc import sh_argv  # noqa: E402  (Windows: a .sh is started through Git Bash's bash)
try:
    import fcntl
except ImportError:   # Windows: the same calls on msvcrt (lib/ccm_lock.py)
    import ccm_lock as fcntl

D = os.environ.get("REMIND_DIR") or conf("CCM_REMINDERS_DIR", "") or os.path.join(os.path.expanduser("~"), ".claude", "reminders")
POST = os.environ.get("REMIND_POST", f"{HERE}/inbox_post.sh")
RESOLVE = os.environ.get("REMIND_RESOLVE", f"{HERE}/inbox_resolve.sh")
LOG = os.environ.get("REMIND_LOG", f"{D}/remind.log")
TG_REPLY = os.environ["REMIND_TG_REPLY"] if "REMIND_TG_REPLY" in os.environ else next(   # "" = no phone
    (c for c in (os.path.join(HERE, "..", "mobile-bot", "scripts", "tg_reply.sh"),            # installed
                 os.path.join(HERE, "..", "addons", "mobile-bot", "scripts", "tg_reply.sh"))   # the repo
     if os.path.isfile(c)), "")
GIVE_UP = 86400
STALE_SPOOL = 300          # outbox letters older than this and still unsent = the bot is not sending (it sends every ~5 s)
SPOOL_WAIT = float(os.environ.get("REMIND_SPOOL_WAIT") or 20)   # how long the bot gets to pick up the reminder just queued
LIVE = os.environ.get("REMIND_LIVE", "1") != "0"                # 0 = no phone, no desktop (tests that check only the letters)
SPOOL_NAME = re.compile(r"^\d+_\d+\.json$")
REL = re.compile(r"^(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?$")
HM = re.compile(r"^([01]?\d|2[0-3]):([0-5]\d)$")


def now():
    return int(os.environ.get("REMIND_NOW") or time.time())


def parse_when(s, t0):
    """-> epoch or None. Relative — from t0; HH:MM — the nearest in the future."""
    s = s.strip()
    m = REL.match(s.replace(" ", "").lower())
    if m and any(m.groups()):
        d, h, mi = (int(x or 0) for x in m.groups())
        return t0 + d * 86400 + h * 3600 + mi * 60
    m = HM.match(s)
    if m:
        lt = time.localtime(t0)
        t = int(time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, int(m.group(1)), int(m.group(2)), 0, 0, 0, -1)))
        return t if t > t0 else t + 86400
    if re.fullmatch(r"\d+", s):          # a bare "10": `date -d` would read it as 10:00 today, while 10 minutes was meant
        return None
    try:
        r = subprocess.run(["date", "-d", s, "+%s"], capture_output=True, text=True, timeout=5)
        return int(r.stdout) if r.returncode == 0 else None
    except (ValueError, OSError, subprocess.TimeoutExpired):
        return None


def fmt(t):
    return time.strftime("%d.%m %H:%M", time.localtime(t))


def span(sec):
    sec = max(int(sec), 0); d, h, m = sec // 86400, sec % 86400 // 3600, sec % 3600 // 60
    return " ".join(x for x in (f"{d} d" if d else "", f"{h} h" if h else "", f"{m} min" if m or not (d or h) else "") if x)


def pending():
    out = []
    try:
        names = sorted(os.listdir(D))
    except OSError:
        return out
    for n in names:
        if not n.endswith(".json"):
            continue
        try:
            r = json.load(open(f"{D}/{n}", encoding="utf-8"))
        except OSError:
            continue
        except ValueError:
            r = None
        if not (isinstance(r, dict) and {"id", "agent", "due", "text"} <= r.keys() and isinstance(r["due"], (int, float))):
            # a broken file (hand-edited) must not stop the rest: aside and into the log
            try:
                os.makedirs(f"{D}/failed", exist_ok=True); ccm_fs.replace(f"{D}/{n}", f"{D}/failed/{n}")
                log(f"BROKEN {n}: not a reminder (no id/agent/due/text) -> failed/")
            except OSError:
                pass
            continue
        r["_file"] = f"{D}/{n}"; out.append(r)
    return sorted(out, key=lambda r: r.get("due", 0))


def log(msg):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%F %T')} {msg}\n")
    except OSError:
        pass


def move(r, sub, **extra):
    os.makedirs(f"{D}/{sub}", exist_ok=True)
    body = {k: v for k, v in r.items() if k != "_file"}; body.update(extra)
    with open(f"{D}/{sub}/{os.path.basename(r['_file'])}", "w", encoding="utf-8") as f:
        json.dump(body, f, ensure_ascii=False)
    try:
        os.remove(r["_file"])
    except FileNotFoundError:        # --cancel and --fire met on the same file
        pass


def save(r, **extra):
    """rewrite the pending reminder's own file with extra fields (atomic)"""
    body = {k: v for k, v in r.items() if k != "_file"}; body.update(extra)
    with open(r["_file"] + ".tmp", "w", encoding="utf-8") as f:
        json.dump(body, f, ensure_ascii=False)
    ccm_fs.replace(r["_file"] + ".tmp", r["_file"])
    r.update(extra)


def resolve(agent):
    """-> (ok, message). Uses inbox_resolve.sh next to this file when installed, else the same lookup inline:
    a folder <agent> or <agent>-agent under the agents dir (also one level down), case-insensitive, with an inbox.md."""
    if os.path.isfile(RESOLVE):
        r = subprocess.run(sh_argv() + [RESOLVE, agent], capture_output=True, text=True)
        return r.returncode == 0, (r.stderr or r.stdout).strip()[:300]
    root = conf("CCM_AGENTS_DIR", "")
    want = {agent.lower(), agent.lower() + "-agent"}
    hits = []
    bases = [root] + ([os.path.join(root, g) for g in sorted(os.listdir(root))] if os.path.isdir(root) else [])
    for base in bases:
        try:
            for n in os.listdir(base):
                if n.lower() in want and os.path.isfile(os.path.join(base, n, "inbox.md")):
                    hits.append(os.path.join(base, n))
        except OSError:
            pass
    if len(hits) == 1:
        return True, hits[0]
    return False, (f"no inbox found for '{agent}' under {root}" if not hits else f"'{agent}' is ambiguous: {' '.join(hits)}")


# ── live channels: the phone bot, else the desktop ──────────────────────────────────────────────────────────────────

def _run(argv, stdin=None, env=None, timeout=30):
    try:
        p = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout,
                           env={**os.environ, **(env or {})})
        return p.returncode, (p.stderr or p.stdout).strip().replace("\n", " ")[:200]
    except (OSError, subprocess.TimeoutExpired) as e:
        return 99, str(e)[:200]


def _spool():
    return conf("CCM_TG_OUTBOX", "") or "/var/spool/ccm-tg-outbox"


def phone_status():
    """-> (ready, why not). Configured = tg_reply.sh is installed, the outbox spool is writable, and the bot's env file
    has a token and an allowed user (checked by key name, no value is printed). An env file this account may not see
    (the bot under its own account: the secrets dir 0700 or the file 0600, owned by the bot) counts as there; the
    tg_reply.sh and spool checks decide then."""
    if not LIVE:
        return False, "live channels off (REMIND_LIVE=0)"
    env = os.path.join(conf("CCM_SECRETS_DIR", "") or os.path.join(os.path.expanduser("~"), ".config", "claude-secrets"),
                       "mobile-bot.env")
    try:
        os.stat(env)
    except PermissionError:
        env = None
    except OSError:
        return False, "no phone bot (its env file is not there)"
    try:
        if env is None:
            raise PermissionError
        keys = {}
        with open(env, encoding="utf-8", errors="replace") as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                if sep and not k.startswith("#"):
                    keys[k.strip()] = bool(v.strip().strip("\"'"))
        if not (keys.get("TELEGRAM_BOT_TOKEN") and keys.get("ALLOWED_TG_USERS")):
            return False, "the phone bot's env file has no token or no allowed user"
    except PermissionError:
        pass
    except OSError as e:
        return False, f"the phone bot's env file is unreadable ({e.__class__.__name__})"
    if not TG_REPLY:
        return False, "tg_reply.sh (the mobile-bot add-on) is not installed"
    if not (os.path.isdir(_spool()) and os.access(_spool(), os.W_OK)):
        return False, "the phone bot's outbox is missing or not writable (setup-mobile-bot.sh --with-swarm creates it)"
    return True, ""


def spool_stale():
    """how many outbox letters older than STALE_SPOOL still wait unsent"""
    n = 0
    try:
        for f in os.listdir(_spool()):
            if SPOOL_NAME.match(f) and now() - os.path.getmtime(os.path.join(_spool(), f)) > STALE_SPOOL:
                n += 1
    except OSError:
        pass
    return n


def spool_names():
    try:
        # any letter, not only the names the bot sends (<digits>_<digits>.json): one it would skip stays = "not sent"
        return {f for f in os.listdir(_spool()) if f.endswith(".json") and not f.startswith(".") and f != "map.json"}
    except OSError:
        return set()


def spool_wait(new):
    """-> the letters of `new` still in the spool root after SPOOL_WAIT s. The bot moves a sent letter to sent/ (every
    ~5 s): one still lying there = the bot is not running, so "queued" is not "sent"."""
    end = time.monotonic() + SPOOL_WAIT
    left = {f for f in new if os.path.exists(os.path.join(_spool(), f))}
    while left and time.monotonic() < end:
        time.sleep(0.5)
        left = {f for f in left if os.path.exists(os.path.join(_spool(), f))}
    return left


def uname():
    u = shutil.which("uname")
    if u:
        try:
            out = subprocess.run([u, "-s"], capture_output=True, text=True, timeout=5).stdout.strip()
            if out:
                return out
        except (OSError, subprocess.TimeoutExpired):
            pass
    return {"darwin": "Darwin", "win32": "Windows"}.get(sys.platform, "Linux")


def desktop_status():
    """-> (kind, extra env, why not); kind: linux | mac | win | None. Cron has no DISPLAY and no session bus address:
    on Linux both are found the documented way (the bus at $XDG_RUNTIME_DIR/bus, default /run/user/<uid>/bus; a
    wayland-N socket there, or an X socket in /tmp/.X11-unix). None of them = no graphical session = skipped.
    Only notify-send's rc 0 is a confirmation (the notification server took it); on macOS and Windows rc 0 is not
    (notifications from scripts may be off, cron/Task Scheduler may run outside the desktop session): best effort."""
    if not LIVE:
        return None, {}, "live channels off (REMIND_LIVE=0)"
    sysname = uname()
    if sysname == "Darwin":
        return ("mac", {}, "") if shutil.which("osascript") else (None, {}, "osascript not found")
    if sysname.startswith(("MINGW", "MSYS", "CYGWIN", "Windows")):
        if shutil.which("powershell.exe") or shutil.which("powershell") or shutil.which("msg"):
            return "win", {}, ""
        return None, {}, "neither powershell nor msg found"
    if not shutil.which("notify-send"):
        return None, {}, "notify-send not found"
    extra = {}
    rt = os.environ.get("XDG_RUNTIME_DIR") or (f"/run/user/{os.getuid()}" if hasattr(os, "getuid") else "")
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        if not (rt and os.path.exists(f"{rt}/bus")):
            return None, {}, "no desktop session bus (no graphical login)"
        extra["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={rt}/bus"
    if not (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")):
        way = sorted(f for f in glob.glob(f"{rt}/wayland-[0-9]*") if not f.endswith(".lock")) if rt else []
        xs = sorted(glob.glob(os.environ.get("REMIND_X11_DIR", "/tmp/.X11-unix") + "/X[0-9]*"))
        if way:
            extra.update(WAYLAND_DISPLAY=os.path.basename(way[0]), XDG_RUNTIME_DIR=rt)
        elif xs:
            extra["DISPLAY"] = ":" + os.path.basename(xs[0])[1:]
        else:
            return None, {}, "no graphical display (no DISPLAY, WAYLAND_DISPLAY or display socket)"
    return "linux", extra, ""


WIN_TOAST = (
    "$ErrorActionPreference='Stop';"
    "[Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]|Out-Null;"
    "$x=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02);"
    "$t=$x.GetElementsByTagName('text');"
    "$t.Item(0).AppendChild($x.CreateTextNode($env:REMIND_TITLE))|Out-Null;"
    "$t.Item(1).AppendChild($x.CreateTextNode($env:REMIND_TEXT))|Out-Null;"
    "$a='{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe';"
    "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($a).Show([Windows.UI.Notifications.ToastNotification]::new($x))")


def desktop_send(kind, extra, title, text):
    """-> (rc, error). The text travels in the environment, never inside a script: nothing to quote, nothing to inject."""
    env = {**extra, "REMIND_TITLE": title, "REMIND_TEXT": text}
    if kind == "mac":
        return _run(["osascript", "-e", 'display notification (system attribute "REMIND_TEXT") '
                                        'with title (system attribute "REMIND_TITLE") sound name "default"'], env=env)
    if kind == "win":
        ps = shutil.which("powershell.exe") or shutil.which("powershell")
        rc, err = _run([ps, "-NoProfile", "-NonInteractive", "-Command", WIN_TOAST], env=env) if ps else (98, "no powershell")
        if rc != 0 and shutil.which("msg") and os.environ.get("USERNAME"):
            rc2, err2 = _run(["msg", os.environ["USERNAME"], f"{title}: {text}"], env=env)
            return (0, "") if rc2 == 0 else (rc2, f"toast: {err}; msg: {err2}")
        return rc, err
    return _run(["notify-send", "-a", "Claude Code", "-u", "critical", title, text], env=env)


def deliver_live(r, t):
    """the phone, else the desktop -> {"ts", "channel" (None = no live channel worked), "confirmed" (it really reached
    the person: the bot took it from the outbox / notify-send rc 0), "tried": {name: "ok" | "sent, not confirmable" |
    "skipped: …" | "failed: …" | "queued, not sent: …"}}"""
    late = t - r["due"]
    text = r["text"] + (f"\n(it was due {fmt(r['due'])}; late by {span(late)})" if late > 300 else "")
    tried, channel, confirmed = {}, None, False
    ready, why = phone_status()
    if ready:
        stale, before = spool_stale(), spool_names()
        rc, err = _run(sh_argv() + [TG_REPLY, "--reminder", r.get("agent") or ""], stdin=text, timeout=60)
        if rc != 0:
            tried["phone"] = f"failed: rc={rc} {err}"
        elif stale:
            tried["phone"] = f"queued, not sent: {stale} older letter(s) wait unsent in the outbox, the bot looks stopped"
        elif spool_wait(spool_names() - before):
            tried["phone"] = f"queued, not sent: the bot did not pick it up within {SPOOL_WAIT:.0f} s (not running?)"
        else:
            tried["phone"] = "ok"; channel = "phone"; confirmed = True
    else:
        tried["phone"] = f"skipped: {why}"
    if channel is None:
        kind, extra, why = desktop_status()
        if kind:
            rc, err = desktop_send(kind, extra, "⏰ Reminder" + (f" · {r['agent']}" if r.get("agent") else ""), text)
            if rc == 0:
                channel, confirmed = "desktop", kind == "linux"
                tried["desktop"] = "ok" if confirmed else f"sent, not confirmable ({kind}: rc 0 does not mean it was shown)"
            else:
                tried["desktop"] = f"failed: rc={rc} {err}"
        else:
            tried["desktop"] = f"skipped: {why}"
    return {"ts": t, "channel": channel, "confirmed": confirmed, "tried": tried}


def where(agent):
    """the line the agent repeats to the person: where the reminder will arrive, judged from what is set up now"""
    later = (f"and lands in {agent}'s inbox (you'll see it the next time you write to {agent})" if agent
             else "and you'll also see it the next time you write here")
    if phone_status()[0]:
        return f"It will arrive on your phone (the Telegram bot) {later}."
    kind = desktop_status()[0]
    if kind == "linux":
        return f"It will show on this computer's screen (a desktop notification) {later}."
    if kind:      # macOS / Windows: rc 0 is not proof it was shown; the next message is the promise there
        return (f"It should also pop up on this computer's screen (best effort, not confirmable here); for sure: "
                + (f"a letter in {agent}'s inbox, seen the next time you write to {agent}." if agent
                   else "you'll see it the next time you write here."))
    return ("No phone bot and no desktop notifications on this machine: you'll see it the next time you write "
            + (f"to {agent}." if agent else "here."))


def to_show(r):
    """-> <reminders>/show/: printed once at the person's next message in any chat (remind.py --show)"""
    os.makedirs(f"{D}/show", exist_ok=True)
    lv = r.get("live") or {}
    body = {"id": r["id"], "due": r["due"], "text": r["text"], "agent": r.get("agent") or "",
            "channel": lv.get("channel") if lv.get("confirmed") else None}   # claimed at --show only when confirmed
    dst = f"{D}/show/{os.path.basename(r['_file'])}"
    with open(dst + ".tmp", "w", encoding="utf-8") as f:
        json.dump(body, f, ensure_ascii=False)
    ccm_fs.replace(dst + ".tmp", dst)


def show():
    """print each fired reminder in show/ once: it is moved to shown/ first, only the session that moved it prints it"""
    sd = f"{D}/show"
    try:
        names = sorted(n for n in os.listdir(sd) if n.endswith(".json"))
    except OSError:
        return 0
    lines = []
    for n in names:
        os.makedirs(f"{D}/shown", exist_ok=True)
        try:
            ccm_fs.replace(f"{sd}/{n}", f"{D}/shown/{n}")
        except OSError:          # another session took it first
            continue
        try:
            r = json.load(open(f"{D}/shown/{n}", encoding="utf-8"))
            also = {"phone": " (it also went to the phone)", "desktop": " (it was also shown on the screen)"}.get(r.get("channel"), "")
            who = f" for {r['agent']}" if r.get("agent") else ""
            lines.append(f"⏰ Reminder{who} (was due {fmt(r['due'])}): {r['text']}{also}")
        except (OSError, ValueError, KeyError, TypeError):
            lines.append(f"⏰ Reminder (an unreadable record: {D}/shown/{n})")
    if lines:
        print("\n".join(lines))
        print(f"Tell {conf('CCM_HUMAN_NAME', 'the user')} the reminder above first in your reply, word for word.")
    return 0


# ── commands ────────────────────────────────────────────────────────────────────────────────────────────────────────

def add(agent, when, text):
    t0 = now(); due = parse_when(when, t0)
    if due is None:
        print(f"remind: can't understand the time \"{when}\". Examples: 15m · 2h · 3d · 1h30m · 18:30 · \"2026-10-09 10:00\" · \"tomorrow 09:00\"", file=sys.stderr); return 2
    if due <= t0:
        print(f"remind: the time \"{when}\" ({fmt(due)}) is already past — not setting it", file=sys.stderr); return 2
    if not text.strip():
        print("remind: empty reminder text", file=sys.stderr); return 2
    if agent:
        ok, why = resolve(agent)
        if not ok:
            print(f"remind: addressee \"{agent}\" not found — {why}", file=sys.stderr); return 2
    os.makedirs(D, exist_ok=True)
    rid = os.urandom(3).hex()
    path = f"{D}/{due}-{rid}.json"
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump({"id": rid, "agent": agent, "due": due, "set": t0, "text": text.strip()}, f, ensure_ascii=False)
    ccm_fs.replace(path + ".tmp", path)
    print(f"⏰ reminder {rid} for {agent or 'you'}: {fmt(due)} (in {span(due - t0)}) — \"{text.strip()[:80]}\". Cancel: remind.py --cancel {rid}")
    print(f"Tell {conf('CCM_HUMAN_NAME', 'the user')} where it arrives: {where(agent)}")
    return 0


def fire():
    os.makedirs(D, exist_ok=True)
    lk = open(f"{D}/.fire.lock", "a")
    try:
        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    t = now(); bad = 0
    for r in pending():
        if r.get("due", 0) > t:
            break
        late = t - r["due"]
        if "live" not in r:
            # at most once: the mark goes on disk BEFORE the send, so a retry tick (or a crash after the send) never repeats it
            try:
                save(r, live={"ts": t, "channel": None, "tried": {"state": "sending"}})
            except OSError as e:
                log(f"LIVE {r['id']}: not tried, the mark could not be written ({e})")
            else:
                res = deliver_live(r, t)
                try:
                    save(r, live=res)
                except OSError:
                    pass
                log(f"LIVE {r['id']} -> {res['channel'] or 'no live channel'} · "
                    + " · ".join(f"{k}: {v}" for k, v in res["tried"].items()))
        if not r["agent"]:
            try:
                to_show(r); rc, err = 0, ""
            except OSError as e:
                rc, err = 98, str(e)[:200]
        else:
            msg = (f"⏰ **Reminder** (set {fmt(r.get('set', r['due']))} for {fmt(r['due'])}"
                   + (f"; late by {span(late)} — the machine was off or the mail refused" if late > 300 else "") + f"): {r['text']}")
            try:
                p = subprocess.run(sh_argv() + [POST, r["agent"], msg], capture_output=True, text=True, timeout=60); rc = p.returncode
                err = (p.stderr or p.stdout).strip()[:200]
            except (OSError, subprocess.TimeoutExpired) as e:
                rc, err = 99, str(e)[:200]
        dest = r["agent"] or "next message"
        if rc == 0:
            move(r, "done", fired=t); log(f"FIRED {r['id']} -> {dest} (late {late} s)")
        elif t - r.get("first_fail", t) > GIVE_UP:      # a day from the FIRST failure, not from the reminder's time
            try:
                to_show(r)
            except OSError:
                pass
            move(r, "failed", error=err); bad += 1; log(f"GAVE UP {r['id']} -> {dest}: no letter for a day ({err}); shown at the next message instead")
        else:
            bad += 1; log(f"RETRY {r['id']} -> {dest}: rc={rc} {err}")
            if "first_fail" not in r:
                try:
                    save(r, first_fail=t)
                except OSError:
                    pass
    return 1 if bad else 0


def main(a):
    if not a or a[0] in ("-h", "--help", "help"):
        print(__doc__.split("\n\nAt its time")[0]); return 0 if a else 2
    if a[0] == "--fire":
        return fire()
    if a[0] == "--show":
        return show()
    if a[0] == "--list":
        rows = [r for r in pending() if len(a) < 2 or r.get("agent", "").lower() == a[1].lower()]
        for r in rows:
            print(f"{r['id']}  {fmt(r['due'])} (in {span(r['due'] - now())})  {r['agent'] or '(you)'}: {r['text'][:100]}")
        if not rows:
            print("no reminders")
        return 0
    if a[0] == "--cancel":
        for r in pending():
            if len(a) > 1 and r.get("id") == a[1]:
                move(r, "done", cancelled=now()); print(f"cancelled {a[1]}: {r['agent'] or '(you)'} {fmt(r['due'])} — {r['text'][:80]}"); return 0
        print(f"remind: no reminder \"{a[1] if len(a) > 1 else ''}\" (see --list)", file=sys.stderr); return 4
    if a[0] == "--me":
        if len(a) < 3:
            print("remind: need --me <when> <text>", file=sys.stderr); return 2
        return add("", a[1], " ".join(a[2:]))
    if a[0].startswith("-"):
        print(f"remind: unknown option {a[0]}", file=sys.stderr); return 2
    if len(a) < 3:
        print("remind: need <agent> <when> <text>", file=sys.stderr); return 2
    return add(a[0], a[1], " ".join(a[2:]))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
