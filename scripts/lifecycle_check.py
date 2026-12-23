"""An agent's whole life against a test copy of Delvetown, on a built release.

Usage: python3 scripts/lifecycle_check.py --copy COPY.json RELEASE

One person and two agents, each through the release's own commands and MCP
tools, with the real servers answering (scripts/support/town_copy.py says what
COPY.json holds and what keeps it off production):

  join    `setup`; it can't act until its principal lets it in
  pair    its principal lets it in with its key code; both sides say so
  notes   made, read by the agent and its principal, changed (a stale version
          refused), listed, deleted; not readable by a stranger
  stop    refused every write and the principal sees it stopped; the notes stay
  start   writes again with the same key, notes as they were
  signout its principal signs it out: it isn't stopped, and its key signs it in
          again by itself; signed out while stopped, it stays stopped
  unpair  the principal withdraws; both sides say so; the agent's notes and
          account stay its own; it names its principal again, who endorses it
  delete  refused without confirm; then the account is gone from its server,
          the other agent isn't, and the installation says so

Each step runs even when an earlier one failed, so one run says everything
that broke. Exits 1 when any did. About a minute; each run makes new accounts,
so it can run again on the same copy, or beside another.
"""

import argparse
import os
import pathlib
import shutil
import sys
import tempfile
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent / "support"))
from release_run import poll  # noqa: E402
from town_copy import Copy, Refused, Town  # noqa: E402

NEWEST = (999, 0, 0)


def refused(fn, *codes):
    """The code `fn` is refused with; one of `codes` when any are given."""
    try:
        got = fn()
    except Refused as error:
        code = error.body.get("code")
        assert not codes or code in codes, "refused with %s, want %s: %s" % (code, codes, error)
        return code
    raise AssertionError("not refused: %s" % str(got)[:300])


