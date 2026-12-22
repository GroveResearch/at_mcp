"""Upgrade from each published release to a new one, and roll back, with real
accounts on a test copy of Delvetown.

Usage: python3 scripts/upgrade_matrix.py --copy COPY.json NEW [OLD ...]

NEW is a built release (a directory, or its tarball). Each OLD is a published
version, fetched from its GitHub release and checked against its .sha256, or a
directory; without any, the versions in OLD_VERSIONS. COPY.json says where the
running test copy is (scripts/support/town_copy.py). Every version runs side
by side with its own installation, accounts and group, so it takes about as
long as one. It prints a table, version by check, and exits 1 when a check
failed. `--report FILE` also writes the table and each cell's evidence as
Markdown; `--keep DIR` keeps the logs there.

upgrade_rollback_check.py checks AtMcp's own files between two releases against
a stand-in server. This one checks what a person would notice: notes, groups,
sign-ins, pairing, the write limit and stops, as the real servers answer.

For each OLD:

1. The account server has agents' own spaces off, as it did when the older
   releases were current. OLD is installed and its accounts set up the way it
   does it: `p` (a person; the account's own login key) who starts a group,
   `a` and `s` (agents of `p`), `w` (a password, and a browser sign-in for
   groups and notes) and `x` (an app password, with a write limit of its own).
   Notes are written, one changed, one deleted; the group gets posts.
2. The server's own-spaces switch is turned on, as it since was, and more
   notes are written. `p` stops `s`.
3. Upgrade, as docs/operations.md says: unpack beside, repoint, restart.
   Nothing else is done. Every check runs.
4. Roll back, as it says. Every check runs again. A note made since the
   upgrade is looked for, one copied note is
   changed, one deleted and one made.
5. Upgrade again. Every check runs again, and `p` starts `s`. A change made
   while rolled back that isn't shown is brought back the way operations.md
   says.

What a cell says: `pass`, `FAIL`, or for a question rather than a check,
the answer (`kept`, `not kept`). `by hand` marks what OLD can't set up on a
current server, and so was put there as OLD would have left it.
"""

import argparse
import concurrent.futures
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent / "support"))
from release_run import poll  # noqa: E402
from town_copy import Copy, Refused, Town  # noqa: E402

OLD_VERSIONS = ["0.4.11", "0.5.3", "0.5.8", "0.6.3", "0.6.4"]
DOWNLOADS = "https://github.com/GroveResearch/at_mcp/releases/download/v{0}/at_mcp-{0}-linux-x86_64.tar.gz"
LIMIT = 6
# The notes copy runs 5 seconds after the start and every 100 seconds after.
COPY_WAIT = 130


def fetch(version, into):
    """A published release's tarball, checked against its .sha256."""
    url = DOWNLOADS.format(version)
    target = into / url.rsplit("/", 1)[1]
    if not target.exists():
        into.mkdir(parents=True, exist_ok=True)
        part = target.with_suffix(".part")
        with urllib.request.urlopen(url, timeout=120) as got, open(part, "wb") as out:
            shutil.copyfileobj(got, out)
        part.rename(target)
    with urllib.request.urlopen(url + ".sha256", timeout=60) as got:
        said = got.read().decode().split()[0]
    assert hashlib.sha256(target.read_bytes()).hexdigest() == said, "%s doesn't match its .sha256" % target
    return target


def version_of(release):
    """A release's version, from its releases/start_erl.data. A build of a
    branch says 0.0.0-dev: newer than every release."""
    data = (pathlib.Path(release) / "releases" / "start_erl.data").read_text().split()[1]
    if data.startswith("0.0.0"):
        return (999, 0, 0)
    return tuple(int(n) for n in re.findall(r"\d+", data)[:3])


