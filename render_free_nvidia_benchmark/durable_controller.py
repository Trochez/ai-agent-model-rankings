"""Opt-in Supabase ledger client. No credentials in this repository.
Each NVIDIA call must be durably reserved before network I/O. No retry of
ambiguous writes. The database fences expired leases and deduplicates events.
"""
import hmac
import json
import os
import re
import threading
import time
import urllib.request


class LedgerError(RuntimeError):
    pass


class Ledger:
    def __init__(self, url, key, token, run_id, lease_id, transport=None,
                 worker_email=None, worker_password=None):
        if not re.fullmatch(r"https://[a-z0-9]+\.supabase\.co", url.rstrip("/")):
            raise LedgerError("invalid Supabase endpoint")
        if not key or len(token) < 32:
            raise LedgerError("missing ledger credentials")
        if not re.fullmatch(r"v2-\d{4}-\d{2}-\d{2}(?:-r\d+)?", run_id):
            raise LedgerError("invalid run identity")
        if not re.fullmatch(r"[a-f0-9]{32}", lease_id):
            raise LedgerError("invalid lease identity")
        self.url = url.rstrip("/")
        self.key = key
        self.token = token
        self.run_id = run_id
        self.lease_id = lease_id
        self.failed = threading.Event()
        self._transport = transport
        self._worker_email = worker_email
        self._worker_password = worker_password
        self._access_token = None
        self._expires = 0
        self._auth_lock = threading.Lock()
        if transport is None and (not worker_email or not worker_password):
            raise LedgerError("missing dedicated worker credentials")

    @classmethod
    def from_env(cls, run_id, lease_id):
        return cls(os.getenv("BENCHMARK_SUPABASE_URL", ""),
                   os.getenv("BENCHMARK_SUPABASE_ANON_KEY", ""),
                   os.getenv("BENCHMARK_DISPATCH_TOKEN", ""),
                   run_id, lease_id,
                   worker_email=os.getenv("BENCHMARK_WORKER_EMAIL", ""),
                   worker_password=os.getenv("BENCHMARK_WORKER_PASSWORD", ""))

    def _post(self, path, body, access_token=None):
        headers = {"apikey": self.key, "Content-Type": "application/json",
                   "Accept": "application/json"}
        if access_token:
            headers["Authorization"] = "Bearer " + access_token
        req = urllib.request.Request(self.url + path,
            data=json.dumps(body, separators=(",", ":")).encode("utf-8"),
            headers=headers, method="POST")
        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                return None
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=10) as response:
            raw = response.read(4_000_001)
        if len(raw) > 4_000_000:
            raise ValueError("response too large")
        return json.loads(raw)

    def _worker_session(self):
        # Cache a short-lived authenticated worker JWT in memory only.
        # Concurrent requests share one login; no administrative key is needed.
        with self._auth_lock:
            if self._access_token and time.monotonic() < self._expires - 60:
                return self._access_token
            data = self._post("/auth/v1/token?grant_type=password",
                {"email":self._worker_email,"password":self._worker_password})
            token = data.get("access_token")
            ttl = data.get("expires_in")
            if (not isinstance(token,str) or token.count(".") != 2
                or type(ttl) is not int or ttl <= 60
                or data.get("user",{}).get("email","").lower() != self._worker_email.lower()):
                raise ValueError("invalid worker session")
            self._access_token = token
            self._expires = time.monotonic() + ttl
            return token

    def _rpc(self, method, **params):
        if self.failed.is_set():
            raise LedgerError("ledger fail-closed")
        body = dict(p_token=self.token, p_run=self.run_id,
                    p_lease=self.lease_id, **params)
        try:
            if self._transport is not None:
                return self._transport(method, body)
            return self._post("/rest/v1/rpc/" + method, body, self._worker_session())
        except Exception as exc:
            self.failed.set()
            # Do not expose URL, tokens, SQL error bodies, or request data.
            raise LedgerError("ledger RPC failed: " + method) from None

    def _require(self, condition):
        if not condition:
            self.failed.set()
            raise LedgerError("invalid ledger response")

    def claim(self):
        out = self._rpc("nb_claim")
        if out is None:
            return None
        self._require(isinstance(out, dict) and out.get("run_id") == self.run_id
            and out.get("lease_id") == self.lease_id
            and type(out.get("calls")) is int
            and type(out.get("calls_ceiling")) is int
            and 0 <= out["calls"] <= out["calls_ceiling"] <= 7000
            and type(out.get("batch")) is int and 1 <= out["batch"] <= 504
            and type(out.get("event_count")) is int and 0 <= out["event_count"] <= 50000)
        return out

    def reserve(self):
        out = self._rpc("nb_reserve")
        self._require(type(out) is int and 1 <= out <= 7000)
        return out

    def append(self, event):
        self._require(isinstance(event, dict) and event.get("schema") == 2
                      and event.get("run_id") == self.run_id
                      and event.get("kind") in ("inventory", "probe", "trial"))
        self._require(self._rpc("nb_append", p_event=event) is True)

    def read_events(self, count):
        result = []
        for offset in range(0, count, 100):
            page = self._rpc("nb_read_events", p_offset=offset)
            self._require(isinstance(page, list) and len(page) == min(100, count-offset))
            for e in page:
                self._require(isinstance(e, dict) and e.get("schema") == 2
                    and e.get("run_id") == self.run_id
                    and e.get("kind") in ("inventory", "probe", "trial"))
            result.extend(page)
        return result

    def finish(self, status, summary):
        out = self._rpc("nb_finish", p_status=status, p_summary=summary)
        self._require(out in ("queued", "completed", "completed_with_gaps",
                              "partial_budget", "failed", "week_ended"))
        return out


