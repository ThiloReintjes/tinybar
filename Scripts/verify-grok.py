#!/usr/bin/env python3
"""Checks the Grok provider against the real Grok CLI, without an xAI account.

    swift build && python3 -I Scripts/verify-grok.py

This repo's owner has no Grok plan, so this runs the real CLI against a local mock of xAI's usage
endpoints, with its own home folder, and checks:

  - Limits: Grok's own client (`_x.ai/billing`, what its `/usage` reads) and Tinybar read the same
    responses and must agree. That keeps the mock honest: a shape the real client rejects fails here,
    not in production. The reports follow what CodexBar's users captured from live accounts.
  - Logins: Tinybar sends the same login as the real CLI, to the same address, and leaves alone what
    the CLI itself refuses. Tinybar itself never renews a login or writes to the CLI's files; once
    the default login expires, it asks the CLI (ADR 0018).
  - History: resume, fork, foreground and background subagents, and long working directories.
    An independent count of the CLI's logs and Tinybar's ingest must match the mock's token ledger
    and the costs the CLI recorded.
  - The live services: the real endpoints still answer an invalid token as Tinybar expects, through
    Tinybar itself, and the live status page still lists grok.com.

What this can't show is a real plan's response, the file a real `grok login` writes, or what a team
account gets. ADR 0012 lists that. Your real files are never touched, and that is checked at the end.
Downloads the CLI (about 180 MB) unless GROK points at one. GROK_VERSION tests another release.
KEEP=1 keeps the scratch folder and its logs for inspection.
"""
import hashlib
import json
import os
import platform
import re
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

VERSION = os.environ.get("GROK_VERSION", "1.0.96")
XAI_TEAM = "5Y6N3AJ54S"
ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / ".build/debug"
LIVE = "https://cli-chat-proxy.grok.com/v1"
BILLING = "/v1/billing?format=credits"
SCOPE = "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828"
LEGACY_SCOPE = "https://accounts.x.ai/sign-in"
# These only ever go to the mock, except INVALID, which is what the live checks are for.
TOKEN = "mock-access-token"
INVALID = "not-a-real-token-from-tinybar"
PLAN = "SuperGrok Heavy"

failures = 0
passes = 0


def check(ok, what, detail=""):
    global failures, passes
    if ok:
        passes += 1
    else:
        failures += 1
    print(f"  {'ok  ' if ok else 'FAIL'} {what}{'' if ok or not detail else f': {detail}'}")


def stamp(when):
    """The live endpoint's own format: microseconds and +00:00."""
    return when.strftime("%Y-%m-%dT%H:%M:%S.537749+00:00")