class Life:
    def __init__(self, copy, release, root):
        self.copy = copy
        self.town = Town(root, copy, release / "examples", "lifecycle")
        self.town.unpack(release, "at_mcp")
        self.town.use("at_mcp", NEWEST)
        self.tag = os.urandom(3).hex()

    def set_up(self):
        copy, town, tag = self.copy, self.town, self.tag
        self.p, self.q = copy.person("p" + tag), copy.person("q" + tag)
        for name, person in (("p", self.p), ("q", self.q)):
            town.add_person(name, person)
        town.manager.start()
        poll(town.ready)
        for name, person in (("p", self.p), ("q", self.q)):
            by_hand = town.own_key(name, person)
            assert by_hand is None, by_hand
        town.reload()
        self.principal, self.stranger = town.client("p"), town.client("q")
        copy.invite(self.p["did"], 2)
        copy.invite(self.p["did"], 2)
        return "a person with its own login key, and a stranger"

    def ask(self, name):
        asked = self.town.accounts(["setup", name, "--principal", self.p["handle"], "--handle",
                                    name + self.tag + ".test", "--service", self.copy.pds, "--format", "json"])
        assert asked["status"] == "pendingApproval", asked
        return asked["account"]["did"], asked["fingerprint"]

    def join(self):
        self.did, self.code = self.ask("a")
        self.other, other_code = self.ask("b")
        self.principal.call("endorse_agent", agent=self.other, key_code=other_code)
        self.agent = self.town.client("a")
        poll(lambda: self.town.states()["a"] == "down")
        code = poll(lambda: self.too_early(), tries=20, pause=1)
        return "waiting for its principal; a note before that is refused (%s)" % code

    def too_early(self):
        code = refused(lambda: self.agent.call("create_note", text="too early"))
        return code if code == "account_unavailable" else None

    def principals(self):
        got = self.principal.call("get_principals", account=self.did)["principals"]
        return [(p["did"], p["confirmed"]) for p in got]

    def mine(self, did=None):
        """The agent's row in its principal's get_my_agents."""
        rows = self.principal.call("get_my_agents")["agents"]
        return next((r for r in rows if r["did"] == (did or self.did)), None)

    def pair(self):
        assert self.mine() is None or "pending" in str(self.mine()).lower(), self.mine()
        self.principal.call("endorse_agent", agent=self.did, key_code=self.code)
        self.town.accounts(["setup", "a", "--resume"], check=False)
        self.town.reload()
        poll(lambda: self.town.states()["a"] == "ready", tries=60, pause=1)
        poll(lambda: self.principals() == [(self.p["did"], True)], tries=60, pause=1)
        row = self.mine()
        assert row, "not in get_my_agents"
        return "its key code lets it in; get_principals and get_my_agents both say so"

    def notes(self):
        call = self.agent.call
        text = "Ünïcode ✓ 日本語 🌱\n\n- a list & <tags>"
        self.note = call("create_note", text=text, title="First", tags=["one", "two"])
        self.kept = call("create_note", text="kept through everything")
        got = call("get_note", rkey=self.note["rkey"])
        assert (got["title"], got["text"], sorted(got["tags"])) == ("First", text, ["one", "two"]), got
        changed = call("update_note", rkey=self.note["rkey"], cid=got["cid"], text="changed")
        stale = refused(lambda: call("update_note", rkey=self.note["rkey"], cid=got["cid"], text="from a stale copy"))
        gone = call("create_note", text="to delete")
        call("delete_note", rkey=gone["rkey"], cid=gone["cid"])
        self.texts = {"changed", "kept through everything"}
        assert self.read_notes() == self.texts, self.read_notes()
        seen = self.principal.call("get_agent_space", agent=self.did)
        assert all(t in str(seen) for t in self.texts), seen
        try:
            shown = str(self.stranger.call("get_agent_space", agent=self.did))
        except Refused as error:
            shown = str(error)
        assert not any(t in shown for t in self.texts), shown
        assert changed["cid"] != got["cid"]
        return "made, read, changed, listed, deleted; read by its principal; a stale change is refused (%s); a stranger sees none" % stale

    def read_notes(self):
        return {n["text"] for n in self.agent.call("get_notes")["notes"]}

    def stop(self):
        self.principal.call("stop_agent", agent=self.did)
        said = [refused(lambda: self.agent.call("create_note", text="while stopped")),
                refused(lambda: self.agent.call("post", text="while stopped"))]
        row = self.mine()
        assert "stop" in str(row).lower(), row
        assert "while stopped" not in self.copy.posts(self.did)
        assert self.town.states()["b"] == "ready"
        return "its note and post are refused (%s); its principal sees it stopped; the other agent runs" % ", ".join(said)

    def start(self):
        self.principal.call("start_agent", agent=self.did)
        self.town.reload()
        poll(lambda: self.town.states()["a"] == "ready")
        self.agent.session = None
        assert self.read_notes() == self.texts, self.read_notes()
        self.agent.call("post", text="back")
        assert self.copy.posts(self.did) == ["back"], self.copy.posts(self.did)
        return "its own key signs it in again; notes as they were; it posts"

    def signout(self):
        principal, posted = self.principal, len(self.copy.posts(self.did))
        got = principal.call("revoke_agent_sessions", agent=self.did)
        assert got.get("login_key_kept"), got
        assert "stopped" not in str(self.mine()["state"]), self.mine()
        # Nobody starts it, and nothing is reloaded.
        poll(lambda: self.writes("after signing out"), tries=30, pause=1)
        assert len(self.copy.posts(self.did)) == posted + 1, self.copy.posts(self.did)
        principal.call("stop_agent", agent=self.did)
        principal.call("revoke_agent_sessions", agent=self.did)
        assert "stopped" in str(self.mine()["state"]), self.mine()
        code = refused(lambda: self.agent.call("post", text="stopped and signed out"))
        principal.call("start_agent", agent=self.did)
        self.town.reload()
        poll(lambda: self.town.states()["a"] == "ready")
        self.agent.session = None
        return "it posts again by itself; signed out while stopped, it stays stopped (%s) until it is started" % code

    def writes(self, text):
        try:
            return self.agent.call("post", text=text)
        except Refused:
            return None

    def unpair(self):
        refused(lambda: self.principal.call("withdraw_endorsement", agent=self.did))
        self.principal.call("withdraw_endorsement", agent=self.did, confirm=True)
        poll(lambda: (self.p["did"], True) not in self.principals(), tries=90, pause=1)
        assert self.copy.exists(self.did)
        after = poll(self.read_notes, tries=20, pause=1)
        assert after == self.texts, after
        broken = self.mine()
        # A principal that withdrew has left: the agent names it again first.
        self.agent.call("name_principal", handle=self.p["handle"])
        self.principal.call("endorse_agent", agent=self.did)
        poll(lambda: self.principals() == [(self.p["did"], True)], tries=90, pause=1)
        return "needs confirm; no longer confirmed (its principal's list says endorsed: %s); its account and notes stay; paired again" % (
            broken or {}).get("endorsed")

    def delete(self):
        needs = refused(lambda: self.principal.call("delete_agent", agent=self.did, confirm=False))
        assert self.copy.exists(self.did)
        # The server keeps an answer about a pair for up to 30 seconds, so one
        # paired again a moment ago may not be its principal's to delete yet.
        # Each try is a fresh key sign-in, of which at_mcp sends 20 in 5 minutes.
        at = time.monotonic()
        while True:
            try:
                self.principal.call("delete_agent", agent=self.did, confirm=True)
                break
            except Refused as error:
                if error.body.get("code") != "not_up_chain" or time.monotonic() - at > 60:
                    raise
                time.sleep(12)
        waited = time.monotonic() - at
        poll(lambda: not self.copy.exists(self.did), tries=30, pause=1)
        code = refused(lambda: self.agent.call("create_note", text="from beyond"))
        assert self.copy.exists(self.other), "the other agent's account is gone too"
        assert self.town.states()["b"] == "ready", self.town.status()
        self.town.accounts(["remove", "a"])
        self.town.reload()
        row = self.town.status().get("a", {})
        assert not row.get("configured") and not row.get("running"), row
        return "needs confirm (%s); then gone from its server (%d s after pairing again), and it can't write (%s); the other agent runs" % (
            needs, waited, code)

    def outside(self):
        assert not self.town.foreign_hosts(), self.town.foreign_hosts()
        return "every request went to the test copy: %s" % self.town.hosts()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--copy", required=True)
    parser.add_argument("--keep", type=pathlib.Path, help="keep the service's log here")
    parser.add_argument("release", type=pathlib.Path)
    args = parser.parse_args()
    root = tempfile.mkdtemp(prefix="at_mcp-lifecycle-")
    life = Life(Copy(args.copy), args.release.resolve(), root)
    failed, begun = [], time.monotonic()
    try:
        for step in ("set_up", "join", "pair", "notes", "stop", "start", "signout", "unpair", "delete", "outside"):
            at = time.monotonic()
            try:
                said, result = getattr(life, step)(), "pass"
            except Exception as error:  # noqa: BLE001 -- the later steps still say what they can
                said, result = "%s: %s" % (type(error).__name__, error), "FAIL"
                failed.append(step)
            print("%s  %-7s %4.1f s  %s" % (result, step, time.monotonic() - at, said[:900]), flush=True)
            if step == "set_up" and failed:
                break
    finally:
        if args.keep:
            shutil.copy(life.town.manager.log, args.keep)
        life.town.manager.cleanup()
    print("%s in %d s" % ("FAILED: " + ", ".join(failed) if failed else "all passed", time.monotonic() - begun))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
