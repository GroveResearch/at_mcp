#!/usr/bin/env python3
"""A password typed at at_mcp-accounts' prompt never shows and never reaches the shell.

Usage: scripts/hidden_prompt_check.py RELEASE_DIR [--sudo USER] [--ssh]

Runs the built release's `at_mcp-accounts` from an interactive shell in a
pseudo-terminal, against a PDS on this machine, and types at it as a person
does. Tests that hand the password in (`--password-stdin`, or a function) can't
see any of this: 0.6.8 and earlier printed the prompt and quit, so the password
was typed into the shell.

Each case checks the screen, the shell's history, that the terminal's echo is
as it was, and that nothing typed was left for the shell to run. `--sudo USER`
also runs it as docs/operations.md does (`sudo -u USER env ...`), and `--ssh`
over `ssh -t` and `ssh` to an sshd started here; both need that installed.

Most cases run in `dash`, which macOS has too: it leaves the terminal as the
command left it. A shell with line editing (bash, and so macOS's `sh`) turns
echo off itself at its prompt, and bash puts the terminal right after a command
that was killed, so neither shows what the command did.
"""
import concurrent.futures
import getpass
import glob
import http.server
import json
import os
import pty
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import threading
import time

SECRET = "typed-secret-7319"
WRONG = "wrong-secret-2846"
PROMPT = "App password (hidden):"
WAIT = 25


class PDS(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
        if body.get("password") == SECRET:
            name = body["identifier"]
            self.answer(200, {"did": "did:plc:" + name, "handle": name,
                              "accessJwt": "fixture-access", "refreshJwt": "fixture-refresh"})
        else:
            self.answer(401, {"error": "AuthenticationRequired", "message": "Invalid password"})

    def do_GET(self):
        self.answer(404, {"error": "NotFound"})

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class Terminal:
    """An interactive shell in a pseudo-terminal, and a person at it."""

    def __init__(self, root, name, shell="bash"):
        self.dir = os.path.join(root, name)
        os.makedirs(self.dir, exist_ok=True)
        os.chmod(self.dir, 0o777)
        self.history = os.path.join(self.dir, "history")
        self.file = os.path.join(self.dir, "accounts.json")
        self.master, self.slave = pty.openpty()
        self.screen = b""
        env = dict(os.environ, PS1="READY> ", HISTFILE=self.history, TERM="dumb", HOME=self.dir)
        args = ["bash", "--norc", "--noprofile", "-i"] if shell == "bash" else ["dash", "-i"]
        self.shell = subprocess.Popen(args, stdin=self.slave, stdout=self.slave, stderr=self.slave,
                                      env=env, cwd=self.dir, preexec_fn=self.own_terminal)
        threading.Thread(target=self.read, daemon=True).start()
        self.see("READY> ")
        if shell == "dash":
            # What the cases compare with: a shell that changes these at its
            # prompt would hide what the command did.
            self.settings = termios.tcgetattr(self.slave)
            assert self.echo(), "dash turned echo off at its own prompt"

    @staticmethod
    def own_terminal():
        import fcntl
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    def read(self):
        while True:
            try:
                data = os.read(self.master, 65536)
            except OSError:
                return
            if not data:
                return
            self.screen += data

    def text(self):
        return self.screen.decode("utf-8", "replace")

    def type(self, text):
        os.write(self.master, text.encode())

    def until(self, test, what):
        deadline = time.time() + WAIT
        while time.time() < deadline:
            if test():
                return
            time.sleep(0.02)
        raise AssertionError(f"waited {WAIT} s for {what}; the screen:\n{self.text()}")

    def see(self, text, count=1):
        self.until(lambda: self.text().count(text) >= count, repr(text))

    def flags(self):
        return termios.tcgetattr(self.slave)[3]

    def echo(self):
        return bool(self.flags() & termios.ECHO)

    def run(self, command):
        """Type a command; `ended` waits for it and gives its exit status."""
        self.at = len(self.screen)
        self.type(command + "; echo ENDED=$?.\n")

    def hidden(self):
        self.until(lambda: not self.echo(), "echo to go off")

    def ended(self):
        import re
        found = []

        def seen():
            found[:] = re.findall(r"ENDED=(\d+)\.", self.screen[self.at:].decode("utf-8", "replace"))
            return found

        self.until(seen, "the command to end")
        return int(found[0])

    def close(self):
        """What a person would see and keep; the shell writes its history as it exits."""
        before = self.text()
        self.type("echo ALIVE-$((40 + 2))\n")
        self.see("ALIVE-42")
        self.type("exit\n")
        self.shell.wait(WAIT)
        history = open(self.history).read() if os.path.exists(self.history) else ""
        os.close(self.slave)
        return before, history


def pids(terminal, what):
    """This terminal's processes whose command line holds `what`."""
    out = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid=", "-o", "args="],
                         capture_output=True, text=True, check=True).stdout
    rows = [line.split(None, 2) for line in out.splitlines()]
    below = {terminal.shell.pid}
    for _ in rows:
        more = {int(r[0]) for r in rows if int(r[1]) in below} - below
        if not more:
            break
        below |= more
    return [int(r[0]) for r in rows if int(r[0]) in below and len(r) > 2 and what in r[2]]