NOW = datetime.now(timezone.utc)
START, END = NOW - timedelta(days=2), NOW + timedelta(days=5)
WEEK = {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": stamp(START), "end": stamp(END)}
MONTH = {"type": "USAGE_PERIOD_TYPE_MONTHLY", "start": stamp(NOW - timedelta(days=10)), "end": stamp(NOW + timedelta(days=20))}


def live_shape(percent, products, **extra):
    """As CodexBar's users captured it, with this week's dates."""
    config = {
        "currentPeriod": WEEK, "creditUsagePercent": percent, "onDemandCap": {"val": 0}, "onDemandUsed": {"val": 0},
        "productUsage": [{"product": k, "usagePercent": v} for k, v in products.items()], "isUnifiedBillingUser": True,
        "prepaidBalance": {"val": 0}, "topUpMethod": "TOP_UP_METHOD_SAVED_PAYMENT_METHOD",
        "billingPeriodStart": WEEK["start"], "billingPeriodEnd": WEEK["end"], **extra,
    }
    return {"config": {k: v for k, v in config.items() if v is not None}}


REPORTS = {
    "live-one-product": live_shape(1.0, {"GrokBuild": 1.0}),
    "live-two-products": live_shape(6.0, {"GrokChat": 4.0, "GrokBuild": 2.0}),
    "fractional": live_shape(37.25, {"GrokBuild": 37.25}),
    "used-up": live_shape(100.0, {"GrokBuild": 46.0, "GrokChat": 54.0}),
    "over": live_shape(104.2, {"GrokBuild": 104.2}),
    "zero-left-out": live_shape(None, {}),
    "monthly": live_shape(42.5, {"GrokBuild": 42.5}, currentPeriod=MONTH),
    "on-demand": live_shape(100.0, {"GrokBuild": 100.0}, onDemandCap={"val": 5000}, onDemandUsed={"val": 300}),
    "on-demand-zero-as-empty": live_shape(10.0, {"GrokBuild": 10.0}, onDemandCap={"val": 500}, onDemandUsed={}),
}
# The CLI treats these as an answer or an error too. Tinybar has nothing to draw from them.
NO_LIMIT = "Grok reports no usage limit for this account"
EMPTY = {"no-config": {}, "null-config": {"config": None}}
# From the CLI's own test: use in `used`, no percent. It reads this, and a bar from it would say nothing used.
LEGACY = {"config": {"monthlyLimit": {"val": 2000}, "used": {"val": 1234}, "billingPeriodStart": MONTH["start"], "billingPeriodEnd": MONTH["end"]}}
BROKEN = {"percent-as-text": {"config": {"creditUsagePercent": "12", "currentPeriod": WEEK}}, "not-an-object": ["no"]}
ENDED = live_shape(95.0, {"GrokBuild": 95.0}, currentPeriod={"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": stamp(NOW - timedelta(days=8)), "end": stamp(NOW - timedelta(days=1))})
SCENARIOS = REPORTS | EMPTY | BROKEN | {"legacy": LEGACY, "ended": ENDED}


PARENT, CHILD = "grok-4.6", "grok-4.5"
# Per call, on the wire: (input incl. cached, cached, output incl. reasoning, reasoning, cost ticks).
USAGE = {
    "title": (101, 0, 7, 0, 1_111_000),          # side call: the session title
    "status": (55, 0, 3, 0, 555_000),            # side call: the dashboard line after a turn
    "spawn": (1000, 600, 300, 250, 30_000_000_000),
    "spawn-bg": (1100, 700, 310, 260, 31_000_000_000),
    "child": (400, 100, 50, 20, 2_000_000_000),
    "final": (1500, 1200, 80, 30, 5_000_000_000),
    "plain": (2000, 1800, 40, 0, 7_000_000_000),
    "forked": (2500, 2000, 60, 10, 9_000_000_000),
    "free": (300, 0, 20, 0, 0),                  # $0, which the CLI reads as "no cost reported"
}
SIDE = {"title", "status"}
SPAWN = "please spawn a helper"
SPAWN_BG = "please spawn a helper in the background"
CHILD_TASK = "child task: answer briefly"


def text_of(item):
    content = item.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(part.get("text", "") for part in content if isinstance(part, dict))
    return ""


def classify(body):
    """Which scripted call this request is, from what the CLI sent."""
    items = [i for i in body.get("input", []) if isinstance(i, dict)]
    system = " ".join(text_of(i) for i in items if i.get("role") == "system")
    if "session title" in system:
        return "title"
    if "dashboard line" in system:
        return "status"
    last = max((n for n, i in enumerate(items) if i.get("role") == "user"), default=-1)
    said = text_of(items[last]) if last >= 0 else ""
    if "Generate a session title" in said:
        return "title"  # a resumed session's title refresh, on the agent's own prompt
    if CHILD_TASK in said:
        return "child"
    if any(i.get("type") == "function_call_output" for i in items[last + 1:]):
        return "final"
    for prompt, kind in ((SPAWN_BG, "spawn-bg"), (SPAWN, "spawn"), ("forked turn", "forked"), ("free turn", "free")):
        if prompt in said:
            return kind
    return "plain"


def served(model):
    """What the response says served it, unlike the name asked for, to see which one the log keeps."""
    return f"{model}-served"


def sse(kind, model):
    """A Responses stream, in the shapes of the CLI's own test support (xai-grok-test-support/src/sse.rs)."""
    total_in, cached, out, reasoning, ticks = USAGE[kind]
    usage = {"input_tokens": total_in, "output_tokens": out, "total_tokens": total_in + out,
             "input_tokens_details": {"cached_tokens": cached}, "output_tokens_details": {"reasoning_tokens": reasoning},
             "cost_in_usd_ticks": ticks}
    response = {"id": f"resp_{kind}", "object": "response", "created_at": int(time.time()), "model": served(model)}
    events = [{"type": "response.created", "sequence_number": 0, "response": {**response, "status": "in_progress", "output": []}}]
    if kind.startswith("spawn"):
        args = json.dumps({"prompt": CHILD_TASK, "description": "mock helper", "background": kind == "spawn-bg", "model": CHILD})
        output = [{"type": "reasoning", "id": "rs_1", "summary": [{"type": "summary_text", "text": "spawning"}], "status": "completed"},
                  {"type": "function_call", "id": "fc_1", "call_id": "call_spawn_1", "name": "spawn_subagent", "arguments": args, "status": "completed"}]
        events.append({"type": "response.function_call_arguments.delta", "sequence_number": 1, "item_id": "fc_1", "output_index": 1, "delta": args})
    else:
        text = "Mock title" if kind in SIDE else f"mock answer ({kind})"
        output = [{"type": "message", "id": f"msg_{kind}", "role": "assistant", "status": "completed",
                   "content": [{"type": "output_text", "text": text, "annotations": []}]}]
        events.append({"type": "response.output_text.delta", "sequence_number": 1, "item_id": f"msg_{kind}",
                       "output_index": 0, "content_index": 0, "delta": text})
    events.append({"type": "response.completed", "sequence_number": 2,
                   "response": {**response, "status": "completed", "output": output, "usage": usage}})
    return "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"


class Mock(BaseHTTPRequestHandler):
    """xAI's CLI proxy. Only an invented token ever reaches it."""
    scenario = "live-one-product"
    settings = {"subscription_tier_display": PLAN, "on_demand_enabled": True}
    requests = []
    run = ""
    calls = []  # (run, kind, requested model)

    def log_message(self, *_):
        pass

    def answer(self, status, body, content_type="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        headers = {k.lower(): v for k, v in self.headers.items()}
        Mock.requests.append({"method": "GET", "path": self.path, "headers": headers})
        if not headers.get("authorization", "").startswith("Bearer mock-"):
            return self.answer(401, {"error": "Invalid or expired credentials (auth_kind=bearer, reason=no auth context)"})
        if Mock.run:
            # Let the history runs use the CLI's built-in model settings.
            return self.answer(404, {"error": "not found"})
        if self.path == BILLING:
            return self.answer(200, SCENARIOS[Mock.scenario])
        if self.path == "/v1/settings":
            return self.answer(200, Mock.settings)
        return self.answer(200, {})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        Mock.requests.append({"method": "POST", "path": self.path, "headers": {}})
        if Mock.run and urllib.parse.urlsplit(self.path).path == "/v1/responses":
            if not self.headers.get("Authorization", "").startswith("Bearer mock-"):
                return self.answer(401, {"error": "Invalid or expired credentials"})
            body = json.loads(raw)
            kind, model = classify(body), body.get("model", PARENT)
            Mock.calls.append((Mock.run, kind, model))
            return self.answer(200, sse(kind, model), "text/event-stream")
        self.answer(404, {"error": "not found"})


class Grok:
    """The real CLI as an editor runs it: an agent speaking JSON-RPC on stdio, in a sandbox."""
    # With GROK set, the binary isn't under the temporary folder, so a search by that path won't find it.
    running = []

    def __init__(self, binary, home, base):
        grok_home = home / ".grok"
        env = {"HOME": str(home), "GROK_HOME": str(grok_home), "PATH": "/usr/bin:/bin", "TERM": "dumb",
               "GROK_CLI_CHAT_PROXY_BASE_URL": base}
        self.process = subprocess.Popen(
            [str(binary), "agent", "stdio"], cwd=home, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        Grok.running.append(self)
        self.next_id = 0
        self.buffer = b""
        self.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})

    def call(self, method, params, timeout=40):
        self.next_id += 1
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}).encode() + b"\n")
        self.process.stdin.flush()
        deadline = time.time() + timeout
        while time.time() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if message.get("id") == self.next_id:
                    return message
            if select.select([self.process.stdout], [], [], 1)[0]:
                chunk = os.read(self.process.stdout.fileno(), 1 << 16)
                if not chunk:
                    break
                self.buffer += chunk
        raise SystemExit(f"Grok didn't answer {method}")

    def billing(self):
        return self.call("_x.ai/billing", {})

    def close(self):
        self.process.kill()
        self.process.wait()
        Grok.running.remove(self)


