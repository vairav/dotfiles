#!/usr/bin/python3 -I
"""agents.py: remember which Claude Code sessions run in which tmux pane, and reopen them.

  agents.py save              write the map (tmux-resurrect calls this after each save of the layout)
  agents.py list [MAP]        show a map, the newest by default
  agents.py resume [MAP]      reopen every session of the map in its old pane (add --dry-run to look).
                              By default the last map from before the running server started.

A save without any session never becomes a map, so the map from before a crash stays the newest.
A pane is only used when a plain shell (or the pager of the layout restore) runs in it.
"""
import glob, json, os, re, shlex, subprocess, sys, time

HOME = os.path.expanduser("~")
MAPS = os.path.join(os.environ.get("AGENTS_MAPS") or HOME + "/.local/state/tmux-agents")
HERE = os.path.dirname(os.path.realpath(__file__))
KEEP = 40
VALUE = {"--effort", "--model", "--permission-mode"}
NAMED = {"-n", "--name", "-r", "--resume"}
PLAIN = {"--chrome", "--dangerously-skip-permissions"}


def run(*args):
    return subprocess.run(args, capture_output=True, text=True, timeout=20).stdout


def tmux(*args):
    done = subprocess.run(["tmux", "-N", *args], capture_output=True, text=True, timeout=20)
    if done.returncode:
        sys.exit("agents: tmux " + args[0] + ": " + done.stderr.strip())
    return done.stdout


def flags(pid):
    """The options we need again. Reading stops at the first word that is no option: the prompt."""
    words = run("/bin/ps", "-ww", "-o", "args=", "-p", str(pid)).split()[1:]
    keep = []
    while words and words[0].startswith("-") and words[0] != "--":
        option, _, value = words.pop(0).partition("=")
        if option in PLAIN:
            keep.append(option)
        elif option in VALUE | NAMED:
            if not value and words:
                value = words.pop(0)
            if option in VALUE and re.fullmatch(r"[\w.\[\]-]+", value):
                keep += [option, value]
    return keep


def live():
    # The terminal device ties a session to its pane. A pane id would not be enough, because a second
    # tmux server uses the same ids.
    panes = {}
    for line in tmux("list-panes", "-a", "-F", "#{pane_tty}\t#{session_name}:#{window_index}.#{pane_index}").splitlines():
        tty, place = line.split("\t")
        panes[tty.removeprefix("/dev/")] = place
    found = {}
    for path in glob.glob(HOME + "/.claude/sessions/*.json"):
        try:
            data = json.load(open(path))
            pid = int(data["pid"])
            os.kill(pid, 0)
        except (OSError, ValueError, KeyError):
            continue
        tty, _, command = run("/bin/ps", "-o", "tty=,command=", "-p", str(pid)).strip().partition(" ")
        if data.get("kind") != "interactive" or tty not in panes or "claude" not in command:
            continue
        found[data["sessionId"]] = {
            "place": panes[tty], "id": data["sessionId"], "dir": data["cwd"], "pid": pid,
            "name": data["name"] if data.get("nameSource") == "user" else "", "flags": flags(pid)}
    return found


def newest():
    maps = sorted(glob.glob(MAPS + "/agents-*.json"))
    if not maps:
        sys.exit("agents: no map in " + MAPS)
    return maps[-1]


def before_this_server():
    """After a crash the newest map can already hold only the few sessions opened since."""
    start = int(tmux("display-message", "-p", "#{start_time}"))
    old = [m for m in sorted(glob.glob(MAPS + "/agents-*.json")) if os.path.getmtime(m) < start]
    return old[-1] if old else newest()


def save():
    rows = sorted(live().values(), key=lambda r: r["place"])
    if not rows:
        print("agents: no Claude session runs in tmux, nothing saved")
        return
    os.makedirs(MAPS, mode=0o700, exist_ok=True)
    path = os.path.join(MAPS, time.strftime("agents-%Y%m%dT%H%M%S-") + str(os.getpid()) + ".json")
    with open(path + ".new", "w") as out:
        json.dump(rows, out, indent=1)
    os.replace(path + ".new", path)
    for old in sorted(glob.glob(MAPS + "/agents-*.json"))[:-KEEP]:
        try:
            os.remove(old)
        except FileNotFoundError:
            pass
    print(path)


def type_into(pane, line):
    """Type a command, but only while a plain shell or its pager waits there."""
    state = ["display-message", "-p", "-t", pane, "#{?pane_in_mode,copy-mode,#{pane_current_command}}"]
    if tmux(*state).strip() == "bat":
        tmux("send-keys", "-t", pane, "q")
        time.sleep(0.7)
    if tmux(*state).strip() == "zsh":
        tmux("send-keys", "-t", pane, "C-u")
        tmux("send-keys", "-t", pane, "-l", "clear; " + line)
        tmux("send-keys", "-t", pane, "Enter")


def resume(path, dry):
    running, commands = live(), {}
    for line in tmux("list-panes", "-a", "-F", "#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}\t#{?pane_in_mode,copy-mode,#{pane_current_command}}").splitlines():
        place, pane, command = line.split("\t")
        commands[place] = (pane, command)
    bad, typed = 0, {}
    print("map", path)
    for row in json.load(open(path)):
        title = f'{row["place"]:16} {row["name"] or row["id"]}'
        pane, command = commands.get(row["place"], ("", ""))
        if row["id"] in running:
            place = running[row["id"]]["place"]
            print(title, "| runs already" + ("" if place == row["place"] else ", but in " + place))
            continue
        if not pane:
            print(title, "| NOT reopened, the pane is missing")
            bad = 1
            continue
        if not (row["name"] + row["dir"]).isprintable():
            print(title, "| NOT reopened, the name or folder has control characters")
            bad = 1
            continue
        line = " ".join(shlex.quote(w) for w in [HERE + "/resume-here", row["name"] or "-", row["id"], row["dir"], *row["flags"]])
        if dry:
            print(title, "|", line)
            continue
        type_into(pane, line)
        typed[row["id"]] = (title, row["place"], pane, line)
        time.sleep(1)
    for second in range(40):  # believe it only when the right session runs in the right pane
        now = live()
        if all(i in now and now[i]["place"] == place for i, (_, place, _, _) in typed.items()):
            break
        if second % 8 == 7:  # the shell was still starting, or its pager swallowed what was typed
            for i, (_, _, pane, line) in typed.items():
                if i not in now:
                    type_into(pane, line)
        time.sleep(1)
    for i, (title, place, _, _) in typed.items():
        good = i in now and now[i]["place"] == place
        bad = bad or not good
        print(title, "| reopened" if good else "| NOT confirmed after 40 seconds, the pane is busy or needs a look")
    return int(bad)


words = [w for w in sys.argv[1:] if w != "--dry-run"]
if words == ["save"]:
    save()
elif words[:1] == ["list"] and len(words) < 3:
    path = words[1] if words[1:] else newest()
    print(path)
    for r in json.load(open(path)):
        print(f'{r["place"]:16} {r["name"] or "-":44} {r["id"]} {" ".join(r["flags"])}')
elif words[:1] == ["resume"] and len(words) < 3:
    sys.exit(resume(words[1] if words[1:] else before_this_server(), "--dry-run" in sys.argv))
else:
    sys.exit(__doc__)