class Checks:
    def __init__(self, release, root, port):
        self.accounts = os.path.join(os.path.abspath(release), "bin", "at_mcp-accounts")
        self.root = root
        self.port = port

    def command(self, t, verb="add", name="alice", before="", after=""):
        if verb == "own-key":
            # It asks only for an account on the town's own server: this one.
            here = f"did:web:127.0.0.1%3A{self.port}"
            before += f"env AT_MCP_NETWORK=delve AT_MCP_TOWN_PDS_DID={here} AT_MCP_APPVIEW={here} "
        extra = f" --handle {name} --service http://127.0.0.1:{self.port}" if verb == "add" else ""
        return f"{before}{self.accounts} --file {t.file} {verb} {name}{extra}{after}"

    def clean(self, t, typed=(SECRET,)):
        """Nothing typed is on the screen, in the history, or was run; echo is back."""
        # A person goes on typing: it shows again, once the shell reads.
        t.until(lambda: bool(t.flags() & termios.ISIG), "the terminal's own settings")
        screen, history = t.close()
        for secret in (*typed, "LEFTOVER"):
            assert secret not in screen, f"{secret} shows on the screen:\n{screen}"
            assert secret not in history, f"{secret} is in the shell's history:\n{history}"
            assert secret not in t.text(), f"{secret} was left for the shell:\n{t.text()}"
        # Ctrl-C reaches the runtime too, whose own menu would take the next line typed.
        for menu in ("BREAK:", "(a)bort"):
            assert menu not in t.text(), f"the Erlang runtime's menu shows:\n{t.text()}"

    def saved(self, t):
        return os.path.exists(t.file) and SECRET in open(t.file).read()

    # The terminal as the command left it (dash changes nothing there).
    def echo_back(self, t):
        t.until(t.echo, "echo to come back")
        now = termios.tcgetattr(t.slave)
        assert now == t.settings, f"the terminal's settings changed: {t.settings} to {now}"

    def right_password(self):
        t = Terminal(self.root, "right")
        t.run(self.command(t))
        t.see(PROMPT)
        assert not t.echo(), "echo is on at the prompt"
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        assert self.saved(t), t.text()
        # Another command at the same prompt: `update` asks too.
        t.run(self.command(t, "update"))
        t.see(PROMPT, 2)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        self.clean(t)

    def echo_as_it_was(self):
        t = Terminal(self.root, "sh", "dash")
        t.run(self.command(t))
        t.see(PROMPT)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        self.echo_back(t)
        self.clean(t)

    def wrong_password(self):
        t = Terminal(self.root, "wrong", "dash")
        t.run(self.command(t))
        t.see(PROMPT)
        t.type(WRONG + "\n" + "echo LEFT" + "OVER\n")
        assert t.ended() == 1, t.text()
        assert "Login failed" in t.text(), t.text()
        self.echo_back(t)
        self.clean(t, (WRONG,))

    def typed_before_the_prompt(self):
        """Thrown away: neither shown, nor the password, nor left for the shell."""
        t = Terminal(self.root, "early", "dash")
        t.run(self.command(t))
        t.hidden()
        assert PROMPT not in t.text(), "the prompt came first: nothing was typed early"
        t.type(WRONG + "\necho LEFTOVER\nhalf-a-line")
        t.see(PROMPT)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        assert self.saved(t), t.text()
        self.echo_back(t)
        self.clean(t, (SECRET, WRONG, "half-a-line"))

    def corrected(self):
        """Backspace and Ctrl-U edit the line; no TERM is needed."""
        t = Terminal(self.root, "corrected", "dash")
        t.run(self.command(t, before="env -u TERM "))
        t.see(PROMPT)
        erase = termios.tcgetattr(t.slave)[6][termios.VERASE].decode()
        t.type(WRONG + "\x15" + SECRET + "xy" + erase * 2 + "\n")
        assert t.ended() == 0, t.text()
        assert self.saved(t), t.text()
        self.echo_back(t)
        self.clean(t, (SECRET, WRONG))

    def not_asked_in_vain(self):
        """A command that can't go ahead says so without asking."""
        t = Terminal(self.root, "in-vain", "dash")
        t.run(self.command(t, "update", "nobody"))
        assert t.ended() == 1, t.text()
        assert PROMPT not in t.text(), t.text()
        self.echo_back(t)
        self.clean(t)

    def echo_that_stays_on(self):
        """If echo can't be turned off, nothing is asked for."""
        t = Terminal(self.root, "stays-on", "dash")
        real = shutil.which("stty")
        fake = os.path.join(t.dir, "bin")
        os.makedirs(fake)
        open(f"{fake}/stty", "w").write(f'#!/bin/sh\ncase "$*" in *-echo*) exit 1 ;; esac\nexec {real} "$@"\n')
        os.chmod(f"{fake}/stty", 0o755)
        t.run(self.command(t, before=f"PATH={fake}:$PATH "))
        assert t.ended() == 1, t.text()
        self.refused(t.text())
        # Nor with --password-stdin typed there: told a way that works, not that one again.
        t.run(self.command(t, before=f"PATH={fake}:$PATH ", after=" --password-stdin"))
        assert t.ended() == 1, t.text()
        said = t.screen[t.at:].decode("utf-8", "replace")
        self.refused(said)
        assert "--password-stdin < FILE" in said and "not typed" in said, said
        self.echo_back(t)
        self.clean(t)

    def nowhere_to_ask(self):
        """The prompt can't be written: the command ends, and the terminal is put back."""
        for name, after, ends in (("pipe", " 2>&1 | true", (0,)), ("closed", " 2>&-", (1, 2))):
            t = Terminal(self.root, "nowhere-" + name, "dash")
            t.run(self.command(t, after=after))
            t.hidden()
            t.type(SECRET)
            assert t.ended() in ends, t.text()
            self.echo_back(t)
            assert not self.saved(t)
            self.clean(t)

    def interrupted(self):
        for shell in ("dash", "bash"):
            t = Terminal(self.root, "interrupt-" + shell, shell)
            t.run(self.command(t))
            t.see(PROMPT)
            # Ctrl-Z doesn't leave the shell with echo off: it does nothing.
            t.type("\x1a" + SECRET)
            time.sleep(0.3)
            t.type("\x03")
            self.next_prompt(t, 2)
            self.echo_back(t) if shell == "dash" else None
            assert not self.saved(t)
            self.clean(t)

    def ctrl_y(self):
        """Nor does Ctrl-Y, which suspends on macOS and the BSDs (dsusp) when the line is read."""
        t = Terminal(self.root, "ctrl-y", "dash")
        t.run(self.command(t))
        t.see(PROMPT)
        t.type("\x19" + WRONG + "\n")
        assert t.ended() == 1, t.text()
        assert "Login failed" in t.text(), t.text()
        self.echo_back(t)
        self.clean(t, (WRONG,))

    def interrupted_often(self):
        """Whether the runtime answers Ctrl-C itself depends on timing, so many times over."""
        t = Terminal(self.root, "interrupt-often", "dash")
        self.stdin(t)
        for turn in range(18):
            verb, name = (("add", "bob"), ("update", "alice"), ("own-key", "alice"))[turn % 3]
            t.run(self.command(t, verb, name))
            t.see("(hidden", turn + 1)
            time.sleep(turn % 6 * 0.15)
            t.type(SECRET + "\x03")
            self.next_prompt(t, turn + 2)
            self.echo_back(t)
        assert "bob" not in open(t.file).read()
        self.clean(t)

    def interrupted_early(self):
        t = Terminal(self.root, "interrupt-early", "dash")
        t.run(self.command(t))
        t.hidden()
        t.type(SECRET + "\x03")
        self.next_prompt(t, 2)
        self.echo_back(t)
        self.clean(t)

    def next_prompt(self, t, count):
        t.until(lambda: t.text().count("READY> ") >= count or "ENDED=1" in t.screen[t.at:].decode("utf-8", "replace"), "the shell's prompt")

    def killed(self, name, what, sig):
        t = Terminal(self.root, "killed-" + name, "dash")
        t.run(self.command(t))
        t.see(PROMPT)
        t.type(SECRET)
        time.sleep(0.3)
        found = pids(t, what)
        # The script itself comes before what it starts.
        os.kill(min(found), sig)
        t.ended()
        self.echo_back(t)
        t.until(lambda: not pids(t, "beam.smp"), "the runtime to end")
        assert not self.saved(t)
        assert not glob.glob(t.dir + "/**/erl_crash.dump", recursive=True), "a crash dump was written"
        self.clean(t)

    def script_terminated(self):
        self.killed("script", "bin/at_mcp-accounts", signal.SIGTERM)

    def script_hung_up(self):
        self.killed("script-hup", "bin/at_mcp-accounts", signal.SIGHUP)

    def runtime_killed(self):
        self.killed("runtime", "beam.smp", signal.SIGKILL)

    def timed_out(self):
        if not shutil.which("timeout"):
            return "skipped: no timeout command"
        for name, how in (("timeout", "timeout 7 "), ("timeout-foreground", "timeout --foreground 7 ")):
            t = Terminal(self.root, name, "dash")
            t.run(self.command(t, before=how))
            t.see(PROMPT)
            t.type(SECRET)
            assert t.ended() == 124, t.text()
            self.echo_back(t)
            self.clean(t)

    def in_the_background(self):
        t = Terminal(self.root, "background")
        t.type(self.command(t, after=" &\n"))
        t.see("--password-stdin")
        self.refused(t.text())
        self.clean(t)

    def refused(self, said):
        assert "Nothing was asked for" in said and "--password-stdin" in said, said
        assert PROMPT not in said, said

    def no_terminal(self):
        for stdin in (subprocess.DEVNULL, subprocess.PIPE):
            for verb in ("add", "update"):
                t = Terminal(self.root, "none")
                if verb == "update":
                    self.stdin(t)
                done = subprocess.run(["sh", "-c", self.command(t, verb)], capture_output=True, text=True,
                                      start_new_session=True, timeout=WAIT,
                                      **({"input": SECRET + "\n"} if stdin == subprocess.PIPE else {"stdin": stdin}))
                assert done.returncode == 1, done
                self.refused(done.stderr)
                assert SECRET not in done.stdout + done.stderr
                t.close()
                shutil.rmtree(t.dir)

    def stdin(self, t):
        done = subprocess.run(["sh", "-c", self.command(t, after=" --password-stdin")], capture_output=True,
                              text=True, input=SECRET + "\n", timeout=WAIT)
        assert done.returncode == 0, done
        assert SECRET not in done.stdout + done.stderr

    def stdin_at_a_terminal(self):
        """--password-stdin with nothing piped in asks as the prompt does."""
        t = Terminal(self.root, "stdin-terminal", "dash")
        t.run(self.command(t, after=" --password-stdin"))
        t.see(PROMPT)
        assert not t.echo(), "echo is on while the password is read"
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        assert self.saved(t), t.text()
        self.echo_back(t)
        # What was advised for 0.6.8 and earlier, with echo turned off by hand.
        t.run(self.command(t, "update", before="stty -echo; ", after=" --password-stdin; was=$?; stty echo; (exit $was)"))
        t.see(PROMPT, 2)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        self.echo_back(t)
        # The same option, written with its value.
        t.run(self.command(t, "update", after=" --password-stdin=true"))
        t.see(PROMPT, 3)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        self.echo_back(t)
        self.clean(t)

    def stdin_never_at_a_terminal(self):
        """Where the script can't ask, --password-stdin doesn't read the terminal either."""
        for name, before, after in (
            # An option it doesn't know: it takes "hi" for the command.
            ("unknown-option", "--note hi ", " --password-stdin"),
            ("unknown-option-value", "--note hi ", " --password-stdin=true"),
            # In the background when it starts, and brought back after.
            ("background-stdin", "", " --password-stdin & sleep 1; fg"),
        ):
            t = Terminal(self.root, name)
            command = self.command(t, after=after).replace(" --file ", f" {before}--file ", 1)
            t.run(command)
            # It ends by itself: nothing is typed, and nothing is waited for.
            assert t.ended() != 0, t.text()
            assert PROMPT not in t.text(), t.text()
            assert not os.path.exists(t.file), t.text()
            self.clean(t)

    def own_key(self):
        t = Terminal(self.root, "own-key", "dash")
        self.stdin(t)
        t.run(self.command(t, "own-key"))
        t.see("(hidden; it isn't stored):")
        assert not t.echo()
        t.type(WRONG + "\n")
        assert t.ended() == 1, t.text()
        self.echo_back(t)
        self.clean(t, (SECRET, WRONG))

    def with_sudo(self, user):
        t = Terminal(self.root, "sudo", "dash")
        t.run(self.command(t, before=f"sudo -n -u {user} env LANG=C.UTF-8 "))
        t.see(PROMPT)
        t.type(SECRET + "\n")
        assert t.ended() == 0, t.text()
        self.echo_back(t)
        t.run(self.command(t, name="bob", before=f"sudo -n -u {user} env LANG=C.UTF-8 "))
        t.see(PROMPT, 2)
        t.type(SECRET + "\x03")
        self.next_prompt(t, 3)
        self.echo_back(t)
        self.clean(t)

    def with_ssh(self):
        d = os.path.join(self.root, "sshd")
        os.makedirs(d, mode=0o700)
        for key in ("host", "user"):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{d}/{key}"], check=True)
        shutil.copy(f"{d}/user.pub", f"{d}/authorized")
        port = self.port + 1
        open(f"{d}/config", "w").write(
            f"Port {port}\nListenAddress 127.0.0.1\nHostKey {d}/host\nPidFile {d}/pid\n"
            f"AuthorizedKeysFile {d}/authorized\nStrictModes no\nUsePAM no\n")
        sshd = subprocess.Popen([shutil.which("sshd") or "/usr/sbin/sshd", "-D", "-e", "-f", f"{d}/config"],
                                stderr=open(f"{d}/log", "w"))
        try:
            time.sleep(1)
            ssh = (f"ssh -p {port} -i {d}/user -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
                   f"-o LogLevel=ERROR {getpass.getuser()}@127.0.0.1")
            t = Terminal(self.root, "ssh", "dash")
            t.run(f"{ssh} -t '{self.command(t)}'")
            t.see(PROMPT)
            t.type(SECRET + "\n")
            assert t.ended() == 0, t.text() + open(f"{d}/log").read()
            t.run(f"{ssh} '{self.command(t, name='bob')}'")
            t.ended()
            self.refused(t.text()[t.text().index("Nothing was asked"):])
            self.echo_back(t)
            self.clean(t)
        finally:
            sshd.terminate()