def cli_billing(binary, home, base):
    """One read by a fresh real CLI, for checks that need only its answer."""
    client = Grok(binary, home, base)
    answer = client.billing()
    client.close()
    return answer


def tinybar(home, base=None):
    """Tinybar's reading, as (error, plan, {title: left}, extra usage line)."""
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "CFFIXED_USER_HOME": str(home), "GROK_HOME": str(home / ".grok")}
    if base:
        env["GROK_CLI_CHAT_PROXY_BASE_URL"] = base
    out = subprocess.run([BIN / "tinybar-cli", "limits", "--provider=grok"], capture_output=True, text=True, timeout=60, env=env).stdout
    error = re.search(r"Grok error: (.*)", out)
    head = re.search(r"Grok (.*?) ?\[source", out)
    windows = {m[0].strip(): float(m[1]) for m in re.findall(r"^  (.+?)\s+(-?[\d.]+)% left", out, re.M)}
    extra = re.search(r"extra usage: (.*)", out)
    return (error[1] if error else None, head[1] if head else None, windows, extra[1] if extra else None)


def write_login(home, entries):
    folder = home / ".grok"
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "auth.json"
    path.write_text(json.dumps(entries, indent=2))
    path.chmod(0o600)
    return path


def entry(token=TOKEN, mode="oidc", **extra):
    """The fields the CLI's `GrokAuth` requires and writes, from its source."""
    return {"key": token, "auth_mode": mode, "create_time": stamp(NOW - timedelta(hours=1)), "user_id": "mock-user", "email": "mock@example.com",
            "team_id": "mock-personal-team", "oidc_issuer": "https://auth.x.ai", "oidc_client_id": SCOPE.split("::")[1],
            "refresh_token": "mock-refresh-token", "expires_at": stamp(NOW + timedelta(days=3)), **extra}


def fingerprint(folder):
    return {str(file): hashlib.sha256(file.read_bytes()).hexdigest()
            for file in folder.rglob("*") if file.is_file() and "logs" not in file.parts}


def expected(report):
    """What the real client's answer means for a bar: {title: left}."""
    config = report.get("config")
    if not config:
        return {}
    kind = (config.get("currentPeriod") or {}).get("type", "")
    title = {"USAGE_PERIOD_TYPE_WEEKLY": "Weekly", "USAGE_PERIOD_TYPE_MONTHLY": "Monthly"}.get(kind, "Credits")
    used = config.get("creditUsagePercent", 0)
    return {title: round(min(max(100 - used, 0), 100), 1)}


