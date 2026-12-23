"""Every tool, from an account hosted outside Delvetown, on a built release.

Usage: python3 scripts/outside_account.py --copy COPY.json RELEASE

The account is on Bluesky's reference PDS and has joined Delvetown with an
invite. It calls every tool the release lists, once signed in with an app
password and once in the browser, side by side, and each answer is compared
with `EXPECTED` below:

  works      the tool answers, and where the effect can be read back from the
             server or another tool, it is there
  refuses    a refusal that says what is so, by code, retry advice and words
  known gap  a refusal that should be better or shouldn't be there, with the
             issue that tracks it
  untested   called, but the copy can't give a real answer: never judged

It fails on a tool with no expected result, on one that is expected and isn't
listed or was never called, and on any answer that differs from its row. That
includes a gap that is gone: whoever fixes it changes the row in the same pull
request. The answers in the table are from a reference PDS 0.7.3; an older one
without spaces refuses groups too.

About two and a half minutes: a new account's invite inbox takes about 90
seconds to be made. scripts/support/town_copy.py says what COPY.json holds and
what keeps this off production.
"""

import argparse
import base64
import collections
import concurrent.futures
import http.server
import json
import os
import pathlib
import re
import shutil
import struct
import sys
import tempfile
import threading
import time
import traceback
import zlib

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent / "support"))
from release_run import poll  # noqa: E402
from town_copy import Copy, Refused, Town, http_json  # noqa: E402

NEWEST = (999, 0, 0)
SIGN_INS = ("app password", "browser")

Want = collections.namedtuple("Want", "kind code retry says issue")
WORKS = Want("works", None, None, (), None)


def refuses(code, retry, *says):
    return Want("refuses", code, retry, says, None)


def gap(issue, code, retry, *says):
    """`issue`: its number, or None for a gap nobody has filed."""
    return Want("known gap", code, retry, says, issue)


def untested(why):
    return Want("untested", None, None, (why,), None)


# --- What each tool answers: {"tool" or "tool: case": (app password, browser)}.
# A case with no row of its own has its tool's.

EXPECTED = {}


def expect(names, app, browser=None):
    for name in names if isinstance(names, (list, tuple)) else names.split():
        assert name not in EXPECTED, name
        EXPECTED[name] = (app, browser or app)


# Reading.
expect("""identity_status get_account_context get_membership get_invite_codes get_policy get_profile get_profiles
    get_author_feed get_posts get_post_images get_feed get_feed_info get_actor_feeds search_feeds get_list
    get_list_feed get_lists get_starter_pack get_starter_packs get_suggested_starter_packs get_suggested_follows
    search_actors search_posts get_thread get_thread_chain get_quotes get_likes get_actor_likes get_reposted_by
    get_follows get_followers get_relationships get_known_followers get_timeline get_notifications
    get_unread_count""", WORKS)
# Writing.
expect("""post set_post_interactions like unlike repost
    unrepost update_seen follow unfollow block get_blocks unblock mute get_mutes unmute
    pin_post unpin_post update_profile set_status put_record delete_record delete_post""", WORKS)
# Another's post on Delvetown, which these read before they write. The account's
# own server asks its own default AppView for it, which doesn't have it, so
# at_mcp has to ask Delvetown's (it does since #562).
expect(["reply", "post: a quote", "bookmark", "hide_reply", "unhide_reply", "detach_quote", "reattach_quote",
        "mute_thread", "unmute_thread", "get_record"], WORKS)
expect(["get_record: its own, just written", "reply: its own post", "bookmark: its own post", "get_bookmarks",
        "mute_thread: its own", "unmute_thread: its own"], WORKS)
# Lists and starter packs.
expect("""create_list add_to_list update_list remove_from_list delete_list create_starter_pack update_starter_pack
    delete_starter_pack set_list_opt_out mute_list get_moderation_lists unmute_list block_list unblock_list""", WORKS)
# Settings, labelers, bookmarks and drafts.
expect("""save_feed get_preferences unsave_feed set_preference get_notification_settings set_notification_setting
    subscribe_to_activity get_activity_subscriptions mute_word unmute_word get_labelers subscribe_labeler
    set_label_visibility unsubscribe_labeler unbookmark save_draft get_drafts
    delete_draft""", WORKS)
expect("preview_app_sign_in", refuses("upstream_rejected", "change_argument",
                                      "it does not offer agent authorization by key"))
expect("approve_app_sign_in", refuses("refused_before_sending", "change_argument", "hasn't been previewed"))

# Notes and the account's own space.
expect("""create_note get_notes get_note update_note delete_note put_space_record list_space_records get_space_record
    delete_space_record""",
       refuses("no_space_for_notes", "no", "only Delvetown's server does", "Signing in another way doesn't change that"))

