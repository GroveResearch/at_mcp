"""The commands that ask for a password, at a real terminal, on a built release.

Usage: python3 scripts/terminal_check.py --copy COPY.json RELEASE

`add`, `update` and `own-key` are typed into an interactive shell on a
pseudo-terminal, as a person types them, in every `CASES` row below: a normal
run, no terminal, no TERM, nowhere to write the prompt, a corrected typo, Ctrl-C, being stopped, a wrong
password, SSH with and without -t, sudo, and typing before the prompt, which
has to be thrown away. After each, whatever happened:

  - no six characters of what was typed are on the screen, in the shell's
    history, or in any file but the accounts file (which keeps app passwords)
  - the shell gets nothing of it as input, and the terminal's settings (echo
    included) are what they were
  - Erlang's own Ctrl-C menu didn't appear
  - the command has ended, and did what the case says

The KILL cases are reported apart and never fail the check: no program can
clean up after its own KILL.

Tests that hand the password in can't see any of this. About two minutes, 6
cases at a time (--jobs). scripts/support/town_copy.py says what COPY.json holds
and what keeps this off production. The SSH cases start an sshd of their own on
this machine, for this user and this run; the sudo ones need a user (--sudo-user)
that sudo reaches without a password. A case whose program is missing is said
as not run, and fails the check unless --allow-missing.
"""

import argparse
import collections
import concurrent.futures
import getpass
import json
import os
import pathlib
import pty
import pwd
import re
import secrets
import select
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import threading
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent / "support"))
from release_run import free_port  # noqa: E402
from town_copy import Copy  # noqa: E402

COMMANDS = ("add", "update", "own-key")
Case = collections.namedtuple("Case", "how act shell required under", defaults=("type", "bash", True, None))
# how: where it runs. act: what the person does once it asks. A case that isn't
# required is reported, and doesn't fail the check. under: the shell that runs the
# release's script, where the system's own `sh` won't do (--under does it for all).
BASH = "bash --posix"  # what `sh` is on a Mac and on Fedora; Debian's is dash
CASES = {
    "normal run": Case("plain"),
    "normal run, sh": Case("plain", shell="sh"),
    "nothing but Enter": Case("plain", "enter"),
    "wrong password": Case("plain", "wrong"),
    "a typo, Backspace": Case("plain", "backspace"),
    "a typo, Ctrl-U": Case("plain", "ctrl-u"),
    "TERM unset": Case("no TERM"),
    "TERM=dumb": Case("dumb TERM"),
    "typed before the prompt": Case("plain", "early"),
    "half typed before the prompt": Case("plain", "early, half"),
    "Ctrl-C": Case("plain", "ctrl-c"),
    "Ctrl-C, half typed": Case("plain", "half, ctrl-c"),
    "Ctrl-C, half typed, sh": Case("plain", "half, ctrl-c", "sh"),
    "Ctrl-C, then more typing": Case("plain", "half, more, ctrl-c"),
    "Ctrl-C twice, half typed": Case("plain", "half, twice, ctrl-c"),
    "killed (HUP), half typed": Case("plain", "half, HUP"),
    "killed (HUP), half typed, sh": Case("plain", "half, HUP", "sh"),
    "killed (TERM), half typed": Case("plain", "half, TERM"),
    "killed (TERM), half typed, sh": Case("plain", "half, TERM", "sh"),
    "killed (KILL), half typed": Case("plain", "half, KILL", required=False),
    "killed (KILL), half typed, sh": Case("plain", "half, KILL", "sh", False),
    "its script killed (KILL), half typed": Case("plain", "half, KILL script", required=False),
    "its script killed (KILL), half typed, sh": Case("plain", "half, KILL script", "sh", False),
    "no terminal": Case("no terminal"),
    "its output goes nowhere (2>&1 | true)": Case("2>&1 | true"),
    "its error output is closed (2>&-)": Case("2>&-"),
    "its output goes nowhere, bash as sh": Case("2>&1 | true", under=BASH),
    "its error output is closed, bash as sh": Case("2>&-", under=BASH),
    "ssh -t": Case("ssh -t"),
    "ssh -t, Ctrl-C, half typed": Case("ssh -t", "half, ctrl-c"),
    "ssh, no -t": Case("ssh"),
    "sudo": Case("sudo"),
    "sudo, Ctrl-C, half typed": Case("sudo", "half, ctrl-c"),
    "sudo, typed before the prompt": Case("sudo", "early"),
}
MENU = "(a)bort"  # Erlang's, on Ctrl-C
UNSEEN = ("2>&1 | true", "2>&-")  # the prompt can't be written, so nobody can be asked
LETTERS = "ghijkmnpqrstuvwxyz"  # none of them hexadecimal: a crash dump is full of that
READY = "ready-for-the-next> "
ASKS = re.compile(r"(?i)password[^\n]*:\s*$")
ESCAPES = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[()][A-Z0-9]|\x1b\][^\x07]*\x07|\r")