def differential(root, binary, base):
    print(f"\nLimits: Grok {VERSION}'s own client and Tinybar read the same responses")
    home = root / "differential"
    write_login(home, {SCOPE: entry()})
    client = Grok(binary, home, base)
    for name in REPORTS:
        Mock.scenario = name
        theirs = client.billing()
        ok = "result" in theirs and theirs["result"].get("config") is not None
        check(ok, f"{name}: the real CLI accepts it", str(theirs)[:300])
        if not ok:
            continue
        result = theirs["result"]
        sent = SCENARIOS[name]["config"]
        check(result["config"].get("creditUsagePercent") == sent.get("creditUsagePercent"), f"{name}: and reads the same share")
        error, plan, windows, extra = tinybar(home, base)
        check(error is None and windows == expected(result), f"{name}: Tinybar shows {windows}", f"error {error}, wanted {expected(result)}")
        check(plan == result.get("subscription_tier") == PLAN, f"{name}: both name the plan", f"{plan} vs {result.get('subscription_tier')}")
        cap, used = (result["config"].get(k, {}).get("val", 0) for k in ("onDemandCap", "onDemandUsed"))
        if cap or used:
            check(extra == f"{used / 100:.2f} / {cap / 100:.2f} USD", f"{name}: on-demand spend is in cents, as the CLI's source says", str(extra))
        else:
            check(extra is None, f"{name}: no on-demand spend to show", str(extra))
    for name in EMPTY:
        Mock.scenario = name
        theirs = client.billing()
        check((theirs.get("result") or {}).get("config") is None, f"{name}: the real CLI finds no config", str(theirs)[:200])
        error, _, windows, _ = tinybar(home, base)
        check(error == NO_LIMIT and not windows, f"{name}: Tinybar says so", str(error))
    Mock.scenario = "legacy"
    theirs = client.billing()
    check((theirs.get("result") or {}).get("config", {}).get("used", {}).get("val") == 1234, "legacy: the real CLI reads the older report", str(theirs)[:200])
    error, _, windows, _ = tinybar(home, base)
    check(error == NO_LIMIT and not windows, "legacy: Tinybar doesn't call that nothing used", str(error))
    Mock.scenario = "ended"
    check("result" in client.billing(), "ended: the real CLI reads a period that's over")
    error, _, windows, _ = tinybar(home, base)
    check(error == "Grok reported a usage period that has already ended" and not windows, "ended: Tinybar won't call that a fresh reading", str(error))
    for name in BROKEN:
        Mock.scenario = name
        theirs = client.billing()
        check("error" in theirs, f"{name}: the real CLI rejects it", str(theirs)[:200])
        error, _, windows, _ = tinybar(home, base)
        check(error == "Unexpected Grok usage response" and not windows, f"{name}: Tinybar rejects it too", str(error))
    client.close()
    Mock.scenario = "live-one-product"


def logins(root, binary, base):
    print("\nLogins: the file the real CLI reads")
    home = root / "logins"
    path = write_login(home, {SCOPE: entry()})
    Mock.requests.clear()
    answer = cli_billing(binary, home, base)
    theirs = next((r for r in Mock.requests if r["path"] == BILLING), None)
    check("result" in answer and theirs is not None, "the real CLI uses this login", str(answer)[:300])
    written = (home / ".grok/config.toml").read_text() if (home / ".grok/config.toml").exists() else ""

    Mock.requests.clear()
    before = path.read_bytes()
    error, _, windows, _ = tinybar(home, base)
    ours = [r for r in Mock.requests if r["path"] == BILLING]
    check(error is None and windows, f"Tinybar reads it, with the config.toml the CLI wrote beside it ({written.count(chr(10))} lines)", str(error))
    check(len(ours) == 1 and theirs and ours[0]["headers"].get("authorization") == theirs["headers"].get("authorization"), "and sends the same login")
    check(ours and theirs and ours[0]["headers"].get("x-xai-token-auth") == theirs["headers"].get("x-xai-token-auth"), "with the CLI's token header")
    check(ours and ours[0]["headers"].get("user-agent") == "Tinybar", "and says it's Tinybar")
    paths = {r["path"] for r in Mock.requests}
    check(paths == {BILLING, "/v1/settings"} and all(r["method"] == "GET" for r in Mock.requests),
          "two reads and nothing else: no refresh, no prompt", str(paths))
    check(path.read_bytes() == before, "auth.json is left as it was")

    print("\nLogins: what the real CLI won't use, Tinybar leaves alone")
    for name, entries in {
        "an API key": {"xai::api_key": entry(mode="api_key")},
        "an old web login": {SCOPE: entry(mode="web_login")},
        "the same under its older name": {SCOPE: entry(mode="grok")},
        "another deployment's login": {"https://idp.example.com::client": entry(oidc_issuer="https://idp.example.com")},
        "an old web login beside an older good one": {SCOPE: entry(mode="web_login"), LEGACY_SCOPE: entry(token="mock-other-account")},
    }.items():
        strange = root / re.sub(r"\W+", "-", name)
        write_login(strange, entries)
        answer = cli_billing(binary, strange, base)
        check("error" in answer, f"{name}: the real CLI won't read billing with it", str(answer)[:200])
        Mock.requests.clear()
        error, *_ = tinybar(strange, base)
        check(error == "Not signed in" and not Mock.requests, f"{name}: Tinybar stays signed out and sends nothing", str(error))

    print("\nLogins: the rest")
    legacy = root / "legacy"
    write_login(legacy, {LEGACY_SCOPE: entry(token="mock-legacy-token")})
    answer = cli_billing(binary, legacy, base)
    check("result" in answer, "the real CLI still uses a login under the older scope", str(answer)[:200])
    Mock.requests.clear()
    error, _, windows, _ = tinybar(legacy, base)
    check(error is None and windows and all(r["headers"].get("authorization") == "Bearer mock-legacy-token" for r in Mock.requests),
          "and so does Tinybar", str(error))
    expired = root / "expired"
    write_login(expired, {SCOPE: entry(expires_at=stamp(NOW - timedelta(minutes=1)))})
    # Where the installer puts it, so Tinybar starts this signed CLI rather than any other on the Mac.
    (expired / ".grok/bin").mkdir()
    (expired / ".grok/bin/grok").symlink_to(binary)
    Mock.requests.clear()
    error, *_ = tinybar(expired, base)
    ours = [r for r in Mock.requests if r["headers"].get("user-agent") == "Tinybar"]
    check(error == "Login expired" and not ours and Mock.requests,
          "an expired login isn't sent: the CLI is asked, and one it can't renew either stays expired", f"{error}, {len(Mock.requests)} requests")
    custom = root / "custom"
    write_login(custom, {SCOPE: entry()})
    (custom / ".grok/config.toml").write_text('[grok_com_config.oidc]\nissuer = "https://idp.example.com"\n')
    Mock.requests.clear()
    error, *_ = tinybar(custom, base)
    check(error == "Not signed in" and not Mock.requests, "a custom deployment is left to the CLI", str(error))
    error, *_ = tinybar(home, "https://proxy.example.com/v1")
    check(error == "Not signed in", "a login isn't sent to another server, even if the CLI is pointed at one", str(error))
    Mock.settings, kept = {"subscription_tier_display": ""}, Mock.settings
    _, plan, windows, _ = tinybar(home, base)
    check(not plan and windows, "no plan name still shows the limits", str(plan))
    Mock.settings = kept