# Groups. An app password can't join one, so what needs a member says so.
SIGN_IN = refuses("sign_in_needed", "no", "an app password, which can't give one", "Sign it in with at_mcp-accounts login")
NOT_A_MEMBER = refuses("refused_before_sending", "change_argument", "This account isn't")
NOT_ALLOWED = refuses("group_not_allowed", "no", "The group host didn't let this account do that")
expect("get_group_invites accept_group_invite join_group get_space_feed create_group add_group_admin list_notices", SIGN_IN,
       WORKS)
expect("set_group_notifications confirm_group_membership leave_group", NOT_A_MEMBER, WORKS)
expect(["post: in a group"], NOT_A_MEMBER, WORKS)
expect("report_in_group", refuses("refused_before_sending", "change_argument", "Only members of"), WORKS)
expect("""get_group_members invite_to_group get_join_requests approve_join_request deny_join_request
    remove_group_member""", NOT_ALLOWED, WORKS)
expect("get_my_groups get_my_group_moderation", WORKS)

# Agents and principals.
expect("endorse_agent withdraw_endorsement get_principals", WORKS)
expect("get_my_agents stop_agent start_agent", WORKS)
# It ends the agent's sessions and app passwords, and doesn't stop it.
expect("revoke_agent_sessions", WORKS)
expect("replace_key",
       gap(623, "refused_before_sending", "change_argument", "this account has no key_file"),
       gap(623, "upstream_failed", "now", "Trying again now is safe and may succeed"))
# The sign-in it is sent to doesn't help.
expect("get_agent_space hand_on",
       gap(647, "sign_in_needed", "no", "Sign it in with at_mcp-accounts login"),
       gap(647, "upstream_rejected", "change_argument", "Missing required scope"))
expect("name_principal withdraw_principal_name",
       refuses("naming_not_served", "no", "hosted outside Delvetown", "Its owner can, with the account's main password"))
expect("approve_key", refuses("approve_needs_app", "no", "Approve it in Delvetown"))
expect("delete_agent", refuses("delete_needs_app", "no", "from the Agents page in Delvetown"))
expect("""create_agent adopt_agent enroll_agent_key set_agent_status offer_agent_handoff get_agent_handoff_offers
    accept_agent_handoff request_principal make_code list_invites list_requests approve_request decline_request""",
       refuses("tool_retired", "no", "is retired"))

# What the copy can't answer.
expect("report", untested("the copy has no moderation service"))
expect("get_suggested_feeds", untested("the copy suggests no feeds"))
expect("appeal_group_moderation", untested("no group's decision to appeal"))
expect("preview_group_app approve_group_app", untested("only a made-up request to answer"))

# One command of the operator's.
OWN_KEY = "(at_mcp-accounts own-key)"
expect([OWN_KEY], refuses(1, None, "login keys work only on Delvetown's server"))