def made_up(length=20):
    return "".join(secrets.choice(LETTERS) for _ in range(length))


class Terminal:
    """An interactive shell on a pseudo-terminal of its own."""

    def __init__(self, shell, home):
        self.history, self.screen = home / "history", ""
        inputrc = home / "inputrc"
        inputrc.write_text("set enable-bracketed-paste off\n")
        env = {"HOME": str(home), "PATH": os.environ["PATH"], "TERM": "xterm", "LANG": "C.UTF-8", "PS1": READY,
               "HISTFILE": str(self.history), "INPUTRC": str(inputrc), "BASH_SILENCE_DEPRECATION_WARNING": "1"}
        argv = ["bash", "--norc", "--noprofile", "-i"] if shell == "bash" else ["sh", "-i"]
        # Not pty.fork: this program has threads. The helper makes the terminal
        # the shell's own, then becomes the shell.
        self.fd, inside = pty.openpty()
        termios.tcsetwinsize(self.fd, (50, 1000))  # wide enough that no line is wrapped
        self.process = subprocess.Popen(
            [sys.executable, "-c", "import fcntl, os, sys, termios; os.setsid(); "
             "fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execvp(sys.argv[1], sys.argv[1:])", *argv],
            stdin=inside, stdout=inside, stderr=inside, cwd=home, env=env)
        os.close(inside)
        self.pid = self.process.pid
        assert self.until(lambda: self.at_the_shell(), 10), "no shell: %r" % self.screen
        self.before = self.settings()

    def read(self, seconds=0.1):
        end = time.monotonic() + seconds
        while True:
            left = end - time.monotonic()
            if not select.select([self.fd], [], [], max(left, 0))[0]:
                return
            try:
                self.screen += os.read(self.fd, 65536).decode(errors="replace")
            except OSError:
                return

    def until(self, done, seconds):
        end = time.monotonic() + seconds
        while not done():
            if time.monotonic() > end:
                return False
            self.read()
        return True

    def text(self, since=0):
        return ESCAPES.sub("", self.screen[since:])

    def at_the_shell(self, since=0):
        return self.text(since).endswith(READY)

    def type(self, text, pause=0.004):
        for character in text:
            os.write(self.fd, character.encode())
            time.sleep(pause)

    def enter(self, line):
        """A line for the shell; what it printed."""
        since = len(self.screen)
        self.type(line + "\n", 0)
        ended = self.until(lambda: "\n" in self.screen[since:] and self.at_the_shell(since), 10)
        assert ended, "the shell doesn't answer: %r" % self.text(since)[-200:]
        # With echo off, the line itself isn't there.
        said = self.text(since)[:-len(READY)]
        return (said.split("\n", 1)[1] if said.startswith(line) else said).strip()

    def settings(self):
        return self.enter("stty -g")

    def job(self):
        """The processes running in the foreground, the shell's apart."""
        listed = subprocess.run(["ps", "-e", "-o", "pid=,ppid=,comm="], capture_output=True, text=True).stdout
        rows = [line.split(None, 2) for line in listed.splitlines()]
        found, look = [], [str(self.pid)]
        while look:
            parent = look.pop()
            children = [(int(pid), name) for pid, ppid, name in rows if ppid == parent]
            found += children
            look += [str(pid) for pid, _ in children]
        return found

    def close(self):
        for pid, _ in self.job():
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        self.process.kill()
        self.process.wait()
        os.close(self.fd)


