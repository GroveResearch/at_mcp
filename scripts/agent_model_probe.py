#!/usr/bin/env python3
"""Check that a town PDS is ready for a release with no old principal routes.

0.5.2 retires every use of the PDS's old principal routes (enrollKey,
offerTransfer, acceptTransfer). Before it is tagged, the agent-model routes it
uses in their place must be served by the deployed PDS, and the lexicon of
every route a key sign-in asks for by name must be published, or the PDS
refuses every key sign-in (`scope_lexicon_missing`).

The script makes no change anywhere. It sends each route an empty POST with no
credentials:
  - a route that is switched off answers MethodNotImplemented, from its auth
    step, before anything else is looked at;
  - a route that is served answers that authentication is missing (or
    invalid), or, for a route that takes calls with no session (sendRequest
    files a key request unauthenticated), that the empty body is invalid.
It then reads each lexicon from the authority that `_lexicon.<authority
domain>` names in DNS.

What it can't check without a principal's session: that deleteAgent answers
with `effectiveAt` (the delete window). It checks that the published lexicon
says so; the staging story proves the answer itself.

Usage: scripts/agent_model_probe.py [--pds https://pds.delve.town]
Exit status: 0 when everything is ready, 1 when something isn't, 2 when the
probe itself couldn't run (the network, DNS).
"""

import argparse
import json
import sys
import urllib.error
import urllib.parse
import urllib.request

NS = "town.delve.agent"

# Routes 0.5.2 relies on in place of the old ones (each must be served).
SERVED = [
    "replaceKey",  # replace_key: a principal starts a key replacement
    "sendRequest",  # request-key: the agent files its new key with the code
    "acceptRequest",  # approve_request, kind key among them
    "startAgent",  # start_agent: start again with the agent's own key
    "revokeSessions",  # stop_agent
    "deleteAgent",  # delete_agent, with its window
    "cancelDeleteAgent",  # cancel_delete
    "offerHandOn",  # hand_on: hand on a place
]

# Routes a key sign-in asks for by name (lib/at_mcp/spaces.ex, the rpc:
# scopes for the account's own PDS). Keep in step with that list: a PDS that
# can't resolve one of these lexicons refuses every key sign-in.
ASKED_BY_NAME = [
    "acceptRequest",
    "sendRequest",
    "startAgent",
    "cancelDeleteAgent",
    "replaceKey",
    "createAgentInvite",
    "listAgentInvites",
]

# Lexicons whose published output must carry these fields.
OUTPUT_FIELDS = {"deleteAgent": ["effectiveAt"], "replaceKey": ["code", "expiresAt"]}

SERVED_ERRORS = {"AuthMissing", "AuthRequired", "MissingJwt", "InvalidToken", "BadJwt"}
# What a served route without a session answers to the empty body.
INVALID_BODY = {"InvalidRequest"}
NOT_SERVED = {"MethodNotImplemented", "XRPCNotSupported", "XrpcNotSupported"}


def fetch(url, data=None, timeout=15):
    req = urllib.request.Request(
        url,
        data=None if data is None else json.dumps(data).encode(),
        headers={"content-type": "application/json", "user-agent": "at_mcp-probe"},
        method="GET" if data is None else "POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def route_state(pds, method):
    status, body = fetch(f"{pds}/xrpc/{NS}.{method}", data={})
    error = body.get("error")
    if error in NOT_SERVED or status in (404, 501):
        return False, f"not served: {body.get('message', '') or status}"
    if status in (401, 403) or error in SERVED_ERRORS:
        return True, f"served ({error or status})"
    if status == 400 and error in INVALID_BODY:
        return True, f"served (the empty body is refused: {body.get('message', '')})"
    return False, f"unexpected answer {status} {error or ''}".rstrip()


def lexicon_authority():
    # NSID town.delve.agent.X -> _lexicon.agent.delve.town
    name = "_lexicon." + ".".join(reversed(NS.split(".")))
    q = urllib.parse.urlencode({"name": name, "type": "TXT"})
    _, body = fetch(f"https://dns.google/resolve?{q}")
    for answer in body.get("Answer", []):
        data = answer.get("data", "").strip('"')
        if data.startswith("did="):
            return data[4:]
    raise RuntimeError(f"no did= TXT record at {name}")


def authority_pds(did):
    if did.startswith("did:plc:"):
        _, doc = fetch(f"https://plc.directory/{did}")
    elif did.startswith("did:web:"):
        _, doc = fetch(f"https://{did[8:]}/.well-known/did.json")
    else:
        raise RuntimeError(f"unsupported DID {did}")
    for s in doc.get("service", []):
        if s.get("id", "").endswith("#atproto_pds"):
            return s["serviceEndpoint"].rstrip("/")
    raise RuntimeError(f"{did} names no PDS")


def lexicon(authority, host, method):
    q = urllib.parse.urlencode(
        {"repo": authority, "collection": "com.atproto.lexicon.schema", "rkey": f"{NS}.{method}"}
    )
    status, body = fetch(f"{host}/xrpc/com.atproto.repo.getRecord?{q}")
    return body.get("value") if status == 200 else None


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--pds", default="https://pds.delve.town")
    pds = parser.parse_args().pds.rstrip("/")

    problems = []
    try:
        print(f"Routes at {pds}:")
        for method in SERVED:
            ok, said = route_state(pds, method)
            print(f"  {'ok ' if ok else 'NO '} {NS}.{method}: {said}")
            if not ok:
                problems.append(f"{method} isn't served")

        authority = lexicon_authority()
        host = authority_pds(authority)
        print(f"Lexicons published by {authority} ({host}):")
        for method in sorted(set(ASKED_BY_NAME) | set(OUTPUT_FIELDS)):
            value = lexicon(authority, host, method)
            if value is None:
                print(f"  NO  {NS}.{method}: not published")
                problems.append(f"the {method} lexicon isn't published")
                continue
            output = (value.get("defs", {}).get("main", {}).get("output") or {}).get("schema", {})
            missing = [f for f in OUTPUT_FIELDS.get(method, []) if f not in output.get("properties", {})]
            if missing:
                print(f"  NO  {NS}.{method}: published, without {', '.join(missing)} in its output")
                problems.append(f"the published {method} lexicon has no {', '.join(missing)}")
            else:
                print(f"  ok  {NS}.{method}: published")
    except (OSError, RuntimeError, ValueError) as e:
        print(f"The probe couldn't run: {e}", file=sys.stderr)
        return 2

    print()
    if problems:
        print("Not ready: " + "; ".join(problems) + ".")
        return 1
    print("Ready: every route is served and every lexicon is published.")
    print("Not checked here: deleteAgent's actual answer (needs a principal's session).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