def picture(colour):
    """A 16 by 16 PNG of one colour, in base64."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + bytes(colour) * 16 for _ in range(16))
    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 16, 16, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    return base64.b64encode(data).decode()


class Site:
    """What the copy has no server for: a feed generator, and the web app's
    page of terms."""

    def __init__(self):
        site = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                kind, body = site.answer(self.path)
                self.send_response(200)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = "http://localhost:%d" % self.server.server_port
        self.did = "did:web:localhost%%3A%d" % self.server.server_port
        self.feed, self.posts = None, []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def answer(self, path):
        if path.startswith("/support"):
            return "text/html", (
                "<html><head><title>Terms</title></head><body><main id=\"public-reading\"><h1>Terms of Service</h1>"
                "<p>%s</p></main></body></html>" % ("These are the test terms. " * 30)).encode()
        if "did.json" in path:
            said = {"@context": ["https://www.w3.org/ns/did/v1"], "id": self.did, "service": [
                {"id": "#bsky_fg", "type": "BskyFeedGenerator", "serviceEndpoint": self.url}]}
        elif "describeFeedGenerator" in path:
            said = {"did": self.did, "feeds": [{"uri": self.feed}]}
        else:
            said = {"feed": [{"post": uri} for uri in self.posts]}
        return "application/json", json.dumps(said).encode()


def has(text):
    return lambda got: text in json.dumps(got)


class Visit:
    """One outside account, `x`, signed in one way, calling every tool. `o`
    and `o2` are members of Delvetown; `a` is an agent `x` endorses."""

    STEPS = ("reading", "writing", "lists", "settings", "spaces", "groups", "agents", "invites", "own_key")

    def __init__(self, copy, release, root, sign_in):
        self.copy, self.sign_in, self.column = copy, sign_in, SIGN_INS.index(sign_in)
        self.tag, self.seen, self.notes = os.urandom(3).hex(), {}, []
        self.site = Site()
        self.town = Town(root, copy, release / "examples", "outside" + self.sign_in[:3])
        self.town.unpack(release, "at_mcp")
        self.town.use("at_mcp", NEWEST)
        self.town.extra["AT_MCP_WEB_ORIGIN"] = self.site.url
        # Where an account hosted elsewhere reaches its agents: the copy's DID
        # gives no address with a port.
        self.town.extra["AT_MCP_TOWN_PDS_URL"] = copy.pds
        self.town.lay_out()

    # --- the accounts ---

    def account(self):
        return self.copy.outsider("x" + self.tag)

    def signs_in(self):
        if self.sign_in == "browser":
            self.town.sign_in_for_spaces("x", self.x)

    def set_up(self):
        copy, town = self.copy, self.town
        self.x = self.account()
        self.home = self.x.get("service", copy.pds)
        self.people = {name: copy.person(name + self.tag) for name in ("o", "o2", "a")}
        town.add_person("x", self.x, copy.app_password(self.x) if self.sign_in == "app password" else None)
        for name, person in self.people.items():
            town.add_person(name, person)
        town.manager.start()
        poll(town.ready)
        for name, person in self.people.items():
            by_hand = town.own_key(name, person)
            assert by_hand is None, by_hand
        self.signs_in()
        for name in ("x", "o", "o2"):
            town.accounts(["write-quota", name, "--limit", "1000"])
        town.reload()
        poll(lambda: set(town.states().values()) == {"ready"})
        self.clients = {name: town.client(name) for name in ("x", "o", "o2", "a")}
        self.did, self.o, self.o2, self.a = (p["did"] for p in (self.x, *self.people.values()))
        self.furnish()
        self.not_the_towns()

    def furnish(self):
        """What `o` and `o2` have for `x` to read and act on."""
        by, tag = self.by, self.tag
        by("o", "update_profile", display_name="Olive " + tag)
        self.first = by("o", "post", text="first from o " + tag)["uri"]
        self.second = by("o", "post", text="second from o " + tag)["uri"]
        self.pictured = by("o", "post", text="picture " + tag, images=[
            {"data": picture((9, 200, 9)), "mimeType": "image/png", "alt": "green"}])["uri"]
        self.list = by("o", "create_list", name="o list", purpose="curate")["uri"]
        self.blocklist = by("o", "create_list", name="o mod", purpose="moderation")["uri"]
        for uri in (self.list, self.blocklist):
            by("o", "add_to_list", actor=self.o2, list=uri)
        self.pack = by("o", "create_starter_pack", name="o pack", actors=[self.o2, self.did])["uri"]
        self.feed = "at://%s/town.delve.feed.generator/f1" % self.o
        self.site.feed, self.site.posts = self.feed, [self.first, self.second]
        now = "2026-01-01T00:00:00Z"
        self.write_record("o", "town.delve.feed.generator", "f1", {
            "did": self.site.did, "displayName": "o feed " + tag, "createdAt": now})
        self.write_record("o2", "town.delve.labeler.service", "self", {"createdAt": now, "policies": {
            "labelValues": ["odd"], "labelValueDefinitions": [{
                "identifier": "odd", "severity": "inform", "blurs": "none", "defaultSetting": "warn",
                "locales": [{"lang": "en", "name": "Odd", "description": "Odd"}]}]}})

    def not_the_towns(self):
        """A server outside Delvetown asks its own default AppView, which has
        none of Delvetown's posts, for whatever at_mcp doesn't address to
        Delvetown's. One that asks Delvetown's hides each such mistake."""
        try:
            self.copy.record(self.first, self.home, self.x["token"])
        except Refused:
            return
        raise SystemExit("refusing to run: the outside server's default AppView has Delvetown's posts. "
                         "Start it with another (PDS_BSKY_APP_VIEW_URL and PDS_BSKY_APP_VIEW_DID).")

    def write_record(self, name, collection, rkey, record):
        person = self.people[name]
        self.copy.xrpc("com.atproto.repo.putRecord", {
            "repo": person["did"], "collection": collection, "rkey": rkey, "validate": False,
            "record": {"$type": collection, **record}}, person["token"])

    def by(self, who, tool, /, **arguments):
        """A call by someone else than `x`, which has to work, in 20 seconds."""
        end = time.monotonic() + 20
        while True:
            try:
                return self.clients[who].call(tool, **arguments)
            except Refused:
                if time.monotonic() > end:
                    raise
                time.sleep(1)

    # --- one call as x, and what it was ---

    def want(self, name):
        row = EXPECTED.get(name) or EXPECTED.get(name.split(":")[0])
        return row and row[self.column]

    def call(self, name, ok=None, wait=0, /, **arguments):
        """Calls the tool of `name` ("tool" or "tool: case") and judges the
        answer. `ok` says from the answer, or asks elsewhere, whether it did
        what it says. For `wait` seconds a read or a refused call is made
        again; a write that was answered never is, only its check. {} when it
        was refused."""
        tool, want = name.split(":")[0], self.want(name)
        reads = tool.startswith(("get_", "search_"))
        end, got, wrong = time.monotonic() + wait, None, "not called"
        while True:
            if got is None or reads:
                got, refusal = None, None
                try:
                    got = self.clients["x"].call(tool, **arguments)
                except Refused as refused:
                    refusal = refused.body
            wrong = self.differs(want, got, refusal, ok)
            if not wrong or time.monotonic() > end:
                break
            time.sleep(1)
        self.saw(name, want, wrong, got if refusal is None else refusal)
        return got or {}

    @staticmethod
    def differs(want, got, refusal, ok=None):
        """How an answer isn't the expected one, or None."""
        if want is None:
            return "no expected result"
        if want.kind == "untested":
            return None
        if want.kind == "works":
            if refusal is not None:
                return "refused"
            try:
                return None if ok is None or ok(got) else "answered, but the effect isn't there"
            except (Refused, KeyError, TypeError) as error:
                return "answered, but its check failed: %r" % error
        if refusal is None:
            return "works now"
        missing = [s for s in want.says if s not in (refusal.get("message") or "")]
        if (refusal.get("code"), refusal.get("retry")) != (want.code, want.retry):
            return "another refusal: %s, retry %s" % (refusal.get("code"), refusal.get("retry"))
        return "no longer says %r" % missing[0] if missing else None

    def saw(self, name, want, wrong, answer):
        assert name not in self.seen, "called twice under one name: " + name
        self.seen[name] = {"expected": want.kind if want else None, "issue": want.issue if want else None,
                           "wrong": wrong, "answer": answer}

    # --- what a call did, read back ---

    def record(self, uri):
        return self.copy.record(uri, self.home if uri.startswith("at://" + self.did) else self.copy.pds)

    def stands(self, got):
        return self.record(got["uri"]) is not None

    def gone(self, uri):
        return lambda got: self.record(uri) is None

    def ask(self, tool, **arguments):
        return json.dumps(self.clients["x"].call(tool, **arguments))

    # --- the tools ---

    def reading(self):
        call, tag = self.call, self.tag
        call("identity_status", has(self.did))
        call("get_account_context", has(self.did))
        call("get_membership")
        call("get_invite_codes")
        call("get_policy", has("test terms"), page="terms")
        call("get_profile", has(self.did))
        call("get_profile: another's", has(self.o), actor=self.o)
        call("get_profiles", has(self.o), 10, actors=[self.o, self.did])
        call("get_author_feed", has(self.first), 15, actor=self.o)
        call("get_posts", has(self.first), 10, uris=[self.first])
        call("get_post_images", None, 10, uri=self.pictured)
        call("get_record", has("first from o"), 10, uri=self.first)
        call("get_feed", has(self.first), 10, feed=self.feed)
        call("get_feed_info", has(self.feed), 10, uris=[self.feed])
        call("get_actor_feeds", has(self.feed), 10, actor=self.o)
        call("search_feeds", has(self.feed), 10, query="o feed " + tag)
        call("get_suggested_feeds")
        call("get_list", has(self.o2), 10, uri=self.list)
        call("get_list_feed", list=self.list)
        call("get_lists", has(self.list), 10, actor=self.o)
        call("get_starter_pack", has(self.pack), 10, uri=self.pack)
        call("get_starter_packs", has(self.pack), 10, actor=self.o)
        call("get_suggested_starter_packs")
        call("get_suggested_follows")
        call("search_actors", has(self.o), 10, query="Olive " + tag)
        call("search_posts", has(self.first), 15, query="first from o " + tag)

    def writing(self):
        call, by, tag, first = self.call, self.by, self.tag, self.first
        mine = call("post", self.stands, text="mine " + tag, images=[
            {"data": picture((200, 9, 9)), "mimeType": "image/png", "alt": "red"}])["uri"]
        self.mine = mine
        call("get_record: its own, just written", has("mine " + tag), uri=mine)
        call("post: a quote", self.stands, text="quoting " + tag, quote=first)
        call("reply", self.stands, text="a reply " + tag, uri=first)
        reply = call("reply: its own post", self.stands, text="more " + tag, uri=mine)["uri"]
        poll(lambda: mine in json.dumps(by("o", "get_posts", uris=[mine])), tries=20, pause=1)

        gate = mine.replace("feed.post", "feed.threadgate")
        postgate = mine.replace("feed.post", "feed.postgate")
        theirs = by("o", "reply", text="reply by o " + tag, uri=mine)["uri"]
        quoted = by("o", "post", text="quote by o " + tag, quote=mine)["uri"]
        call("get_thread", has(theirs), 20, uri=mine)
        call("get_thread_chain", has(mine), 10, uri=theirs)
        call("get_quotes", has(quoted), 15, uri=mine)
        call("set_post_interactions", lambda got: self.record(gate), uri=mine, reply_rule=["following"])
        call("hide_reply", lambda got: theirs in json.dumps(self.record(gate)), 15, uri=theirs)
        call("unhide_reply", lambda got: theirs not in json.dumps(self.record(gate)), uri=theirs)
        call("detach_quote", lambda got: quoted in json.dumps(self.record(postgate)), 15, uri=quoted)
        call("reattach_quote", lambda got: quoted not in json.dumps(self.record(postgate)), uri=quoted)

        like = call("like", self.stands, uri=first)["uri"]
        call("get_likes", has(self.did), 15, uri=first)
        call("get_actor_likes", has(first), 10, actor=self.did)
        call("unlike", self.gone(like), uri=like)
        repost = call("repost", self.stands, uri=first)["uri"]
        call("get_reposted_by", has(self.did), 15, uri=first)
        call("unrepost", self.gone(repost), uri=repost)

        follow = call("follow", self.stands, actor=self.o)["uri"]
        by("o", "follow", actor=self.did)
        call("get_follows", has(self.o), 15, actor=self.did)
        call("get_followers", has(self.did), 15, actor=self.o)
        call("get_relationships", has(self.o), actor=self.did, others=[self.o])
        call("get_known_followers", actor=self.o)
        call("get_timeline", has(first), 15)
        call("get_notifications", has(self.o), 20, mark_read=False)
        call("get_unread_count")
        # It marks what the last page read showed, so what comes in after that
        # page stays unread: read and mark again.
        call("update_seen", lambda got: self.ask("get_notifications", mark_read=False) and self.ask("update_seen")
             and json.loads(self.ask("get_unread_count"))["count"] == 0, 10)
        call("unfollow", self.gone(follow), uri=follow)
        block = call("block", self.stands, actor=self.o2)["uri"]
        call("get_blocks", has(self.o2), 15)
        call("unblock", self.gone(block), uri=block)
        call("mute", lambda got: self.o2 in self.ask("get_mutes"), 10, actor=self.o2)
        call("get_mutes", has(self.o2), 10)
        call("unmute", lambda got: self.o2 not in self.ask("get_mutes"), 10, actor=self.o2)
        call("mute_thread", uri=first)
        call("unmute_thread", uri=first)
        call("mute_thread: its own", uri=mine)
        call("unmute_thread: its own", uri=mine)

        profile = "at://%s/town.delve.actor.profile/self" % self.did
        call("pin_post", lambda got: (self.record(profile) or {}).get("pinnedPost", {}).get("uri") == mine, 5, uri=mine)
        call("unpin_post", lambda got: not (self.record(profile) or {}).get("pinnedPost"), 5)
        call("update_profile", lambda got: "Name " + tag in self.ask("get_profile"), 15,
             display_name="Name " + tag, description="described")
        call("set_status", kind="live", url="https://www.twitch.tv/example", duration_minutes=30)
        call("set_status: clear", kind="clear")
        thing = "at://%s/com.example.thing/k1" % self.did
        call("put_record", self.stands, collection="com.example.thing", record={"a": 1}, rkey="k1")
        call("delete_record", self.gone(thing), collection="com.example.thing", rkey="k1")
        call("delete_post", self.gone(reply), uri=reply)

    def lists(self):
        call = self.call
        made = call("create_list", self.stands, name="x list", purpose="curate")["uri"]
        item = call("add_to_list", self.stands, 10, actor=self.o, list=made)["uri"]
        call("update_list", lambda got: self.record(made)["name"] == "x list 2", uri=made, name="x list 2")
        call("get_list: its own", has(self.o), 15, uri=made)
        call("remove_from_list", self.gone(item), 10, actor=self.o, list=made)
        call("delete_list", self.gone(made), uri=made)
        pack = call("create_starter_pack", self.stands, name="x pack", actors=[self.o])["uri"]
        call("update_starter_pack", lambda got: self.record(pack)["name"] == "x pack 2", uri=pack, name="x pack 2")
        call("delete_starter_pack", self.gone(pack), uri=pack)
        call("set_list_opt_out", list=self.pack, opted_out=True)
        call("set_list_opt_out: back", list=self.pack, opted_out=False)

        def on(kind):
            return self.blocklist in self.ask("get_moderation_lists", kind=kind)
        call("mute_list", lambda got: on("muted"), 10, uri=self.blocklist)
        call("get_moderation_lists", has(self.blocklist), 10, kind="muted")
        call("unmute_list", lambda got: not on("muted"), 10, uri=self.blocklist)
        call("block_list", lambda got: on("blocked"), 15, uri=self.blocklist)
        call("unblock_list", lambda got: not on("blocked"), 15, uri=self.blocklist)

    def settings(self):
        call, ask, tag = self.call, self.ask, self.tag
        call("save_feed", lambda got: self.feed in ask("get_preferences"), uri=self.feed)
        call("unsave_feed", lambda got: self.feed not in ask("get_preferences"), uri=self.feed)
        call("set_preference", lambda got: "newest" in ask("get_preferences"), kind="threads", sort="newest")
        call("get_preferences", has("newest"))
        before = call("get_notification_settings")
        call("set_notification_setting", lambda got: json.loads(ask("get_notification_settings")) != before,
             reason="like", push=False)
        call("follow: again", self.stands, actor=self.o)
        call("subscribe_to_activity", None, 15, actor=self.o, posts=True, replies=False)
        call("get_activity_subscriptions", has(self.o), 10)
        call("mute_word", lambda got: "spoiler" in ask("get_preferences"), value="spoiler")
        call("unmute_word", lambda got: "spoiler" not in ask("get_preferences"), value="spoiler")
        call("get_labelers", has(self.o2), 15, actors=[self.o2])
        call("subscribe_labeler", actor=self.o2)
        call("set_label_visibility", label="odd", labeler=self.o2, visibility="hide")
        call("report", reason="misleading_spam", subject=self.second, labeler=self.o2)
        call("unsubscribe_labeler", actor=self.o2)
        call("bookmark", lambda got: self.first in ask("get_bookmarks"), 10, uri=self.first)
        call("bookmark: its own post", lambda got: self.mine in ask("get_bookmarks"), 10, uri=self.mine)
        call("get_bookmarks", has(self.mine), 10)
        call("unbookmark", lambda got: self.mine not in ask("get_bookmarks"), 10, uri=self.mine)
        draft = call("save_draft", lambda got: "draft " + tag in ask("get_drafts"), 10, text="draft " + tag)
        call("get_drafts", has("draft " + tag), 10)
        call("delete_draft", lambda got: "draft " + tag not in ask("get_drafts"), 10, id=draft["id"])
        # Another app's sign-in at this account's own server.
        page = self.town.accounts(["login", "x", "--begin"])["url"]
        call("preview_app_sign_in", url=page)
        call("approve_app_sign_in", deny=True, url=page)

    def spaces(self):
        """A refused write leaves nothing to read: the later calls name a note
        and a record that aren't there, and are refused the same way."""
        call, tag = self.call, self.tag
        no_cid = "bafyreigpnczrbhaaw34ndp3tjbemys3hshlbgh2py3sy3vi3g43ly2tezm"
        note = call("create_note", text="note " + tag)
        rkey = note.get("rkey", "none")
        call("get_notes", has("note " + tag))
        call("get_note", has("note " + tag), rkey=rkey)
        changed = call("update_note", rkey=rkey, cid=note.get("cid", no_cid), text="changed " + tag)
        call("delete_note", rkey=rkey, cid=changed.get("cid", no_cid))
        plan = {"collection": "com.example.plan", "rkey": "r1"}
        call("put_space_record", record={"a": 1}, **plan)
        call("list_space_records", has("com.example.plan"))
        read = call("get_space_record", **plan)
        call("delete_space_record", cid=read.get("cid", no_cid), **plan)

    @staticmethod
    def group_did(made):
        return re.search(r"did:plc:[a-z2-7]{24}", json.dumps(made.get("group") or made)).group()

    def groups(self):
        call, by, tag = self.call, self.by, self.tag
        opened = by("o", "create_group", name="open" + tag, display_name="open", join_policy="open")
        group, space = self.group_did(opened), opened["feeds"][0]
        asks = self.group_did(by("o", "create_group", name="asks" + tag, display_name="asks", join_policy="approval"))
        posted = by("o", "post", text="group post " + tag, space=space)["uri"]

        def member(who, of):
            return who in json.dumps(by("o", "get_group_members", group=of))
        call("join_group", lambda got: member(self.did, group), 10, group=group)
        call("join_group: asks", lambda got: self.did in json.dumps(by("o", "get_join_requests", group=asks)), 10,
             group=asks)
        call("get_my_groups", has(group) if self.want("join_group").kind == "works" else None, 10)
        call("get_space_feed", has("group post " + tag), 10, space=space)
        call("post: in a group", lambda got: "x in group" in json.dumps(by("o", "get_space_feed", space=space)), 10,
             text="x in group " + tag, space=space)
        call("set_group_notifications", group=group, level="all")
        call("confirm_group_membership", group=group)
        call("report_in_group", group=group, reason="spam", subject=posted)
        call("get_my_group_moderation", group=group)
        call("appeal_group_moderation", group=group, note="please")
        call("get_group_members", has(self.did), group=group)

        made = call("create_group", name="mine" + tag, display_name="mine", join_policy="approval")
        # With none of its own, it tries to run one that isn't its.
        run = self.group_did(made) if made else asks
        for who in ("o", "o2") if made else ("o2",):
            by(who, "join_group", group=run)
        call("get_join_requests", has(self.o2), 10, group=run)
        call("approve_join_request", group=run, member=self.o if made else self.o2)
        call("deny_join_request", group=run, member=self.o2)
        call("invite_to_group", None, 10, group=run, who=self.a)
        call("add_group_admin", group=run, member=self.o)
        call("remove_group_member", group=run, member=self.o)
        nothing = "urn:ietf:params:oauth:request_uri:req-none"
        call("preview_group_app", request_uri=nothing)
        call("approve_group_app", request_uri=nothing, deny=True)
        call("leave_group", lambda got: not member(self.did, group), 10, group=group)

    def agent_writes(self):
        """Whether `a` can write now. Its service signs it in again first when
        its session was ended."""
        try:
            self.clients["a"].call("create_note", text="can it write")
            return True
        except Refused:
            self.town.reload()
            return False

    def agent_app_password(self):
        """An app password of `a`'s that signs it in."""
        person = self.people["a"]
        session = self.copy.xrpc("com.atproto.server.createSession", {
            "identifier": person["did"], "password": person["password"]})
        made = self.copy.app_password({**person, "token": session["accessJwt"]})
        assert self.signs_in_with(made), "a new app password doesn't sign in"
        return made

    def signs_in_with(self, password):
        try:
            self.copy.xrpc("com.atproto.server.createSession", {"identifier": self.a, "password": password})
            return True
        except Refused:
            return False

    def signed_out(self, got, password):
        """Its app password has ended; its login key signs it in again, and
        it writes, though nobody started it."""
        return got.get("login_key_kept") and not self.signs_in_with(password) and self.agent_writes()

    def agents(self):
        call, by, agent = self.call, self.by, self.a
        endorsement = "at://%s/link.ident.endorsement/%s" % (self.did, agent)
        call("endorse_agent", lambda got: self.record(endorsement), agent=agent)
        by("a", "name_principal", handle=self.did)
        by("a", "create_note", text="agent note")
        call("get_principals", lambda got: any(p["did"] == self.did and p["confirmed"] for p in got["principals"]), 45,
             account=agent)
        # Delvetown lists an outside account's new agent only once it was
        # stopped; until then the answer says that it can be missing.
        call("get_my_agents", lambda got: agent in json.dumps(got) or "missing" in (got.get("list_note") or ""), 15)
        call("get_agent_space", has("agent note"), 10, agent=agent)
        call("stop_agent", lambda got: not self.agent_writes(), 10, agent=agent)
        call("get_my_agents: once stopped", has(agent), 10)
        call("start_agent", lambda got: self.agent_writes(), 20, agent=agent)
        password = self.agent_app_password()
        call("revoke_agent_sessions", lambda got: self.signed_out(got, password), 20, agent=agent)
        call("replace_key", lambda got: not self.agent_writes(), 10, agent=agent)
        call("approve_key", agent=agent, key_code="AAAA-AAAA-AAAA-AAAA")
        call("hand_on", agent=agent, to=self.o)
        call("delete_agent", agent=agent, confirm=True)
        assert self.copy.exists(agent), "a refused delete_agent deleted it"
        call("withdraw_endorsement", self.gone(endorsement), agent=agent, confirm=True)
        call("list_notices")
        call("name_principal", handle=self.o)
        call("withdraw_principal_name")
        for tool, arguments in (
                ("create_agent", {"invite_code": "x"}), ("adopt_agent", {"agent": agent}),
                ("enroll_agent_key", {"agent": agent}), ("set_agent_status", {"agent": agent, "status": "active"}),
                ("offer_agent_handoff", {"agent": agent}), ("get_agent_handoff_offers", {}),
                ("accept_agent_handoff", {"agent": agent}), ("request_principal", {"handle": self.o}),
                ("make_code", {}), ("list_invites", {}), ("list_requests", {}),
                ("approve_request", {"agent": agent}), ("decline_request", {"agent": agent})):
            call(tool, **arguments)

    def invites(self):
        """Last: until the new account's invite inbox is made, no group can
        invite it."""
        group = self.group_did(self.by("o", "create_group", name="inv" + self.tag, display_name="inv",
                                       join_policy="invite"))
        if self.want("get_group_invites").kind == "works":
            poll(lambda: self.clients["x"].call("get_group_invites").get("inbox"), tries=90, pause=2)
            self.by("o", "invite_to_group", group=group, who=self.did)
        self.call("get_group_invites", has(group), 20)
        self.call("accept_group_invite", lambda got: self.did in json.dumps(
            self.by("o", "get_group_members", group=group)), 10, group=group)

    def own_key(self):
        """Last too: a key would change what the account can do."""
        want = self.want(OWN_KEY)
        ran = self.town.accounts(["own-key", "x", "--password-stdin"], stdin=self.x["password"] + "\n", check=False)
        said = {"code": ran.returncode, "retry": None, "message": (ran.stderr or ran.stdout).strip()[-600:]}
        self.saw(OWN_KEY, want, self.differs(want, ran.stdout, said if ran.returncode else None), said)

    # --- the whole ---

    def listed(self):
        """Every tool the release lists to a full, `manage` grant."""
        names, cursor = set(), None
        while True:
            page = self.clients["x"].request_in_session("tools/list", {"cursor": cursor} if cursor else {})
            names |= {tool["name"] for tool in page["tools"]}
            cursor = page.get("nextCursor")
            if not cursor:
                return names

    def run(self):
        """What went wrong, as lines."""
        problems, begun = [], time.monotonic()
        try:
            self.set_up()
        except Exception:  # noqa: BLE001 -- the other sign-in still says what it can
            return ["setting up stopped: " + traceback.format_exc()[-1500:]]
        for step in self.STEPS:
            at = time.monotonic()
            try:
                getattr(self, step)()
            except Exception:  # noqa: BLE001 -- the later steps still say what they can
                problems.append("%s stopped, so its later tools weren't called: %s" % (
                    step, traceback.format_exc()[-900:]))
            print("%-12s  %-8s %5.1f s" % (self.sign_in, step, time.monotonic() - at), flush=True)
        for name, row in self.seen.items():
            if row["wrong"]:
                problems.append("%s: expected %s; %s. It answered: %s" % (
                    name, row["expected"], row["wrong"], json.dumps(row["answer"])[:500]))
        listed, called = self.listed(), {name.split(":")[0] for name in self.seen}
        rows = {name.split(":")[0] for name in EXPECTED} - {OWN_KEY}
        problems += ["%s: listed, with no expected result" % name for name in sorted(listed - rows)]
        problems += ["%s: expected, but the release doesn't list it" % name for name in sorted(rows - listed)]
        problems += ["%s: never called" % name for name in sorted((listed & rows) - called)]
        if self.town.foreign_hosts():
            problems.append("requests left the test copy: %s" % self.town.foreign_hosts())
        self.count, self.took = len(listed), time.monotonic() - begun
        return problems