class Run:
    """One old version's installation, from its accounts to the second upgrade."""

    def __init__(self, copy, old, new, examples, root):
        self.copy, self.old_source, self.new_source = copy, old, new
        self.label = old[0]
        self.town = Town(root, copy, examples, "from_" + self.label)
        self.cells, self.by_hand, self.dead = {}, {}, None
        self.expected = {}
        self.phase = ""
        self.stopped = set()
        self.posted = []

    # --- keeping results ---

    def cell(self, check, result, evidence):
        self.cells[(self.phase, check)] = (result, str(evidence)[:1500])

    def check(self, check, fn):
        try:
            self.cell(check, "pass", fn())
        except Exception as error:  # noqa: BLE001 -- a failed check is a result
            where = traceback.extract_tb(error.__traceback__)[-1]
            self.cell(check, "FAIL", "%s: %s (%s:%s)" % (type(error).__name__, error, where.name, where.lineno))

    # --- the installation ---

    def install(self, source, name):
        """operations.md's install block: unpack beside the others."""
        if source.is_dir():
            self.town.unpack(source, name)
        else:
            target = self.town.manager.prefix / "releases" / name
            target.mkdir(parents=True)
            subprocess.run(["tar", "--no-same-owner", "--strip-components=1", "-xzf", str(source),
                            "-C", str(target)], check=True)
        return version_of(self.town.manager.prefix / "releases" / name)

    def start(self):
        self.town.manager.start()
        # Not `ready`, which is false while an agent is stopped.
        poll(lambda: all(state == "ready" or name in self.stopped for name, state in self.town.states().items()))
        self.started = time.monotonic()
        # The clients keep the grants the old release gave them.
        for client in getattr(self, "clients", {}).values():
            client.session = None

    def switch(self, name, version):
        """Restart on another installed release, settings included."""
        self.town.manager.stop()
        self.town.use(name, version)
        self.start()

    # --- 1: the accounts, as OLD makes them ---

    def set_up(self):
        town, copy = self.town, self.copy
        self.old = self.install(self.old_source[1], "at_mcp-old")
        self.new = self.install(self.new_source, "at_mcp-new")
        if self.old < (0, 5):
            # The server's permission set for principals no longer has
            # create_agent's route: asked for by name, for the setup alone.
            town.setup_only = {"AT_MCP_AGENT_SCOPE": "rpc"}
            self.by_hand["create_agent"] = "needs AT_MCP_AGENT_SCOPE=rpc on a current server; set for the setup only"
        town.use("at_mcp-old", self.old)
        tag = self.label.replace(".", "") + tempfile.mktemp(dir="")[-4:].lower().replace("_", "0")
        self.p, self.w, self.x = (copy.person(n + tag) for n in "pwx")
        town.add_person("p", self.p)
        town.add_person("w", self.w)
        town.add_person("x", self.x, copy.app_password(self.x))
        self.start()
        why = town.own_key("p", self.p)
        if why:
            self.by_hand["p's login key"] = why
        if self.old < (0, 5):
            # create_agent wants its principal's public recovery key.
            spare = str(town.manager.root / "recovery.json")
            town.accounts(["rotation-key", "p", "--did-key", town.helper("key.generate", keyFile=spare)["didKey"]])
        town.sign_in_for_spaces("w", self.w)
        town.accounts(["write-quota", "x", "--limit", str(LIMIT)])
        town.reload()
        self.clients = {n: town.client(n) for n in "pwx"}
        self.agents = {}
        for n in "as":
            self.agents[n] = town.join(n, n + tag + ".test", self.p, self.clients["p"], self.old)
            self.clients[n] = town.client(n)
        poll(lambda: set(town.states().values()) == {"ready"})
        self.dids = dict(self.agents, p=self.p["did"], w=self.w["did"], x=self.x["did"])
        self.write_notes("1", ["p", "a", "s", "w"])
        self.start_group(tag)
        self.post_everywhere("under the old release")

    def notes(self, name):
        """{rkey: (title, text, tags)}, every page."""
        got, cursor = {}, None
        while True:
            page = self.clients[name].call("get_notes", limit=50, **({"cursor": cursor} if cursor else {}))
            for note in page["notes"]:
                got[note["rkey"]] = (note.get("title"), note["text"], sorted(note.get("tags") or []))
            cursor = page.get("cursor")
            if not cursor:
                return got

    def note(self, name, text, **more):
        made = self.clients[name].call("create_note", text=text, **more)
        self.expected.setdefault(name, {})[made["rkey"]] = (more.get("title"), text, sorted(more.get("tags", [])))
        self.where = getattr(self, "where", {})
        self.where[(name, made["rkey"])] = made["uri"].split("/town.delve.space.agent/")
        return made

    def write_notes(self, era, names):
        for name in names:
            call = self.clients[name].call
            self.note(name, "Plain note %s of %s" % (era, name))
            self.note(name, "Ünïcode ✓ 日本語 🌱\n\n- a list\n- \"quotes\" & <tags> %s" % era, title="Título %s" % era,
                      tags=["one", "två"])
            self.note(name, "long %s " % era + "words and more words. " * 1000, title="Long")
            changed = self.note(name, "before the change")
            call("update_note", rkey=changed["rkey"], cid=changed["cid"], text="after the change %s" % era)
            self.expected[name][changed["rkey"]] = (None, "after the change %s" % era, [])
            gone = self.note(name, "deleted")
            call("delete_note", rkey=gone["rkey"], cid=gone["cid"])
            del self.expected[name][gone["rkey"]]

    def start_group(self, tag):
        made = self.clients["p"].call("create_group", name="g" + tag, display_name="Group " + tag, join_policy="open")
        self.group = made.get("did") or made["group"]["did"]
        for name in ("a", "w", "s"):
            self.clients[name].call("join_group", group=self.group)
        groups = self.clients["p"].call("get_my_groups")["groups"]
        mine = next(g for g in groups if (g.get("did") or g["group"]["did"]) == self.group)
        found = re.findall(r"at:space/[^\"\s]+/town\.delve\.space\.feed/[^\"\s/]+", json.dumps(mine))
        self.feed = found[0]

    def post_everywhere(self, when):
        for name in ("p", "a", "w"):
            text = "%s posts %s" % (name, when)
            self.clients[name].call("post", space=self.feed, text=text)
            self.posted.append(text)

    # --- 2: the server's own-spaces switch is on ---

    def second_era(self):
        self.phase = "setup"
        self.town.setup_only = {}
        self.switch("at_mcp-old", self.old)
        for name in ("p", "a", "s", "w"):
            try:
                self.write_notes("2", [name])
            except Refused as refused:
                self.by_hand["%s's notes after the server's switch" % name] = "not written: " + str(refused)
        self.clients["p"].call("stop_agent", agent=self.dids["s"])
        self.stopped = {"s"}
        poll(lambda: self.refused("s"))
        self.old_spaces = {}
        for (name, rkey), parts in self.where.items():
            key = parts[1].split("/")[0]
            self.old_spaces.setdefault(name, {}).setdefault("%s/town.delve.space.agent/%s" % (parts[0], key), []).append(rkey)
        for _ in range(2):
            self.clients["x"].call("post", text="counted under the old release")
        self.used = 2
        self.list_before = self.town.accounts(["list"])["accounts"]
        self.cell("set up", "by hand" if self.by_hand else "pass", json.dumps({
            "by hand": self.by_hand, "notes": {n: len(v) for n, v in self.expected.items()},
            "in": {n: {s: len(r) for s, r in v.items()} for n, v in self.old_spaces.items()}}))

    def refused(self, name):
        """A stopped agent's note and its post are both refused: what was said."""
        said = {}
        for tool, arguments in (("create_note", {"text": "written while stopped"}), ("post", {"text": "posted while stopped"})):
            try:
                self.clients[name].call(tool, **arguments)
            except Refused as refused:
                said[tool] = refused.body.get("code") or refused.body
                continue
            raise AssertionError("%s by the stopped agent went through" % tool)
        return said

    # --- what a person would notice ---

    def notes_kept(self, name):
        def same():
            got = self.notes(name)
            missing = {k: v for k, v in self.expected[name].items() if got.get(k) != v}
            extra = {k: v for k, v in got.items() if k not in self.expected[name]}
            assert not missing and not extra, "missing or changed %s; not expected %s" % (
                {k: (v[1][:40], (got.get(k) or ("", "absent"))[1][:40]) for k, v in missing.items()},
                {k: v[1][:40] for k, v in extra.items()})
            return "%d notes, same titles, text and tags" % len(got)

        try:
            first = same()
            return first + ", at the first read"
        except (AssertionError, Refused):
            pass
        until = self.started + COPY_WAIT
        while True:
            try:
                return same() + ", %d s after the start" % (time.monotonic() - self.started)
            except (AssertionError, Refused):
                if time.monotonic() > until:
                    raise
                time.sleep(2)

    def old_copies(self):
        """Every note OLD wrote is still where OLD put it."""
        seen = {}
        for name in ("p", "a", "w"):
            for space, rkeys in self.old_spaces[name].items():
                got = self.town.old_notes(name, space)
                for rkey in rkeys:
                    want = self.expected_old.get((name, rkey))
                    if want is not None:
                        assert got.get(rkey) == want, (name, space, rkey, got.get(rkey), want[:60])
                seen["%s %s" % (name, space.rsplit("/", 1)[1])] = len(got)
        return seen

    def group_reads(self):
        read = {}
        for name in ("p", "a", "w"):
            texts = json.dumps(self.clients[name].call("get_space_feed", space=self.feed, limit=50), ensure_ascii=False)
            missing = [t for t in self.posted if t not in texts]
            assert not missing, "%s doesn't see %s" % (name, missing)
            read[name] = len(self.posted)
        return "each of p, a and w reads all %d posts" % len(self.posted)

    def group_deletes(self, when):
        """A post deleted from the group is gone for the others, who read it."""
        text = "a's post to delete, " + when
        made = self.clients["a"].call("post", space=self.feed, text=text)

        def seen(name):
            return text in json.dumps(self.clients[name].call("get_space_feed", space=self.feed, limit=50), ensure_ascii=False)

        poll(lambda: seen("p") and seen("w"), tries=15, pause=1)
        self.clients["a"].call("delete_post", uri=made["uri"])
        poll(lambda: not any(map(seen, "paw")), tries=15, pause=1)
        return "read by p and w, deleted by a, then gone for all three; " + self.group_reads()

    def group_posts(self, when):
        self.post_everywhere(when)
        poll(self.group_reads, tries=15, pause=1)
        return "p, a and w each posted; " + self.group_reads()

    def signs_in(self, name, when):
        """The old release's grant still opens it, and it posts in public."""
        state = self.town.states()[name]
        assert state == "ready", state
        text = "%s signs in %s" % (name, when)
        made = self.clients[name].call("post", text=text)
        assert text in self.copy.posts(self.dids[name]), made
        return "ready; posted publicly, read back from the server"

    def pairing(self):
        said = {}
        for name in "a":
            got = self.clients[name].call("get_principals", account=self.dids[name])["principals"]
            assert [(p["did"], p["confirmed"]) for p in got] == [(self.p["did"], True)], got
            said[name] = "p, confirmed"
        mine = json.dumps(self.clients["p"].call("get_my_agents"))
        for name in "as":
            assert self.dids[name] in mine, "%s isn't in p's agents: %s" % (name, mine[:500])
        return "a's principal is p, confirmed; p's agents are a and s"

    def limit_kept(self):
        """x's own limit and count are kept, and one more write is counted."""
        limit = self.town.write_limit("x")
        used = int(self.town.rpc('IO.puts(AtMcp.WriteQuota.status("%s").used)' % self.x["did"]))
        assert (limit, used) == (LIMIT, self.used), "limit %s, used %s; want %s, %s" % (limit, used, LIMIT, self.used)
        self.clients["x"].call("post", text="counted later")
        self.used += 1
        return "limit %d, %d used" % (limit, used)

    def held_to_limit(self):
        while self.used < LIMIT:
            self.clients["x"].call("post", text="up to the limit")
            self.used += 1
        try:
            self.clients["x"].call("post", text="over the limit")
        except Refused as refused:
            return "write %d refused: %s" % (LIMIT + 1, refused.body.get("code"))
        raise AssertionError("a write over the limit went through")

    def accounts_same(self):
        now = self.town.accounts(["list"])["accounts"]
        assert now == self.list_before, "was %s, is %s" % (self.list_before, now)
        return "%d accounts, listed the same" % len(now)

    def every_check(self, when, names=("p", "a", "w")):
        for name, kind in (("p", "own login key"), ("a", "agent's login key"), ("w", "password"), ("x", "app password")):
            if name != "x":
                self.check("signs in: " + kind, lambda: self.signs_in(name, when))
        self.check("signs in: app password, and write limit kept", self.limit_kept)
        self.check("accounts listed the same", self.accounts_same)
        self.check("stopped agent can't write", lambda: self.refused("s"))
        self.check("pairing", self.pairing)
        self.check("group: old posts read", self.group_reads)
        self.check("group: new posts", lambda: self.group_posts(when))
        self.check("group: deleted post", lambda: self.group_deletes(when))
        for name, kind in (("p", "own login key"), ("a", "agent"), ("w", "browser sign-in")):
            self.check("notes: " + kind, lambda: self.notes_kept(name))

    # --- 3, 4, 5 ---

    def upgrade(self):
        self.phase = "upgraded"
        self.expected_old = {(n, k): v[1] for n, notes in self.expected.items() for k, v in notes.items()}
        self.switch("at_mcp-new", self.new)
        self.every_check("after the upgrade")
        self.check("notes: old copies in place", self.old_copies)
        self.check("nothing sent outside", self.nothing_outside)
        self.since = {}
        for name in ("p", "a", "w"):
            try:
                self.since[name] = self.note(name, "made since the upgrade")["rkey"]
                self.cell("new note: " + name, "pass", "made and listed" if self.since[name] in self.notes(name) else "made")
            except Refused as refused:
                self.cell("new note: " + name, "FAIL", refused)

    def roll_back(self):
        self.phase = "rolled back"
        self.switch("at_mcp-old", self.old)
        whole = {n: dict(v) for n, v in self.expected.items()}
        for name, rkey in self.since.items():
            shown = rkey in self.notes(name)
            self.cell("note made since the upgrade: " + name, "kept" if shown else "not shown",
                      "get_notes %s it" % ("lists" if shown else "doesn't list"))
            if not shown:
                del self.expected[name][rkey]
        self.every_check("after the rollback")
        self.whole = whole
        # A copied note changed here, and one made here.
        self.edited, self.removed = {}, {}
        for name in ("p", "a", "w"):
            try:
                notes = self.notes(name)
                rkey = next(k for k, v in notes.items() if v[1] == "Plain note 1 of " + name)
                cid = self.clients[name].call("get_note", rkey=rkey)["cid"]
                self.clients[name].call("update_note", rkey=rkey, cid=cid, text="changed after the rollback")
                self.edited[name] = rkey
                gone = next(k for k, v in notes.items() if v[1] == "after the change 1")
                cid = self.clients[name].call("get_note", rkey=gone)["cid"]
                self.clients[name].call("delete_note", rkey=gone, cid=cid)
                self.removed[name] = gone
                made = self.clients[name].call("create_note", text="made after the rollback")["rkey"]
                self.whole[name][made] = (None, "made after the rollback", [])
            except (Refused, StopIteration) as error:
                self.cell("change and new note: " + name, "FAIL", repr(error))

    def upgrade_again(self):
        self.phase = "upgraded again"
        self.switch("at_mcp-new", self.new)
        self.expected = self.whole
        # The changed note is asked about on its own: which text is shown.
        for name, rkey in self.edited.items():
            self.expected[name].pop(rkey)
        for name, rkey in self.removed.items():
            self.expected[name].pop(rkey)
        real = self.notes
        self.notes = lambda n: {k: v for k, v in real(n).items() if k not in (self.edited.get(n), self.removed.get(n))}
        self.every_check("after the second upgrade")
        self.notes = real
        for name, rkey in self.edited.items():
            try:
                text = self.notes(name).get(rkey, (None, "absent", []))[1]
                self.cell("note changed while rolled back: " + name,
                          "kept" if text == "changed after the rollback" else "not kept", "the note reads %r" % text)
            except Refused as refused:
                self.cell("note changed while rolled back: " + name, "FAIL", refused)
        for name, rkey in self.removed.items():
            back = rkey in self.notes(name)
            self.cell("note deleted while rolled back: " + name, "comes back" if back else "stays deleted",
                      "get_notes %s it" % ("lists" if back else "doesn't list"))
        self.check("a note changed while rolled back is still in the old place", self.change_in_old_place)
        self.check("write limit still holds", self.held_to_limit)
        self.check("stopped agent starts again", self.started_again)
        self.check("nothing sent outside", self.nothing_outside)

    def lost_changes(self):
        return {n: k for n, k in self.edited.items()
                if self.cells[("upgraded again", "note changed while rolled back: " + n)][0] == "not kept"}

    def change_in_old_place(self):
        lost = self.lost_changes()
        for name, rkey in lost.items():
            space = next(s for s, keys in self.old_spaces[name].items() if rkey in keys)
            text = self.town.old_notes(name, space).get(rkey)
            assert text == "changed after the rollback", (name, text)
        return "read there for " + ", ".join(lost) if lost else "nothing to look for: every change was kept"

    def bring_back(self):
        """operations.md, "Roll back": a change the second upgrade didn't
        carry over is read on OLD and written again on NEW."""
        lost = self.lost_changes()
        if not lost:
            return
        self.phase = "brought back"
        self.switch("at_mcp-old", self.old)
        texts = {n: self.clients[n].call("get_note", rkey=k)["text"] for n, k in lost.items()}
        self.switch("at_mcp-new", self.new)
        for name, rkey in lost.items():
            def again():
                note = self.clients[name].call("get_note", rkey=rkey)
                self.clients[name].call("update_note", rkey=rkey, cid=note["cid"], text=texts[name])
                now = self.notes(name)[rkey][1]
                assert now == "changed after the rollback", now
                return "read on the old release, written with update_note on the new one"
            self.check("changed note: " + name, again)

    def started_again(self):
        self.clients["p"].call("start_agent", agent=self.dids["s"])
        self.town.reload()
        self.stopped = set()
        poll(lambda: self.town.states()["s"] == "ready")
        texts = self.copy.posts(self.dids["s"])
        assert "posted while stopped" not in texts, texts
        shown = self.notes_kept("s")
        self.clients["s"].call("post", text="s is back")
        return "s posts with its own key; nothing it tried while stopped is there; " + shown

    def nothing_outside(self):
        outside = self.town.foreign_hosts()
        assert not outside, outside
        return self.town.hosts()