class Ssh:
    """An SSH server on this machine for this user alone, with keys made now."""

    def __init__(self, root):
        self.home, self.port = root / "ssh", free_port()
        self.home.mkdir(mode=0o700)
        for name in ("host", "client"):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(self.home / name)], check=True)
        shutil.copy(self.home / "client.pub", self.home / "authorized")
        config = self.home / "sshd_config"
        config.write_text("ListenAddress 127.0.0.1:%d\nHostKey %s\nAuthorizedKeysFile %s\nPidFile none\nUsePAM no\n"
                          "StrictModes no\nPasswordAuthentication no\nMaxStartups 100\n"
                          % (self.port, self.home / "host", self.home / "authorized"))
        self.server = subprocess.Popen([shutil.which("sshd") or "/usr/sbin/sshd", "-D", "-f", str(config)],
                                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        assert subprocess.run(self.command("true", retry=True), capture_output=True).returncode == 0, "sshd isn't up"

    def command(self, remote, tty=False, retry=False):
        return ["ssh", "-F", "none", "-i", str(self.home / "client"), "-p", str(self.port), "-o",
                "UserKnownHostsFile=/dev/null", "-o", "StrictHostKeyChecking=no", "-o", "LogLevel=ERROR",
                "-o", "ConnectionAttempts=%d" % (20 if retry else 1), *(["-t"] if tty else []),
                getpass.getuser() + "@127.0.0.1", remote]

    def close(self):
        self.server.terminate()
        self.server.wait()


class Check:
    def __init__(self, copy, release, root, sudo_user, under=None):
        self.copy, self.release, self.root, self.sudo_user = copy, release, root, sudo_user
        self.tag, self.numbers, self.lock = os.urandom(3).hex(), iter(range(10 ** 6)), threading.Lock()
        self.notes, self.asked, self.under = {}, set(), under
        self.ssh = Ssh(root) if shutil.which("ssh") and (shutil.which("sshd") or os.path.exists("/usr/sbin/sshd")) else None

    def missing(self, case):
        """Why a case can't run here, or None."""
        if case.how.startswith("ssh") and not self.ssh:
            return "no ssh or sshd"
        if case.how == "sudo":
            try:
                pwd.getpwnam(self.sudo_user)
            except KeyError:
                return "no user " + self.sudo_user
            if subprocess.run(["sudo", "-n", "-u", self.sudo_user, "true"], capture_output=True).returncode:
                return "sudo asks for a password"
        return None

    # --- one installation for each run: an environment file and a state folder ---

    def lay_out(self, command, case):
        with self.lock:
            number = next(self.numbers)
        home = self.root / ("run%d" % number)
        state = home / "state"
        state.mkdir(parents=True, mode=0o700)
        env = home / "at_mcp.env"
        env.write_text("".join("%s=%s\n" % pair for pair in {
            "AT_MCP_ACCOUNTS_FILE": state / "accounts.json", "AT_MCP_STATE_DIR": state,
            "RELEASE_COOKIE": os.urandom(16).hex(), "AT_MCP_NETWORK": "delve", "AT_MCP_PLC_URL": self.copy.plc,
            "AT_MCP_GROUP_HOST": self.copy.group_host, "AT_MCP_SPACES_ALLOW_HTTP": "true",
            "AT_MCP_WEB_ORIGIN": "http://localhost:1", "AT_MCP_APPVIEW": self.copy.appview_did,
            "AT_MCP_TOWN_PDS_DID": self.copy.pds_did}.items()))
        person = self.copy.person("t%s%d" % (self.tag, number), made_up())
        first = self.copy.app_password(person)
        given = {"AT_MCP_ENV_FILE": str(env)}
        accounts = str(self.release / "bin" / "at_mcp-accounts")
        if command != "add":
            subprocess.run([accounts, "add", "it", "--handle", person["handle"], "--service", self.copy.pds,
                            "--password-stdin"], input=first + "\n", text=True, check=True, capture_output=True,
                           cwd=home, env={**os.environ, **given})
        if case.how == "sudo":
            subprocess.run(["sudo", "-n", "chown", "-R", self.sudo_user, str(state)], check=True)
            env.chmod(0o644)
        if command == "own-key":
            secret = person["password"]
        else:
            secret = first if command == "add" else self.copy.xrpc(
                "com.atproto.server.createAppPassword", {"name": "second"}, person["token"])["password"]
        words = [*shlex.split(case.under or self.under or ""), accounts, command, "it"]
        if command == "add":
            words += ["--handle", person["handle"], "--service", self.copy.pds]
        return home, env, person, secret, words

    def line(self, case, env, words):
        """What the person types to start it."""
        run = "AT_MCP_ENV_FILE=%s %s" % (shlex.quote(str(env)), shlex.join(words))
        if case.how == "sudo":
            return "(cd / && sudo -u %s env %s)" % (self.sudo_user, run)
        if case.how.endswith("TERM"):
            return ("env -u TERM " if case.how == "no TERM" else "TERM=dumb ") + run
        if case.how == "no terminal":
            return "setsid -w env %s </dev/null 2>&1 | cat" % run
        if case.how in UNSEEN:
            return run + " " + case.how
        if case.how.startswith("ssh"):
            return shlex.join(self.ssh.command("cd %s && %s" % (shlex.quote(str(env.parent)), run), "-t" in case.how))
        return run

    # --- one run ---

    def run(self, command, name):
        """What went wrong, what the person saw, and a remark."""
        case = CASES[name]
        home, env, person, secret, words = self.lay_out(command, case)
        typed = [secret]
        terminal = Terminal(case.shell, home)
        try:
            wrong = self.act(terminal, case, self.line(case, env, words), typed, secret)
            shown = terminal.text()
            if not wrong:
                wrong = self.outcome(terminal, command, case, home, secret)
            wrong += self.afterwards(terminal, home, typed, command, case)
            return wrong, self.hide(terminal.text() if wrong else shown, typed), self.notes.get(terminal)
        finally:
            terminal.close()

    def act(self, terminal, case, line, typed, secret):
        since = len(terminal.screen)
        terminal.type(line + "\n", 0)
        terminal.until(lambda: "\n" in terminal.screen[since:], 5)
        since = terminal.screen.index("\n", since) + 1
        needs_none = case.how in ("no terminal", "ssh", *UNSEEN)
        early = False
        if case.act.startswith("early"):
            # As fast as a paste follows Enter: long before the release has
            # started, so what starts it has to hide this.
            terminal.read(0.1)
            early = not ASKS.search(terminal.text(since))
            if not early:
                self.notes[terminal] = "asked before anything could be typed"
            terminal.type(secret[:9] if "half" in case.act else secret + "\n", 0)

        def asks():
            return ASKS.search(terminal.text(since))

        def back():
            # What was left in the input can stand after the shell's prompt.
            return READY in terminal.text(since)
        if not terminal.until(lambda: asks() or back(), 20 if case.how in UNSEEN else 40):
            if case.how in UNSEEN:
                return ["waits, though nobody can see that it asks"]
            return ["neither asked nor ended in 40 s"]
        terminal.read(0.6)
        if back():
            if asks():
                self.asked.add(terminal)
            # With no TERM it may refuse, as with no terminal (`outcome`).
            may = needs_none or case.how.endswith("TERM") and not asks()
            return [] if may else ["ended without waiting for the password"]
        self.asked.add(terminal)
        if needs_none:
            terminal.type(secret + "\n")
            terminal.until(back, 30)
            return ["asked for a password where it can't be hidden"]
        if case.act == "type":
            terminal.type(secret + "\n")
        elif case.act.startswith("early"):
            # What came before the prompt is thrown away: it still waits, and
            # the person types it again. Half of it kept would spoil this one.
            if early and terminal.until(back, 4):
                return ["took what was typed before it asked"]
            terminal.type(secret + "\n")
        elif case.act == "backspace":
            typed.append(secret[:7] + made_up(3))
            terminal.type(typed[-1] + "\x7f" * 3 + secret[7:] + "\n")
        elif case.act == "ctrl-u":
            typed.append(made_up())
            terminal.type(typed[-1] + "\x15" + secret + "\n")
        elif case.act == "enter":
            terminal.type("\n")
        elif case.act == "wrong":
            typed.append(made_up())
            terminal.type(typed[-1] + "\n")
        else:
            if "half" in case.act:
                terminal.type(secret[:len(secret) // 2 + 2])
                terminal.read(0.4)
            end = case.act.split(", ")[-1]
            if end == "ctrl-c":
                terminal.type("\x03" * (2 if "twice" in case.act else 1))
                if "more" in case.act:
                    # The shell's when it gets there: nothing secret, and it
                    # keeps the exit code. A menu would take it as its answer.
                    terminal.type("(exit $?)\n")
            else:
                job = terminal.job()
                # KILL as the out-of-memory killer picks: the biggest process.
                # Or the script around it, which is the shell's own child.
                beam = [pid for pid, comm in job if "beam" in comm]
                chosen = {"KILL": beam, "KILL script": [pid for pid, comm in job[:1] if "beam" not in comm]}.get(end)
                for pid in chosen or [pid for pid, _ in job]:
                    try:
                        os.kill(pid, getattr(signal, "SIG" + end.split()[0]))
                    except ProcessLookupError:
                        pass
            if not terminal.until(back, 6):
                return ["still running 6 s after %s" % end]
            return []
        return [] if terminal.until(back, 40) else ["still running 40 s after the password"]

    def accounts(self, home):
        """The saved accounts, through sudo when they are another user's."""
        read = subprocess.run(["sudo", "-n", "cat", str(home / "state/accounts.json")], capture_output=True, text=True) \
            if (home / "state").owner() != getpass.getuser() else None
        if read is None:
            path = home / "state/accounts.json"
            text = path.read_text() if path.exists() else ""
        else:
            text = read.stdout
        return json.loads(text)["accounts"] if text else []

    def outcome(self, terminal, command, case, home, secret):
        """Whether it did what the case says, from its exit and its accounts file."""
        status = terminal.enter("echo exit=$?")
        saved = next((a for a in self.accounts(home) if a["id"] == "it"), {})
        done = {"add": lambda: secret in json.dumps(saved), "update": lambda: secret in json.dumps(saved),
                "own-key": lambda: bool(saved.get("key_file"))}[command]()
        refuses = case.how in ("no terminal", "ssh", *UNSEEN) or (
            case.how.endswith("TERM") and terminal not in self.asked)
        should = not refuses and case.act.split(",")[0] in ("type", "early", "backspace", "ctrl-u")
        # With a pipe, the exit code is the last command's, not its own.
        wrong = [] if case.how in ("no terminal", "2>&1 | true") or (status == "exit=0") == should else ["ended with " + status]
        if done != should:
            wrong.append("the account wasn't saved with it" if should else "saved something it shouldn't have")
        if refuses and case.how not in UNSEEN and "--password-stdin" not in terminal.text():
            wrong.append("doesn't name a way that works (--password-stdin)")
        return wrong

    @staticmethod
    def pieces(typed):
        return {secret[i:i + 6] for secret in typed for i in range(len(secret) - 5)}

    def hide(self, text, typed):
        for piece in self.pieces(typed):
            text = text.replace(piece, "******")
        return text

    def afterwards(self, terminal, home, typed, command, case):
        wrong, pieces = [], self.pieces(typed)
        if not terminal.at_the_shell():
            # Still running: end it, and see what it leaves.
            for pid, _ in terminal.job():
                try:
                    os.kill(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            terminal.until(terminal.at_the_shell, 5)
        terminal.read(0.5)
        try:
            after = terminal.settings()
            if after != terminal.before:
                wrong.append("the terminal isn't as it was: " + self.changed(terminal))
            terminal.type("exit\n", 0)
            terminal.read(1)
        except AssertionError as error:
            wrong.append(self.hide(str(error), typed))
        shown = terminal.text()
        if any(piece in shown for piece in pieces):
            wrong.append("what was typed shows on the screen")
        if MENU in shown:
            wrong.append("Erlang's Ctrl-C menu appeared")
        if "not found" in shown:
            wrong.append("the shell got some of it as a command")
        if terminal.history.exists() and any(piece in terminal.history.read_text() for piece in pieces):
            wrong.append("it is in the shell's history")
        kept = self.files_with(home, typed)
        allowed = {"accounts.json"} if command != "own-key" else set()
        if kept - allowed - {"history"}:
            wrong.append("it is in " + ", ".join(sorted(kept - allowed - {"history"})))
        return wrong

    def changed(self, terminal):
        now = termios.tcgetattr(terminal.fd)[3]
        flags = {name: bool(now & getattr(termios, name)) for name in ("ECHO", "ICANON", "ISIG")}
        said = terminal.enter("stty -a")
        off = [name for name in ("echo", "icanon", "isig") if re.search(r"(^|\s)-%s(\s|;|$)" % name, said)]
        return "off: %s" % ", ".join(off) if off else "settings differ (%s)" % flags

    def files_with(self, home, typed):
        """The files under `home` (crash dumps, logs and state alike) that hold
        six characters in a row of what was typed."""
        pattern = home / "pattern"
        pattern.write_text("\n".join(sorted(self.pieces(typed))) + "\n")
        looked = subprocess.run(["sudo", "-n"] * ((home / "state").owner() != getpass.getuser())
                                + ["grep", "-rlaF", "--exclude=pattern", "-f", str(pattern), str(home)],
                                capture_output=True, text=True).stdout
        pattern.unlink()
        return {pathlib.Path(line).name for line in looked.splitlines()}

    def close(self):
        if self.ssh:
            self.ssh.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--copy", required=True)
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--sudo-user", default="at_mcp")
    parser.add_argument("--under", metavar="SHELL", help='run the release\'s script with this, such as "%s"' % BASH)
    parser.add_argument("--only", help="only the cases whose name holds this")
    parser.add_argument("--allow-missing", action="store_true", help="cases that can't run here don't fail the check")
    parser.add_argument("--show", action="store_true", help="show what the person saw, for each failure")
    parser.add_argument("release", type=pathlib.Path)
    args = parser.parse_args()
    root = pathlib.Path(tempfile.mkdtemp(prefix="at_mcp-terminal-"))
    # The sudo cases' user has to reach its own state folder in it.
    root.chmod(0o755)
    check, begun = Check(Copy(args.copy), args.release.resolve(), root, args.sudo_user, args.under), time.monotonic()
    names = [name for name in CASES if not args.only or args.only in name]
    absent = {name: check.missing(CASES[name]) for name in names}
    results = {}

    def one(job):
        command, name = job
        try:
            results[job] = check.run(command, name)
        except Exception as error:  # noqa: BLE001 -- the other cases still say what they can
            results[job] = ["%s: %s" % (type(error).__name__, str(error)[:400])], "", None
        print("%3d s  %-8s %-32s %s" % (time.monotonic() - begun, command, name, "FAIL" if results[job][0] else "pass"),
              flush=True)
    try:
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
            list(pool.map(one, [(c, n) for n in names if not absent[n] for c in COMMANDS]))
    finally:
        check.close()
        if any(CASES[name].how == "sudo" and not absent[name] for name in names):
            subprocess.run(["sudo", "-n", "chown", "-R", getpass.getuser(), str(root)], check=True)
        shutil.rmtree(root)
    def table(some):
        print("\n| Case | %s |\n| --- |%s" % (" | ".join(COMMANDS), " --- |" * len(COMMANDS)))
        for name in some:
            cells = ["not run: " + absent[name]] * 3 if absent[name] else [
                "; ".join(results[c, name][0]) or ", ".join(filter(None, ("pass", results[c, name][2]))) for c in COMMANDS]
            print("| %s | %s |" % (name, " | ".join(cells)))
    table([name for name in names if CASES[name].required])
    extra = [name for name in names if not CASES[name].required]
    if extra:
        print("\nReported only, never a failure:")
        table(extra)
    bad = [job for job in results if results[job][0]]
    failed = [job for job in bad if CASES[job[1]].required]
    if args.show:
        for command, name in bad:
            print("\n--- %s, %s\n%s" % (command, name, results[command, name][1][-1500:]))
    skipped = [name for name in names if absent[name]]
    judged = [job for job in results if CASES[job[1]].required]
    print("\n%d of %d failed%s%s, in %d s" % (
        len(failed), len(judged), "; %d cases not run" % len(skipped) if skipped else "",
        "; reported only: %d of %d left something" % (len(bad) - len(failed), len(results) - len(judged)) if extra else "",
        time.monotonic() - begun))
    return 1 if failed or (skipped and not args.allow_missing) else 0


if __name__ == "__main__":
    sys.exit(main())