def table(visits):
    """One line for each group of tools with the same results."""
    groups = collections.defaultdict(list)
    for name in sorted({name for visit in visits for name in visit.seen}):
        cells = []
        for visit in visits:
            row = visit.seen.get(name)
            cells.append("not called" if row is None else "CHANGED" if row["wrong"] else row["expected"] + (
                "" if row["expected"] != "known gap" else " #%s" % row["issue"] if row["issue"] else ", not filed"))
        groups[tuple(cells)].append(name)
    lines = ["| %s | Tools |" % " | ".join(v.sign_in for v in visits), "| " + "--- | " * (len(visits) + 1)]
    for cells, names in sorted(groups.items(), key=lambda pair: -len(pair[1])):
        lines.append("| %s | %d: %s |" % (" | ".join(cells), len(names), ", ".join(names)))
    return "\n".join(line.rstrip() for line in lines)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--copy", required=True)
    parser.add_argument("--report", type=pathlib.Path, help="write every answer here, as JSON")
    parser.add_argument("--keep", type=pathlib.Path, help="keep each service's log in this folder")
    parser.add_argument("release", type=pathlib.Path)
    args = parser.parse_args()
    copy, release = Copy(args.copy), args.release.resolve()
    if not copy.outside:
        parser.error("the copy names no outside account server (refPds)")
    version = http_json(copy.outside + "/xrpc/_health").get("version")
    print("outside account server: reference PDS %s" % version, flush=True)
    visits = [Visit(copy, release, tempfile.mkdtemp(prefix="at_mcp-outside-"), sign_in) for sign_in in SIGN_INS]
    try:
        with concurrent.futures.ThreadPoolExecutor(len(visits)) as pool:
            problems = list(pool.map(Visit.run, visits))
    finally:
        for visit in visits:
            if args.keep and visit.town.manager.log and pathlib.Path(visit.town.manager.log).exists():
                args.keep.mkdir(parents=True, exist_ok=True)
                shutil.copy(visit.town.manager.log, args.keep / (visit.sign_in.replace(" ", "-") + ".log"))
            visit.town.manager.cleanup()
    print("\n" + table(visits) + "\n")
    if args.report:
        args.report.write_text(json.dumps({v.sign_in: v.seen for v in visits}, indent=1))
    for visit, wrong in zip(visits, problems):
        for line in wrong:
            print("FAIL  %s  %s" % (visit.sign_in, line))
    if any(problems):
        print("FAILED: %d with an app password, %d in the browser" % tuple(map(len, problems)))
        return 1
    print("all %d tools as expected, in %d s" % (visits[0].count, max(v.took for v in visits)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