def live(root):
    print("\nThe live services")
    for path in ("billing?format=credits", "settings"):
        request = urllib.request.Request(f"{LIVE}/{path}", headers={
            "Authorization": f"Bearer {INVALID}", "X-XAI-Token-Auth": "xai-grok-cli", "User-Agent": "Tinybar", "Accept": "application/json"})
        try:
            urllib.request.urlopen(request, timeout=20)
            check(False, f"{path}: an invalid token is refused")
        except urllib.error.HTTPError as error:
            body = json.loads(error.read() or b"{}")
            check(error.code == 401 and "error" in body, f"{path}: an invalid token gets 401", f"{error.code} {body}")
    home = root / "live"
    write_login(home, {SCOPE: entry(token=INVALID)})
    error, *_ = tinybar(home)
    check(error == "Login expired", "through Tinybar itself, that reads as an expired login", str(error))
    page = json.load(urllib.request.urlopen(urllib.request.Request(
        "https://status.x.ai/api/status", headers={"User-Agent": "Tinybar", "Accept": "application/json"}), timeout=20))
    grok = next((p for p in page.get("products", []) if p.get("id") == "grok"), {})
    site = next((c for c in grok.get("components", []) if c.get("id") == "grok-com"), None)
    check(site is not None and isinstance(site.get("status"), str), "the status page still lists grok.com", str(grok)[:300])
    print(f"       grok.com is {site and site.get('status')} right now")


def install(root):
    if binary := os.environ.get("GROK"):
        path = Path(binary).resolve()
    else:
        arch = "aarch64" if platform.machine() == "arm64" else "x86_64"
        path = root / "bin/grok"
        path.parent.mkdir()
        print(f"Downloading Grok {VERSION} (a temporary folder)")
        urllib.request.urlretrieve(f"https://x.ai/cli/grok-{VERSION}-macos-{arch}", path)
        path.chmod(0o755)
    signed_by_xai = f'anchor apple generic and certificate leaf[subject.OU] = "{XAI_TEAM}"'
    verified = subprocess.run(["codesign", "--verify", "--strict", f"-R={signed_by_xai}", path], capture_output=True)
    if verified.returncode != 0:
        raise SystemExit("That isn't a Grok CLI signed by xAI, so it won't be run.")
    return path


def grok(run, binary, home, cwd, base, *args):
    """One headless run. Returns the CLI's own JSON result."""
    Mock.run = run
    env = {"HOME": str(home), "GROK_HOME": str(home / ".grok"), "PATH": "/usr/bin:/bin", "TERM": "dumb",
           "GROK_CLI_CHAT_PROXY_BASE_URL": base}
    done = subprocess.run([str(binary), "--output-format", "json", "--always-approve", "--no-memory", *args],
                          cwd=cwd, env=env, capture_output=True, text=True, timeout=180)
    try:
        return json.loads(done.stdout[done.stdout.index("{"):])
    except ValueError:
        raise SystemExit(f"grok {' '.join(args)} gave no JSON (exit {done.returncode}): {done.stdout[-800:]} {done.stderr[-1500:]}")


TICKS_PER_DOLLAR = 10_000_000_000
BUCKETS = ("input", "output", "cache_write", "cache_read")


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def turn_totals(d):
    """`inputTokens` holds the cached part, `outputTokens` the reasoning."""
    if not isinstance(d, dict):
        return None

    def count(key):
        n = number(d.get(key))
        return 0 if n is None or n < 0 else int(n)

    ticks = number(d.get("costUsdTicks"))
    i, o, r, w = count("inputTokens"), count("outputTokens"), count("cachedReadTokens"), count("cacheCreationTokens")
    return {"input": max(0, i - r - w), "output": o, "cache_write": w, "cache_read": r,
            "cost": ticks / TICKS_PER_DOLLAR if ticks is not None and ticks > 0 else None}


def tokens(t):
    return sum(t[b] for b in BUCKETS)


def updates_files(root):
    return sorted(str(p) for p in Path(root).rglob("updates.jsonl"))


def fixed_cwd(cwd_folder):
    """As the CLI's `decode_cwd_from_dirname` (xai-grok-config/src/paths.rs): the folder name
    percent-decoded when that gives an absolute path, else the `.cwd` file a long path leaves."""
    decoded = urllib.parse.unquote(cwd_folder.name)
    if decoded.startswith("/"):
        return decoded
    try:
        return (cwd_folder / ".cwd").read_text().strip() or None
    except OSError:
        return None