def main():
    args = sys.argv[1:]
    release = args.pop(0)
    if not shutil.which("dash"):
        sys.exit("this check needs dash (see the top of the script)")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), PDS)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = tempfile.mkdtemp(prefix="hidden-prompt-")
    os.chmod(root, 0o755)
    c = Checks(release, root, server.server_port)
    cases = [c.right_password, c.echo_as_it_was, c.wrong_password, c.typed_before_the_prompt, c.corrected,
             c.not_asked_in_vain, c.echo_that_stays_on, c.nowhere_to_ask, c.interrupted,
             c.interrupted_often, c.interrupted_early, c.ctrl_y, c.script_terminated, c.script_hung_up, c.runtime_killed, c.timed_out,
             c.in_the_background, c.no_terminal, c.stdin_at_a_terminal, c.stdin_never_at_a_terminal, c.own_key]
    named = [(f.__name__, f) for f in cases]
    if "--sudo" in args:
        user = args[args.index("--sudo") + 1]
        named.append(("with_sudo", lambda: c.with_sudo(user)))
    if "--ssh" in args:
        named.append(("with_ssh", c.with_ssh))
    failed = 0
    # Three at a time: each starts the runtime, which is a second of work.
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        for name, run in [(n, pool.submit(f)) for n, f in named]:
            try:
                print(f"ok      {name}" + (f" ({said})" if (said := run.result()) else ""), flush=True)
            except Exception as error:
                failed += 1
                print(f"FAILED  {name}: {error}", flush=True)
    shutil.rmtree(root, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