def authorized_header(header, token):
    return bool(token and len(token) >= 32 and hmac.compare_digest(
        (header or "").encode("utf-8"), ("Bearer " + token).encode("utf-8")))


def selftest():
    token = "x"*40
    run = "v2-2026-11-30-r1"
    lease = "a"*32
    assert authorized_header("Bearer "+token, token)
    assert not authorized_header("Bearer "+token+"x", token)
    assert not authorized_header("Bearer "+token, "")
    calls = []
    event = {"schema":2,"run_id":run,"kind":"trial","data":{}}
    def mock(method, body):
        assert body["p_token"] == token and body["p_run"] == run and body["p_lease"] == lease
        calls.append(method)
        return {"nb_claim":{"run_id":run,"lease_id":lease,"calls":0,"calls_ceiling":200,
                            "batch":1,"event_count":1},
                "nb_reserve":1,"nb_append":True,"nb_read_events":[event],"nb_finish":"completed"}[method]
    x = Ledger("https://testproject.supabase.co", "fake", token, run, lease, mock)
    assert x.claim()["calls"] == 0
    assert x.reserve() == 1
    x.append(event)
    assert x.read_events(1) == [event]
    assert x.finish("completed", {}) == "completed"
    assert calls == ["nb_claim","nb_reserve","nb_append","nb_read_events","nb_finish"]
    def lost(method, body):
        raise TimeoutError("simulated ambiguous commit")
    x = Ledger("https://testproject.supabase.co", "fake", token, run, lease, lost)
    try:
        x.reserve()
    except LedgerError:
        pass
    else:
        raise AssertionError("ambiguous reservation accepted")
    assert x.failed.is_set()
    try:
        x.reserve()
    except LedgerError:
        pass
    else:
        raise AssertionError("failed ledger reused")
    # Unconfigured production mode must fail closed, and a valid session is cached.
    try:
        Ledger("https://testproject.supabase.co", "fake", token, run, lease)
    except LedgerError:
        pass
    else:
        raise AssertionError("worker identity not required")
    x = Ledger("https://testproject.supabase.co", "fake", token, run, lease,
               worker_email="fixture@example.com", worker_password="fixture-only")
    http_calls = []
    def fake_post(path, body, access_token=None):
        http_calls.append(path)
        if path.startswith("/auth/"):
            assert access_token is None and body["email"] == "fixture@example.com"
            return {"access_token":"fixture.jwt.signature","expires_in":3600,
                    "user":{"email":"fixture@example.com"}}
        assert access_token == "fixture.jwt.signature"
        return 1
    x._post = fake_post
    assert x.reserve() == 1 and x.reserve() == 1
    assert http_calls == ["/auth/v1/token?grant_type=password",
                          "/rest/v1/rpc/nb_reserve","/rest/v1/rpc/nb_reserve"]
    print("DURABLE_CLIENT_SELFTEST_OK", flush=True)