def table(runs):
    rows = []
    for run in runs:
        for key in run.cells:
            if key not in rows:
                rows.append(key)
    phases = ["setup", "upgraded", "rolled back", "upgraded again", "brought back"]
    rows.sort(key=lambda key: phases.index(key[0]))
    out = ["| When | Check | " + " | ".join(run.label for run in runs) + " |", "|---" * (len(runs) + 2) + "|"]
    for key in rows:
        out.append("| %s | %s | %s |" % (key[0], key[1], " | ".join(run.cells.get(key, ("not run",))[0] for run in runs)))
    return "\n".join(out)


def evidence(runs):
    out = []
    for run in runs:
        out.append("\n## From %s\n" % run.label)
        if run.dead:
            out.append("Stopped: `%s`\n" % run.dead)
        for (phase, check), (result, said) in run.cells.items():
            out.append("- %s, %s: **%s**. %s" % (phase, check, result, said.replace("\n", " ")))
    return "\n".join(out)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--copy", required=True)
    parser.add_argument("--report", type=pathlib.Path)
    parser.add_argument("--keep", type=pathlib.Path)
    parser.add_argument("--downloads", type=pathlib.Path, default=pathlib.Path.home() / ".cache" / "at_mcp-releases")
    parser.add_argument("new", type=pathlib.Path)
    parser.add_argument("old", nargs="*", default=OLD_VERSIONS)
    args = parser.parse_args()
    copy = Copy(args.copy)
    new = args.new.resolve()
    examples = tempfile.mkdtemp(prefix="at_mcp-examples-")
    if new.is_dir():
        shutil.copytree(new / "examples", examples, dirs_exist_ok=True)
    else:
        subprocess.run(["tar", "-xzf", str(new), "-C", examples, "--strip-components=2", "--wildcards", "*/examples/*"], check=True)

    begun = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(len(args.old)) as pool:
        sources = list(pool.map(lambda o: pathlib.Path(o).resolve() if pathlib.Path(o).is_dir()
                                else fetch(o, args.downloads), args.old))
        copy.own_spaces(False)
        runs = [Run(copy, (o if s.is_file() else "%d.%d.%d" % version_of(s), s), new, examples,
                    tempfile.mkdtemp(prefix="at_mcp-matrix-")) for o, s in zip(args.old, sources)]

        def phase(name):
            def one(run):
                if run.dead:
                    return
                try:
                    getattr(run, name)()
                except Exception as error:  # noqa: BLE001 -- the other versions go on
                    run.dead = "%s: %s" % (name, error)
                    traceback.print_exc()
            list(pool.map(one, runs))
            print("%-14s done at %3d s" % (name, time.monotonic() - begun), file=sys.stderr, flush=True)

        try:
            phase("set_up")
            copy.own_spaces(True)
            for name in ("second_era", "upgrade", "roll_back", "upgrade_again", "bring_back"):
                phase(name)
        finally:
            for run in runs:
                if args.keep:
                    args.keep.mkdir(parents=True, exist_ok=True)
                    (args.keep / ("at_mcp-%s.log" % run.label)).write_text(run.town.manager.logs())
                    if run.town.request_log.exists():
                        shutil.copy(run.town.request_log, args.keep / ("requests-%s.jsonl" % run.label))
                run.town.manager.cleanup()
            shutil.rmtree(examples, ignore_errors=True)
    text = "# Upgrades to %s\n\n%s\n%s\n" % (new.name, table(runs), evidence(runs))
    if args.report:
        args.report.write_text(text)
    print(table(runs))
    for run in runs:
        if run.dead:
            print("%s stopped at %s" % (run.label, run.dead))
    failed = [run.label for run in runs if run.dead or any(c[0] == "FAIL" for c in run.cells.values())]
    print("FAILED: " + ", ".join(failed) if failed else "all versions passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