def fixed_millis(root, params):
    meta = params.get("_meta") if isinstance(params.get("_meta"), dict) else {}
    if (ms := number(meta.get("agentTimestampMs"))) and ms > 0:
        return int(ms)
    if (us := number(root.get("timestamp_us"))) and us > 0:
        return int(us // 1000)
    if (s := number(root.get("timestamp"))) and s > 0:
        return int(s if s >= 1e12 else s * 1000)
    return None


def fixed_turn(update):
    """One `turn_completed` line: {model: totals}, from `usage.modelUsage` (or one "grok" row)."""
    usage = update.get("usage")
    if not isinstance(usage, dict):
        return {}
    rows = {m: turn_totals(raw) for m, raw in (usage.get("modelUsage") or {}).items() if m and isinstance(raw, dict)}
    if not rows and (total := turn_totals(usage)) and tokens(total):
        rows = {"grok": total}
    return {m: t for m, t in rows.items() if tokens(t)}


def subtract(rows, child):
    """A turn's rows less what a subagent folded into it, model by model."""
    out = {}
    for model, t in rows.items():
        c = child.get(model)
        if c:
            t = {**{b: max(0, t[b] - c[b]) for b in BUCKETS},
                 "cost": None if t["cost"] is None else max(0.0, t["cost"] - (c["cost"] or 0))}
        if tokens(t):
            out[model] = t
    return out


def fixed_ingest(root):
    """Every billed call once:

    - Key `prompt_id:agentTimestampMs:model`, no session id: `--fork-session` copies a session's
      lines under the new session's id, keeping `prompt_id` and `_meta`; and a client that picks
      its own prompt ids (T3 Code) reuses them after a resume, so the time tells those apart.
    - A subagent is a session of its own, and counts there. When it finished while the turn that
      spawned it was still running, the CLI also folded its usage into that turn
      (`record_subagent_usage`: attributable when the parent's current prompt is the child's
      `parent_prompt_id`). In the parent's file that shows as its `subagent_finished` line coming
      before the `turn_completed` of `parent_prompt_id`; that turn then counts less the child's.
    - Cost only from `costUsdTicks`, per model. The CLI drops every cost in a turn when any call
      lacked one or the turn's usage is incomplete, so there is never a remainder to share out.
    """
    files = updates_files(root)
    turns, spawned, finished, children = [], {}, {}, defaultdict(lambda: defaultdict(lambda: None))
    for path in files:
        session_dir = Path(path).parent
        cwd = fixed_cwd(session_dir.parent)
        for n, line in enumerate(Path(path).read_text().splitlines()):
            if not any(m in line for m in ("turn_completed", "subagent_spawned", "subagent_finished")):
                continue
            root_obj = json.loads(line)
            params = root_obj.get("params") or {}
            update = params.get("update") or {}
            kind = update.get("sessionUpdate")
            if kind == "subagent_spawned":
                spawned[(path, update.get("child_session_id"))] = update.get("parent_prompt_id")
            elif kind == "subagent_finished":
                finished[(path, update.get("child_session_id"))] = n
            elif kind == "turn_completed" and isinstance(update.get("prompt_id"), str):
                rows = fixed_turn(update)
                ms = fixed_millis(root_obj, params)
                if rows and ms:
                    turns.append((path, n, update["prompt_id"], ms, cwd, rows))
                    # A session's own turns, for subtracting from a parent that folded them in.
                    for model, t in rows.items():
                        acc = children[session_dir.name][model]
                        children[session_dir.name][model] = t if acc is None else {
                            **{b: acc[b] + t[b] for b in BUCKETS},
                            "cost": None if acc["cost"] is None or t["cost"] is None else acc["cost"] + t["cost"]}
    counted = {}
    for path, n, prompt_id, ms, cwd, rows in turns:
        for (parent, child), parent_prompt in spawned.items():
            if parent == path and parent_prompt == prompt_id and finished.get((parent, child), n) < n:
                rows = subtract(rows, children.get(child, {}))
        for model, t in rows.items():
            counted[f"grok:{prompt_id}:{ms}:{model}"] = {"model": model, "ms": ms, "cwd": cwd, **t}
    return counted


def per_model(records):
    out = defaultdict(lambda: {**{b: 0 for b in BUCKETS}, "cost": 0.0})
    for r in records:
        for b in BUCKETS:
            out[r["model"]][b] += r[b]
        out[r["model"]]["cost"] += r["cost"] or 0
    return {m: {**v, "cost": round(v["cost"], 6)} for m, v in out.items()}


def tinybar_rows(grok_home, scratch):
    """Read the real CLI files through Tinybar's normal ingest command."""
    empty = scratch / "empty"
    empty.mkdir()
    db = scratch / "tinybar.sqlite"
    env = {"PATH": "/usr/bin:/bin", "HOME": str(empty), "CFFIXED_USER_HOME": str(empty),
           "GROK_HOME": str(grok_home), "CODEX_HOME": str(empty), "CLAUDE_CONFIG_DIR": str(empty),
           "XDG_DATA_HOME": str(empty)}
    run = subprocess.run([BIN / "tinybar-cli", "ingest", db], env=env, capture_output=True, text=True, timeout=120)
    if run.returncode:
        raise SystemExit(f"Tinybar ingest failed: {run.stderr}")
    print(f"       {run.stdout.strip()}")
    with sqlite3.connect(db) as con:
        rows = con.execute(
            "SELECT model, sum(input), sum(output), sum(cache_write), sum(cache_read), sum(cost_ticks) "
            "FROM grok_record GROUP BY model").fetchall()
    return {m: {"input": i, "output": o, "cache_write": w, "cache_read": r,
                "cost": round((c or 0) / TICKS_PER_DOLLAR, 6)} for m, i, o, w, r, c in rows}


def billed(calls):
    """Every non-side call the mock answered, per served model."""
    out = defaultdict(lambda: {**{b: 0 for b in BUCKETS}, "cost": 0.0})
    for _, kind, model in calls:
        if kind in SIDE:
            continue
        total_in, cached, out_tokens, _, ticks = USAGE[kind]
        row = out[served(model)]
        row["input"] += total_in - cached
        row["cache_read"] += cached
        row["output"] += out_tokens
        row["cost"] += ticks / TICKS_PER_DOLLAR
    return {m: {**v, "cost": round(v["cost"], 6)} for m, v in out.items()}


def lines(path, kind):
    out = []
    for line in Path(path).read_text().splitlines():
        if f'"{kind}"' in line:
            out.append(json.loads(line))
    return out


def session_dir(sessions, sid):
    return next(p for p in sessions.glob(f"*/{sid}") if p.is_dir())


def history(root, binary, base):
    root.mkdir()
    home = root / "home"
    write_login(home, {SCOPE: entry()})
    sessions = home / ".grok/sessions"
    project = root / "my proj ü #1"
    project.mkdir()
    deep = root / ("ü" * 60) / "a folder name long enough to need a hash"
    deep.mkdir(parents=True)

    print(f"Running Grok {VERSION} headless against the mock")
    runs = {"first": grok("first", binary, home, project, base, "-p", SPAWN)}
    sid = runs["first"]["sessionId"]
    runs["resumed"] = grok("resumed", binary, home, project, base, "-r", sid, "-p", "plain follow-up")
    runs["forked"] = grok("forked", binary, home, project, base, "-r", sid, "--fork-session", "-p", "forked turn")
    runs["background"] = grok("background", binary, home, project, base, "-p", SPAWN_BG)
    runs["long"] = grok("long", binary, home, deep, base, "-p", "free turn")
    time.sleep(1)  # the background run's wake-up turn
    print("  calls: " + ", ".join(f"{run}/{kind}" for run, kind, _ in Mock.calls))

    print("\nWhere the files are")
    first = session_dir(sessions, sid)
    check(first.parent.name == urllib.parse.quote(str(project), safe=""),
          "sessions/<cwd percent-encoded, every byte but A-Z a-z 0-9 - _ . ~>/<session id>/updates.jsonl", first.parent.name)
    long_dir = session_dir(sessions, runs["long"]["sessionId"]).parent
    check(not urllib.parse.unquote(long_dir.name).startswith("/") and (long_dir / ".cwd").read_text().strip() == str(deep),
          f"a cwd over 255 bytes encoded is a slug and hash ({long_dir.name}) with the path in .cwd")
    kinds = {}
    for path in updates_files(sessions):
        summary = json.loads((Path(path).parent / "summary.json").read_text())
        kinds[Path(path).parent.name] = summary.get("session_kind")
    children = [s for s, k in kinds.items() if k == "subagent"]
    check(len(children) == 2 and len(kinds) == 6, "each subagent is a session of its own beside its parent, summary.json session_kind \"subagent\"", str(kinds))
    check(not list(sessions.glob("*/*/subagents/*/updates.jsonl")), "the parent's subagents/<id>/ holds only meta.json and output.json")

    print("\nWhat a turn_completed line holds")
    turn = lines(first / "updates.jsonl", "turn_completed")[0]
    params, update = turn["params"], turn["params"]["update"]
    usage = update["usage"]
    check(turn["method"] == "_x.ai/session/update" and params["sessionId"] == sid, "method _x.ai/session/update, params.sessionId the folder's name")
    check(update["prompt_id"] == runs["first"]["requestId"], "update.prompt_id is the prompt's id (headless: a fresh UUID, the result's requestId)")
    check(isinstance(params["_meta"].get("agentTimestampMs"), int) and abs(params["_meta"]["agentTimestampMs"] / 1000 - turn["timestamp"]) < 2,
          "params._meta.agentTimestampMs in ms, top-level timestamp in seconds")
    print(f"       top-level timestamp_us: {'timestamp_us' in turn}; _meta.eventId: {params['_meta'].get('eventId')}")
    spawn, child, final = USAGE["spawn"], USAGE["child"], USAGE["final"]
    check(usage["inputTokens"] == spawn[0] + child[0] + final[0] and usage["cachedReadTokens"] == spawn[1] + child[1] + final[1],
          "inputTokens includes cachedReadTokens (the wire's input_tokens, summed)", json.dumps(usage)[:200])
    check(usage["outputTokens"] == spawn[2] + child[2] + final[2] and usage["reasoningTokens"] == spawn[3] + child[3] + final[3],
          "outputTokens includes reasoningTokens (the wire's output_tokens, summed)")
    check(usage["cacheCreationTokens"] == 0, "cacheCreationTokens 0: the Responses API has none, only the Messages backend fills it")
    check(usage["costUsdTicks"] == spawn[4] + child[4] + final[4] and usage["costUsdTicks"] == runs["first"]["total_cost_usd_ticks"],
          "costUsdTicks is the wire's cost_in_usd_ticks summed, the cost the CLI reports itself (1e10 per USD)")
    check(set(usage["modelUsage"]) == {served(PARENT), served(CHILD)}, "modelUsage is keyed by the model the response names, not the one asked for",
          str(list(usage["modelUsage"])))
    check(usage["modelUsage"][served(CHILD)]["inputTokens"] == child[0], "a foreground subagent's calls are folded into the turn that spawned it")
    check(usage["modelCalls"] == 3 and usage["numTurns"] == 2, "modelCalls counts them too; numTurns only the parent's own calls")
    side = sum(USAGE[k][4] for r, k, _ in Mock.calls if r == "first" and k in SIDE)
    check(side > 0 and usage["costUsdTicks"] == runs["first"]["total_cost_usd_ticks"],
          f"the title and status-line calls ({side / TICKS_PER_DOLLAR:.6f} USD here) are in no turn's usage")
    child_id = lines(first / "updates.jsonl", "subagent_spawned")[0]["params"]["update"]["child_session_id"]
    child_line = lines(session_dir(sessions, child_id) / "updates.jsonl", "turn_completed")
    check(len(child_line) == 1 and child_line[0]["params"]["update"]["usage"]["inputTokens"] == child[0],
          "and the subagent's own session logs the same calls again in its own turn_completed")

    resumed = lines(first / "updates.jsonl", "turn_completed")
    check(len(resumed) == 2 and resumed[1]["params"]["update"]["prompt_id"] == runs["resumed"]["requestId"],
          "a resumed session appends to the same updates.jsonl, with a new prompt id")
    forked = lines(session_dir(sessions, runs["forked"]["sessionId"]) / "updates.jsonl", "turn_completed")
    check(len(forked) == 3 and all(f["params"]["sessionId"] == runs["forked"]["sessionId"] for f in forked)
          and [(f["params"]["update"]["prompt_id"], f["params"]["_meta"]["agentTimestampMs"]) for f in forked[:2]]
          == [(r["params"]["update"]["prompt_id"], r["params"]["_meta"]["agentTimestampMs"]) for r in resumed],
          "--fork-session copies the turns under the new session id, keeping prompt_id and _meta")
    background = lines(session_dir(sessions, runs["background"]["sessionId"]) / "updates.jsonl", "turn_completed")
    bg_usage = background[0]["params"]["update"]["usage"]
    check(bg_usage.get("usageIsIncomplete") is True and "costUsdTicks" not in bg_usage and served(CHILD) not in bg_usage["modelUsage"],
          "a turn that leaves a background subagent running: usageIsIncomplete, no cost at all, the subagent not in it", json.dumps(bg_usage)[:240])
    check(len(background) == 2 and background[1]["params"]["update"]["prompt_id"].startswith("subagent-completed-"),
          "when it finishes, the parent wakes for a turn of its own (prompt_id subagent-completed-<id>), still without the subagent's calls")
    free = lines(session_dir(sessions, runs["long"]["sessionId"]) / "updates.jsonl", "turn_completed")[0]["params"]["update"]["usage"]
    check("costUsdTicks" not in free and "costUsdTicks" not in free["modelUsage"][served(PARENT)], "a call billed $0 leaves no costUsdTicks (zero reads as unreported)")
    errors = [l for p in updates_files(sessions) for l in lines(p, "turn_completed") if "usage" not in l["params"]["update"]]
    print(f"       turns without usage (errors before any call): {len(errors)}")

    truth = billed(Mock.calls)
    print("\nIndependent count")
    fixed = fixed_ingest(sessions)
    ours = per_model(fixed.values())
    logged_cost = {m: v["cost"] for m, v in truth.items()}
    # What the CLI logged no cost for: the background run's first turn, and the $0 call.
    bg_calls = [k for r, k, _ in Mock.calls if r == "background" and k not in SIDE and k != "child"][:2]
    logged_cost[served(PARENT)] = round(logged_cost[served(PARENT)] - sum(USAGE[k][4] for k in bg_calls) / TICKS_PER_DOLLAR, 6)
    check({m: {b: v[b] for b in BUCKETS} for m, v in ours.items()} == {m: {b: v[b] for b in BUCKETS} for m, v in truth.items()},
          "every billed call's tokens counted once, per model",
          f"\n         billed {json.dumps(truth)}\n         fixed  {json.dumps(ours)}")
    check({m: v["cost"] for m, v in ours.items()} == logged_cost, "cost: every cost the CLI logged, once", f"{ours} vs {logged_cost}")
    check({r["cwd"] for r in fixed.values()} == {str(project), str(deep)}, "cwds: the project, with spaces and ü, and the long path from .cwd")
    check(len({k for k in fixed}) == len(fixed) and all(k.count(":") == 3 for k in fixed), "keys grok:<prompt_id>:<agentTimestampMs>:<model>")

    print("\nTinybar")
    rows = tinybar_rows(home / ".grok", root)
    check(rows == ours, "Tinybar counts the same tokens and logged costs per model", f"{rows} vs {ours}")
    print(f"       {json.dumps(rows, sort_keys=True)}")


def main():
    if not (BIN / "tinybar-cli").exists():
        raise SystemExit("Run `swift build` first.")
    # A home folder doesn't sandbox this: the CLI would use a managed key and proxy from there.
    if Path("/etc/grok").exists():
        raise SystemExit("This Mac has a managed Grok config in /etc/grok, so the real CLI wouldn't stay on the mock.")
    real = Path.home() / ".grok"
    before = fingerprint(real)
    root = Path(tempfile.mkdtemp(prefix="verify-grok-")).resolve()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}/v1"
    try:
        binary = install(root)
        live(root)
        differential(root, binary, base)
        logins(root, binary, base)
        history(root / "history", binary, base)
    finally:
        for client in list(Grok.running):
            client.close()
        subprocess.run(["pkill", "-f", str(root)], check=False)
        time.sleep(1)
        check(not subprocess.run(["pgrep", "-f", str(root)], capture_output=True).stdout, "no Grok process left behind")
        print("\nYour own Grok data")
        check(fingerprint(real) == before, "~/.grok is unchanged")
        if os.environ.get("KEEP"):
            print(f"Kept {root}")
        else:
            shutil.rmtree(root, ignore_errors=True)
    print(f"\nAll {passes} checks passed." if failures == 0 else f"\n{failures} of {passes + failures} checks FAILED.")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
