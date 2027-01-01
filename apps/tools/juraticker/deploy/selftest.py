#!/usr/bin/env python3
"""Offline self-test of deploy.py: the real `plan` and `deploy` code against a stub API server, GitHub, log storage and public names
on a fake clock. Every name, commit, run number and log line here is invented. Standard library only.
"""
import contextlib
import http.client
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
from typing import Any

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("deploy", HERE + "/deploy.py")
assert spec and spec.loader
D: Any = importlib.util.module_from_spec(spec)
spec.loader.exec_module(D)
REAL_REQUEST = D.request

SLUG = "example-org/example-app"
REPO = "ghcr.io/" + SLUG
NOON = 1_800_000_000 - 1_800_000_000 % 86400 + 12 * 3600
TOKENS = {"kube": "kube-token-value", "github": "github-token-value"}
STAMP = "2030-01-02T03:04:05.1234567Z "
PAGE_STATUS = {  # the test's own expectation, not the product's
    "https://juraticker.chill-town.de/": 200,
    "https://juraticker.chill-town.de/api/users/me": 401,
    "https://api-juraticker.chill-town.de/health": 200,
}
OUTPUT = []  # every printed line and termination message of every tick
AGENTS, AGENTS_URLS, LEAKS, VIOLATIONS = [], [], [], []
fails = 0


def check(cond, msg):
    global fails
    fails += not cond
    print(("ok   " if cond else "FAIL ") + msg)


def sha(n):
    return f"{n:040x}"


def ref(slot, n):
    return f"{REPO}/{slot}:{sha(n)}@sha256:{2 * n + (slot == 'frontend'):064x}"


def pair(n):
    return ref("backend", n), ref("frontend", n)


def build_lines(n):
    out = [STAMP + "##[group]Run docker push"]
    for slot in ("backend", "frontend"):
        image, digest = ref(slot, n).split("@")
        out += [STAMP + f"The push refers to repository [{REPO}/{slot}]", STAMP + "abc123: Pushed", STAMP + f"{image.split(':')[1]}: digest: {digest} size: 1234"]
    return out


class Cut(BaseException):
    """The pod is gone: nothing catches it."""


class Dep:
    def __init__(self, slot, image):
        self.images = {"backend": image} if slot == "backend" else {"frontend": image, "web-root": image}
        self.slot, self.served, self.notes, self.replicas = slot, image, {}, 1
        self.strategy = {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 1, "maxUnavailable": 0}}
        self.gen, self.changed, self.stale = 1, -1e9, False

    def ready(self, w):
        return not set(self.images.values()) & w.unready and w.t - self.changed >= 20

    def serving(self, w):
        if self.ready(w):
            self.served = self.images[self.slot]
        return self.served

    def body(self, w):
        if self.stale:  # the controller has not seen the change yet: the counts are still the old, complete ones
            observed, counts, self.stale = self.gen - 1, (1, 1, 1), False
        else:
            observed = self.gen
            if self.ready(w):
                counts = (1, 1, 1)
            elif self.images[self.slot] == self.served:  # the running version itself is down
                counts = (1, 1, 0)
            else:  # the old pod still serves, the new one is not ready
                counts = (2, 1, 1)
        containers = [{"name": self.slot, "image": self.images[self.slot]}]
        template = {"containers": containers}
        if self.slot == "frontend":
            template["initContainers"] = [{"name": "web-root", "image": self.images["web-root"]}]
        return {
            "metadata": {"generation": self.gen, "annotations": dict(self.notes)},
            "spec": {"replicas": self.replicas, "strategy": self.strategy, "template": {"spec": template}},
            "status": {"observedGeneration": observed, "replicas": counts[0], "updatedReplicas": counts[1], "availableReplicas": counts[2]},
        }


class World:
    def __init__(self, live=7, good: Any = "7.1", runs=(7,)):
        self.t = float(NOON)
        self.deps = {s: Dep(s, ref(s, live)) for s in D.SLOTS}
        if good:
            self.deps["backend"].notes[D.GOOD] = f"{good} {ref('backend', live)} {ref('frontend', live)}"
        self.runs, self.logs = [], {}
        for n in runs:
            self.run(n)
        self.unready, self.broken = set(), set()
        self.guard, self.down, self.github_down = "on", False, False
        self.location = "https://productionresultssa7.blob.core.windows.net/logs/{}?sig=signature-value"
        self.public: Any = None  # optional: called for each public request, returns a status or raises
        self.hook: Any = None  # optional: called after each request
        self.cut_at: Any = None
        self.steps = 0
        self.dumps, self.starts, self.patches, self.blob_auth, self.phase = 0, [], [], [], "plan"

    def run(self, n, attempt=1, conclusion: Any = "success", log=None, **other: Any):
        self.runs = [r for r in self.runs if r["run_number"] != n]
        self.runs.append(
            {"id": 1000 + n, "run_number": n, "run_attempt": attempt, "conclusion": conclusion, "head_sha": sha(n), "head_branch": "main",
             "event": "push", "path": ".github/workflows/ci.yml", "head_repository": {"full_name": "Example-Org/Example-App"}}
            | other
        )
        self.logs[1000 + n] = "\ufeff" + "\r\n".join(build_lines(n) if log is None else log) + "\r\n"

    # ---------------------------------------------------------------- state
    def live(self):
        b, f = self.deps["backend"], self.deps["frontend"]
        return b.images["backend"], f.images["frontend"], f.images["web-root"]

    def runs_pair(self, n):
        return self.live() == (ref("backend", n), ref("frontend", n), ref("frontend", n))

    def note(self, key):
        return self.deps["backend"].notes.get(key)

    def good_is(self, ident, n):
        return self.note(D.GOOD) == f"{ident} {ref('backend', n)} {ref('frontend', n)}"

    def set_image(self, slot, name, image):
        d = self.deps[slot]
        if d.images[name] != image:
            d.serving(self)
            d.images[name], d.changed, d.stale = image, self.t, True
            d.gen += 1

    # ---------------------------------------------------------------- the network
    def sleep(self, seconds):
        self.t += seconds

    def step(self):
        self.steps += 1
        if self.steps == self.cut_at:
            raise Cut

    def request(self, method, url, headers, body=None, timeout=10, limit=1 << 20, cafile=None):
        self.t += 0.1
        answer = self.answer(method, url, headers, body, timeout, limit)
        if self.hook:
            self.hook(self, method, url, body)
        self.step()
        return answer

    def answer(self, method, url, headers, body, timeout, limit):
        auth = headers.get("Authorization")
        if url.startswith("https://192.0.2.1:443/"):
            if auth != "Bearer " + TOKENS["kube"]:
                LEAKS.append("api without its token")
            return self.api(method, url, json.loads(body) if body else None)
        if url.startswith("https://api.github.com/"):
            if self.github_down:
                raise OSError("unreachable " + url + " " + auth)
            if auth != "Bearer " + TOKENS["github"]:
                LEAKS.append("github without its token")
            return self.github(url)
        if "blob.core" in url or "example.invalid" in url:
            self.blob_auth.append(auth)
            return 200, {}, self.logs[int(url.split("/logs/")[1].split("?")[0])].encode()[: limit + 1]
        AGENTS.append(headers.get("User-Agent"))
        AGENTS_URLS.append(url)
        if auth or timeout != 3 or limit != 0:
            LEAKS.append("public request with a token, a long timeout or a body read")
        want = PAGE_STATUS[url]
        if self.public:
            return self.public(self, url, want), {}, b""
        broken = self.down or {d.serving(self) for d in self.deps.values()} & self.broken
        return (502 if broken else want), {}, b""

    def api(self, method, url, body):
        m = re.fullmatch(r"https://192\.0\.2\.1:443/apis/apps/v1/namespaces/juraticker/deployments/(backend|frontend)(\?dryRun=All)?", url)
        if not m or method not in ("GET", "PATCH"):
            VIOLATIONS.append(method + " " + url)
            return 403, {}, b"{}"
        d, dry = self.deps[m[1]], bool(m[2])
        if method == "GET":
            return 200, {}, json.dumps(d.body(self)).encode()
        template = (body.get("spec") or {}).get("template", {}).get("spec", {})
        changes = [(c["name"], c["image"]) for c in template.get("containers", []) + template.get("initContainers", [])]
        if self.phase == "plan" and "spec" in body and not dry:
            VIOLATIONS.append("plan patched a spec without dryRun=All")
        denied = self.guard == "expression" or (
            self.guard != "off"
            and any(
                image.split(":")[0] != d.images[name].split(":")[0] or not re.fullmatch(r"[^:]+:[0-9a-f]{40}@sha256:[0-9a-f]{64}", image)
                for name, image in changes
            )
        )
        if denied:
            who = "some other webhook" if self.guard == "other" else f"ValidatingAdmissionPolicy '{D.POLICY}' with binding '{D.POLICY}'"
            return 422, {}, json.dumps({"message": f"{who} denied request: body-of-the-denial"}).encode()
        if not dry:
            self.patches.append((self.phase, m[1], body))
            for name, image in changes:
                self.set_image(m[1], name, image)
            new = body.get("metadata", {}).get("annotations", {})
            if D.TRIED in new:
                self.starts.append(new[D.TRIED])
            if set(new) - {D.GOOD, D.TRIED}:
                VIOLATIONS.append("foreign annotation")
            if new:
                d.notes.update(new)
                d.gen += 1
        return 200, {}, b"{}"

    def github(self, url):
        path = url.removeprefix(f"https://api.github.com/repos/{SLUG}/actions/")
        if path == "workflows/ci.yml/runs?branch=main&event=push&per_page=50":
            return 200, {}, json.dumps({"workflow_runs": self.runs}).encode()
        if m := re.fullmatch(r"runs/([0-9]+)/jobs\?filter=latest&per_page=100", path):
            jobs = [{"name": "lint", "id": 1, "conclusion": "success"}, {"name": "build", "id": int(m[1]), "conclusion": "success"}]
            return 200, {}, json.dumps({"jobs": jobs}).encode()
        if m := re.fullmatch(r"jobs/([0-9]+)/logs", path):
            return 302, {"Location": self.location.format(m[1])}, b""
        VIOLATIONS.append("github " + path)
        return 404, {}, b"{}"


class Tick:
    def __init__(self):
        self.code: Any = None
        self.plan, self.deploy = "", ""


def tick(w, pin="", dump_exit=0, dump_takes=1):
    """One job: init `plan`, init `dump`, `deploy`; a container that fails ends the pod."""
    w.t += 180
    result = Tick()
    with tempfile.TemporaryDirectory() as tmp:
        for name, token in (("api", TOKENS["kube"]), ("github", TOKENS["github"])):
            os.mkdir(f"{tmp}/{name}")
            with open(f"{tmp}/{name}/token", "w") as f:
                f.write(token + "\n")
        D.API_DIR, D.GITHUB_DIR, D.WORK, D.MESSAGE = f"{tmp}/api", f"{tmp}/github", tmp, f"{tmp}/message"
        D.now, D.sleep, D.request = (lambda: w.t), w.sleep, w.request
        os.environ.update(KUBERNETES_SERVICE_HOST="192.0.2.1", KUBERNETES_SERVICE_PORT="443", DEPLOY_PIN=pin)

        def container(mode):
            w.phase, out = mode, io.StringIO()
            try:
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                    code = D.main(["deploy.py", mode])
            finally:
                OUTPUT.append(out.getvalue())
            with open(D.MESSAGE) as f:
                OUTPUT.append(f.read())
            return code, out.getvalue()

        try:
            result.code, result.plan = container("plan")
            if result.code:
                return result
            w.step()
            if os.path.exists(tmp + "/dump"):
                w.t += dump_takes
                if dump_exit:
                    result.code = dump_exit
                    return result
                w.dumps += 1
                w.step()
            result.code, result.deploy = container("deploy")
        except Cut:
            result.code = "cut"
        return result


def spec_patches(w):
    return [p for p in w.patches if "spec" in p[2]]


def quiet(w, ticks=1, **kw):
    """Run ticks that must change nothing: no dump, no patch. Returns the last one."""
    before = (w.dumps, len(w.patches))
    t = [tick(w, **kw) for _ in range(ticks)][-1]
    return t if (w.dumps, len(w.patches)) == before else None


def newer(bad: Any = None, **kw):
    """Build 7 is confirmed live, build 8 is new; `bad` says what is wrong with it."""
    w = World(**kw)
    w.run(8)
    if bad == "page":
        w.broken = {ref("frontend", 8)}
    elif bad:
        w.unready = {ref(bad, 8)}
    return w


def returned_pair():
    w = newer(bad="page")
    seen = []
    w.hook = lambda w, *a: seen.append(w.live())
    rounds = len(AGENTS_URLS)
    t = tick(w)
    w.hook = None
    check((ref("backend", 8), ref("frontend", 8), ref("frontend", 8)) in seen, "return of a changed pair: all three image fields had changed")
    check(w.runs_pair(7), "return of a changed pair: backend, frontend and web-root are back")
    check(w.good_is("7.1", 7) and w.note(D.TRIED) == "8.1", "return of a changed pair: good unchanged, tried is the new id")
    check(t.code == 1 and "state=returned" in t.deploy and "reason=page-check" in t.deploy, "return of a changed pair: exit 1")
    check(AGENTS_URLS[rounds:].count(D.PAGES[0][0]) == 4, "return of a changed pair: after exactly four bad rounds")
    t = quiet(w, 3)
    check(t and t.code == 1 and w.starts == ["8.1"] and w.dumps == 1, "return of a changed pair: the next ticks do not start that build again")


def normal_and_test_value():
    w = newer()
    t = tick(w)
    check(t.code == 0 and w.runs_pair(8) and w.good_is("8.1", 8) and w.dumps == 1, "normal: new pair live and good, one dump")
    check("guard=denied" in t.plan and "state=deployed id=8.1" in t.deploy, "normal: guard proven, deployed")
    order = [(slot, body["spec"]["template"]["spec"]["containers"][0]["image"]) for _, slot, body in spec_patches(w)]
    check(order == [("backend", ref("backend", 8)), ("frontend", ref("frontend", 8))], "normal: backend first, then frontend")
    gens = [d.gen for d in w.deps.values()]
    t = quiet(w, 2)
    check(t and t.code == 0 and "state=idle" in t.plan and gens == [d.gen for d in w.deps.values()], "normal: later ticks exit 0 and write nothing")

    # first tick ever, test value set: backend image that does not exist, frontend the running one
    w = World(live=5, good=None)
    missing = f"{0:040d}@sha256:{0:064d}"
    pin = f"{missing} {ref('frontend', 5).split(':', 1)[1]}"
    w.unready = {f"{REPO}/backend:{missing}"}
    t = tick(w, pin=pin)
    b8, f8 = (x.split(":", 1)[1] for x in pair(7))
    check("guard=denied" in t.plan and f"id=7.1 sha={sha(7)} backend={b8} frontend={f8}" in t.plan and "reason=test-value" in t.plan, "test value: plan prints the candidate of main")
    check(t.code == 1 and "state=returned" in t.deploy and "reason=backend-rollout" in t.deploy, "test value: returned, backend rollout")
    check(w.good_is("0.0", 5) and w.runs_pair(5) and w.note(D.TRIED) == "0.1" and w.dumps == 1, "test value: good 0.0 is the running pair, tried 0.1, one dump")
    gens = [d.gen for d in w.deps.values()]
    t = quiet(w, 3, pin=pin)
    check(t and t.code == 1 and gens == [d.gen for d in w.deps.values()] and f"backend={b8}" in t.plan, "test value: not started again")
    t = tick(w)
    check(t.code == 0 and w.runs_pair(7) and w.good_is("7.1", 7) and w.dumps == 2, "test value emptied: the newest build goes live with one dump")

    for bad in ("", "x y", f"{missing}", f"{missing}  {missing}", f"{REPO}/backend:{missing} {missing}"):
        if bad:
            w = World()
            t = quiet(w, pin=bad)
            check(t and t.code == 1 and "reason=pin" in t.plan, "test value: a malformed value is refused")


def never_confirmed():
    w = World(live=5, good=None)
    w.down = True
    t = quiet(w, 5, pin=f"{pair(7)[0].split(':', 1)[1]} {pair(7)[1].split(':', 1)[1]}")
    check(t and t.code == 1 and "state=stopped" in t.plan and "id=7.1" in t.plan and w.note(D.GOOD) is None and not w.starts, "page check never works: no good, nothing started, candidate printed")
    w.github_down = True
    t = quiet(w)
    check(t and t.code == 1 and "state=stopped" in t.plan, "page check never works and GitHub away: still stopped")

    # rebuild: the seeds run; not complete, then the names do not answer, then all is well
    w = World(live=7, good=None, runs=(8,))
    w.unready, w.down = {ref("backend", 7)}, False
    t = quiet(w)
    check(t and t.code == 1 and "reason=unconfirmed-pair" in t.plan, "rebuild: waits while a Deployment is not complete")
    w.unready, w.down = set(), True
    t = quiet(w)
    check(t and t.code == 1, "rebuild: waits while the public names do not answer")
    w.down = False
    t = tick(w)
    first = w.patches[0][2]["metadata"]["annotations"][D.GOOD]
    check(first.startswith(f"0.0 {ref('backend', 7)} ") and t.code == 0 and w.good_is("8.1", 8) and w.dumps == 1, "rebuild: 0.0 is the seeds, then the newest build goes live")
    w = World(good=None)
    w.deps["frontend"].images["web-root"] = ref("frontend", 6)
    t = quiet(w)
    check(t and t.code == 1 and w.note(D.GOOD) is None, "first tick: web-root differs from frontend, no good")
    old = Dep("backend", ref("backend", 7)).body(w)
    old["status"]["replicas"] = 2
    check(not D.complete(old), "complete: an old pod still there is not complete")


def live_down_dump_and_cutoff():
    for what in ("crash-looping", "no longer pullable"):
        w = newer()
        w.unready = set(pair(7))
        t = tick(w)
        check(t.code == 0 and w.runs_pair(8) and w.good_is("8.1", 8) and w.dumps == 1, f"live version {what}: the newer build goes live")

    for code in (75, 76, 1):
        w = newer()
        t = tick(w, dump_exit=code)
        check(t.code == code and not w.patches and w.note(D.TRIED) is None, f"dump exit {code}: no patch, tried unchanged")
        check(tick(w).code == 0 and w.runs_pair(8), f"dump exit {code}: the next tick deploys")

    w = newer()
    t = tick(w, dump_takes=1000)
    check(t.code == 1 and "reason=cutoff" in t.deploy and not w.patches and w.note(D.TRIED) is None, "cutoff passed before the first patch: nothing changed")
    for bad in ("backend", "frontend", "page"):
        w = newer(bad=bad if bad != "page" else None)
        start = w.t + 180
        if bad == "page":  # no verdict in time: the check would need until after the cutoff
            seen = [0]
            w.public = lambda w, url, want, seen=seen: (seen.__setitem__(0, seen[0] + 1), want if seen[0] % 8 < 6 else 500)[1]
        t = tick(w, dump_takes=800)
        check(t.code == 1 and "state=returned" in t.deploy and "reason=cutoff" in t.deploy and w.runs_pair(7) and w.good_is("7.1", 7), f"cutoff at 900 s during {bad}: returned")
        check(w.t - start <= 900 + 260 + 1, f"cutoff during {bad}: the job ends within its deadline")


def cuts():
    """A cut after each single step (request or container boundary) of the first tick."""
    for bad in (None, "backend", "frontend", "page", "test-value"):
        k, ok, total = 0, True, 0
        while True:
            k += 1
            if bad == "test-value":
                w = World(live=5, good=None)
                missing = f"{0:040d}@sha256:{0:064d}"
                pin = f"{missing} {ref('frontend', 5).split(':', 1)[1]}"
                w.unready = {f"{REPO}/backend:{missing}"}
                base, target, ident = 5, None, "0.1"
            else:
                w, pin, base, target, ident = newer(bad=bad), "", 7, 8, "8.1"
            w.cut_at = k
            first = tick(w, pin=pin)
            if first.code != "cut":
                total = k - 1
                break
            w.cut_at = None
            started, confirmed, dumped = bool(w.starts), w.note(D.GOOD) or "", w.dumps
            codes = []
            for _ in range(4):
                t = tick(w, pin=pin)
                codes.append(t.code)
                live_newest = w.runs_pair(w.runs[-1]["run_number"])
                ok &= t.code != 0 or live_newest
            goes_live = target and not bad and (not started or confirmed.startswith("8.1"))
            end = target if goes_live else base
            good = ("8.1" if goes_live else "7.1") if target else "0.0"
            ok &= w.runs_pair(end) and w.good_is(good, end) and w.starts.count(ident) == 1
            # two dumps only for a cut between the dump and the first patch
            ok &= w.dumps == (2 if dumped and not started else 1)
            ok &= codes[-1] == (0 if goes_live else 1)
            if not ok:
                print(f"     first failing cut after step {k}: {bad} live={w.live()} starts={w.starts} dumps={w.dumps} codes={codes}")
                break
        check(ok and total > 5, f"cut after each of {total} steps, build {bad or 'good'}: confirmed pair, specs on it, started once")

    w = newer()
    w.hook = lambda w, method, url, body: (_ for _ in ()).throw(Cut) if method == "PATCH" and "?" not in url and "frontend" in url else None
    tick(w)
    w.hook = None
    w.run(9)
    t = tick(w)
    check("state=returned" in t.deploy and w.runs_pair(7) and w.dumps == 1, "newer build after a cut: one tick returns")
    check(tick(w).code == 0 and w.good_is("9.1", 9) and w.dumps == 2, "newer build after a cut: the next starts the newer build")

    w = newer()
    w.hook = lambda w, method, url, body: (_ for _ in ()).throw(Cut) if method == "PATCH" and "?" not in url else None
    tick(w)
    w.hook, w.github_down = None, True
    t = tick(w)
    check(t.code == 1 and "state=returned" in t.deploy and w.runs_pair(7), "GitHub away after a cut: returned")
    t = quiet(w)
    check(t and t.code == 1 and "reason=error-OSError" in t.plan, "GitHub away, nothing to return: exit 1")


def reruns_and_syncs():
    for conclusion in (None, "failure"):
        w = World(runs=(6, 7))
        w.run(8, conclusion=conclusion)
        t = quiet(w, 2)
        check(t and t.code == 1 and "state=idle" in t.plan and "id=7.1" in t.plan, f"newest build {conclusion or 'running'}: nothing due, exit 1")
        w.run(8, attempt=2)
        check(tick(w).code == 0 and w.good_is("8.2", 8), f"newest build {conclusion or 'running'}, then its rerun: the green attempt goes live")

    w = newer(bad="page", runs=(6, 7))
    tick(w)
    w.run(8, attempt=2, conclusion=None)
    t = quiet(w, 2)
    check(t and t.code == 1 and w.runs_pair(7), "bad build being rerun: no older build is taken")
    w.run(8, attempt=2)
    tick(w)
    t = quiet(w, 2)
    check(t and w.starts == ["8.1", "8.2"] and w.runs_pair(7), "bad build rerun: the new attempt is tried once")

    w = World(runs=(7,))
    w.run(6, attempt=2)
    t = quiet(w, 2)
    check(t and t.code == 0, "rerun of an older build: ignored")
    w.run(7, attempt=2)
    check(tick(w).code == 0 and w.good_is("7.2", 7) and w.starts == ["7.2"], "rerun of the live build: started like a new build")

    # a sync puts the old images back while the deploy runs
    w = newer()
    once = []

    def during(w, method, url, body):
        if method == "PATCH" and "frontend" in url and "?" not in url and not once:
            once.append(w.set_image("backend", "backend", ref("backend", 7)))

    w.hook = during
    t = tick(w)
    check(t.code == 1 and "reason=unsettled" in t.deploy and w.runs_pair(7) and w.good_is("7.1", 7), "sync during a deploy: returned")

    # a sync between the page check and the second read
    w = newer()
    seen = []

    def after_check(w, method, url, body):
        if url == D.PAGES[-1][0]:
            seen.append(url)
            if len(seen) == 3:
                w.set_image("frontend", "web-root", ref("frontend", 7))

    w.hook = after_check
    t = tick(w)
    check(t.code == 1 and "reason=unsettled" in t.deploy and w.good_is("7.1", 7) and w.runs_pair(7), "sync between page check and second read: no good")

    # the pods go down between the page check and the second read, the images stay
    w = newer()
    seen = []

    def down_after_check(w, method, url, body):
        if url == D.PAGES[-1][0]:
            seen.append(url)
            if len(seen) == 3:
                w.unready = {ref("backend", 8)}

    w.hook = down_after_check
    t = tick(w)
    check(t.code == 1 and "reason=unsettled" in t.deploy and w.good_is("7.1", 7) and w.runs_pair(7), "not complete at the second read: no good")

    # the first tick ever: something changes while the public names are checked
    for label in ("another image", "pods down"):
        w = World(good=None)

        def first_check(w, method, url, body, label=label):
            if url == D.PAGES[0][0]:
                if label == "pods down":
                    w.unready = set(pair(7))
                else:  # a finished rollout: only the comparison of the images can tell
                    w.deps["frontend"].images["web-root"] = ref("frontend", 6)

        w.hook = first_check
        t = quiet(w)
        check(t and t.code == 1 and "state=stopped" in t.plan and w.note(D.GOOD) is None, f"{label} during the first page check: no good")

    # a sync puts the bad image back while the return runs
    w = newer(bad="page")
    once = []

    def during_return(w, method, url, body):
        if method == "PATCH" and "frontend" in url and ref("frontend", 7) in (body or "") and not once:
            once.append(url)
            w.deps["frontend"].images["web-root"] = ref("frontend", 8)

    w.hook = during_return
    t = tick(w)
    check(t.code == 1 and "state=return-failed" in t.deploy and w.good_is("7.1", 7), "drift during the return: return-failed")
    w.hook = None
    t = tick(w)
    check(t.code == 1 and "state=returned" in t.deploy and w.runs_pair(7) and w.dumps == 1, "drift during the return: the next tick returns it")

    # two successful builds wait: the newer one is started, the older one never (the list is not in order)
    for bad in (False, True):
        w = World(runs=(7, 9, 8))
        w.broken = {ref("frontend", 9)} if bad else set()
        for _ in range(4):
            tick(w)
        check(w.starts == ["9.1"] and w.runs_pair(7 if bad else 9) and w.dumps == 1, f"two builds wait, the newer {'fails' if bad else 'goes live'}: the older is never started")

    for name, slot in (("backend", "backend"), ("frontend", "frontend"), ("web-root", "frontend")):
        w = World()
        w.set_image(slot, name, ref(slot, 6))
        check(tick(w).code == 1 and w.runs_pair(7) and not w.dumps, f"only {name} differs from good: returned, no dump")

    w = newer(bad="page")
    tick(w)
    for name, slot in (("backend", "backend"), ("frontend", "frontend"), ("web-root", "frontend")):
        w.set_image(slot, name, ref(slot, 8))
    t = tick(w)
    check(t.code == 1 and "state=returned" in t.deploy and "reason=differs-from-good" in t.deploy and w.runs_pair(7) and w.dumps == 1, "sync puts the bad images back after a return: returned again")


def source():
    cases: tuple[tuple[str, dict[str, Any]], ...] = (
        ("workflow_dispatch", {"event": "workflow_dispatch"}),
        ("pull request run", {"event": "pull_request"}),
        ("another branch or a tag", {"head_branch": "topic"}),
        ("another workflow file", {"path": ".github/workflows/other.yml"}),
        ("a fork", {"head_repository": {"full_name": "somebody/example-app"}}),
        ("no head repository", {"head_repository": None}),
        ("a short commit id", {"head_sha": "abc"}),
    )
    for label, kw in cases:
        w = World()
        w.run(9, **kw)
        t = quiet(w, 2)
        check(t and t.code == 0 and "id=7.1" in t.plan, f"source: {label} is ignored")

    good = build_lines(8)  # [group, H backend, noise, D backend, H frontend, noise, D frontend]
    digest = f"sha256:{99:064x}"
    forged = f"{sha(8)}: digest: {digest} size: 1"
    logs = {
        "only one image": good[:4],
        "a foreign tag": good[:6] + [STAMP + f"{sha(6)}: digest: {digest} size: 1"],
        "a fifth digest line with another tag": good + [STAMP + f"latest: digest: {digest} size: 1"],
        "a forged line after a carriage return": good[:6] + [STAMP + "noise\r" + STAMP + forged],
        "a masked line": good[:6] + [STAMP + f"***: digest: {digest} size: 1"],
        "a masked digest": good[:6] + [STAMP + f"{sha(8)}: digest: *** size: 1"],
        "a second backend line during the frontend build": good[:5] + [STAMP + forged] + good[5:],
        "the order swapped": good[:1] + good[4:] + good[1:4],
        "another repository": good + [STAMP + "The push refers to repository [ghcr.io/example-org/other]"],
        "a line without a time stamp": good[:6] + [forged],
        "a log over 10 MiB": good + ["x" * (10 << 20)],
    }
    for label, lines in logs.items():
        w = World()
        w.run(8, log=lines)
        t = quiet(w, 20)
        reason = "log-size" if "10 MiB" in label else "log-lines"
        check(t and t.code == 1 and f"reason={reason}" in t.plan and w.runs_pair(7), f"source: {label} is refused 20 times, no dump")
    w = World()
    w.run(8, log=good + [STAMP + "echo of\r" + STAMP + forged])
    check(tick(w).code == 0 and w.good_is("8.1", 8), "source: a carriage return inside a line starts no new line")

    for label, location in (
        ("another host", "https://logs.example.invalid/logs/{}?sig=signature-value"),
        ("a look-alike host", "https://productionresultssa1.blob.core.windows.net.example.invalid/logs/{}"),
        ("no https", "http://productionresultssa7.blob.core.windows.net/logs/{}"),
        ("the default port written out", "https://productionresultssa7.blob.core.windows.net:443/logs/{}"),
        ("a port", "https://productionresultssa7.blob.core.windows.net:8443/logs/{}"),
    ):
        w = newer()
        w.location = location
        t = quiet(w, 20)
        check(t and t.code == 1 and "reason=redirect" in t.plan and not w.blob_auth, f"source: redirect to {label} is not followed")
    w = newer()
    tick(w)
    check(w.blob_auth and set(w.blob_auth) == {None}, "source: no Authorization after the redirect")


def refusals():
    def recreate(w):
        w.deps["backend"].strategy = {"type": "Recreate"}

    def unavailable(w):
        w.deps["frontend"].strategy = {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 1, "maxUnavailable": "25%"}}

    def scaled(w):
        w.deps["frontend"].replicas = 0

    def note(key, value):
        return lambda w: w.deps["backend"].notes.__setitem__(key, value)

    def tag_only(w):
        w.deps["backend"].images["backend"] = f"{REPO}/backend:latest"

    def other_frontend(w):
        w.deps["frontend"].images["frontend"] = "ghcr.io/example-org/other/frontend:" + ref("frontend", 7).split(":", 1)[1]

    def guard(mode):
        return lambda w: setattr(w, "guard", mode)

    for label, change, reason in (
        ("Recreate", recreate, "strategy"),
        ("maxUnavailable above 0", unavailable, "strategy"),
        ("replicas 0", scaled, "replicas"),
        ("good malformed", note(D.GOOD, "7.1 something"), "annotation"),
        ("good off", note(D.GOOD, "off"), "annotation"),
        ("good empty", note(D.GOOD, ""), "annotation"),
        ("good of another repository", note(D.GOOD, f"7.1 {ref('frontend', 7)} {ref('frontend', 7)}"), "annotation"),
        ("tried malformed", note(D.TRIED, "8.1\n"), "annotation"),
        ("tried off", note(D.TRIED, "off"), "annotation"),
        ("an image without digest", tag_only, "image"),
        ("a frontend of another repository", other_frontend, "image"),
        ("foreign image not denied", guard("off"), "guard"),
        ("foreign image denied without the policy's name", guard("other"), "guard"),
        ("every patch denied by the policy", guard("expression"), "dry-run-422"),
    ):
        w = newer()
        change(w)
        t = quiet(w, 20)
        check(t and t.code == 1 and "state=refused" in t.plan and f"reason={reason}" in t.plan, f"refused 20 times, 0 dumps: {label}")


def page():
    def rounds(pattern):
        """`pattern`: True (good) or False (bad) per round, repeated. Returns the verdict and the seconds."""
        w = World()
        count = [-1]

        def public(w, url, want):
            count[0] += url == D.PAGES[0][0]
            fine = pattern[count[0] % len(pattern)]
            if fine == "hang":
                w.t += 3
                raise TimeoutError
            return want if fine else 500

        w.public = public
        D.now, D.sleep, D.request = (lambda: w.t), w.sleep, w.request
        start = w.t
        return D.page_check(start + 900), w.t - start, count[0] + 1

    check(rounds([False, True, True, True])[::2] == (True, 4), "page: one bad round, then good, passes")
    check(rounds([False, False, False, True, True, True])[::2] == (True, 6), "page: three bad rounds, then good, passes")
    verdict, seconds, n = rounds([False])
    check(not verdict and n == 4 and 30 <= seconds < 40, "page: four bad rounds fail after about 30 s")
    verdict, seconds, n = rounds(["hang"])
    check(not verdict and n == 4 and seconds <= 120, "page: hanging requests end")
    verdict, seconds, n = rounds([True, True, "hang"])
    check(not verdict and seconds <= 123, "page: without a verdict the check ends at 120 s")
    for bad in (1, 3):
        w = newer()
        seen = [0]
        w.public = lambda w, url, want, seen=seen, bad=bad: (seen.__setitem__(0, seen[0] + 1), 500 if seen[0] <= bad else want)[1]
        check(tick(w).code == 0 and w.good_is("8.1", 8), f"page: {bad} bad rounds in a deploy, no return")


def holds():
    day = NOON - 12 * 3600 + 86400
    for clock, held in (("00:19", False), ("00:20", True), ("03:59", True), ("04:00", False), ("07:29", False), ("07:30", True), ("08:19", True), ("08:20", False)):
        w = newer()
        h, m = map(int, clock.split(":"))
        w.t = day + h * 3600 + m * 60 - 180  # the tick adds 180 s
        t = tick(w)
        if held:
            check(t.code == 0 and "state=wait" in t.plan and not w.patches and not w.dumps, f"hold: {clock} waits, exit 0")
        else:
            check(t.code == 0 and w.good_is("8.1", 8), f"hold: {clock} deploys")
    w = newer()
    w.set_image("backend", "backend", ref("backend", 8))
    w.t = day + 3600
    t = tick(w)
    check(t.code == 1 and "state=returned" in t.deploy and w.runs_pair(7), "hold: a return is not held")


def plumbing():
    calls = []

    class Response:
        status, headers = 302, {"Location": "https://elsewhere.example.invalid/"}

        def read(self, n):
            calls.append(("read", n))
            return b""

    class Connection:
        def __init__(self, host, port, timeout, context):
            calls.append((host, port, timeout))

        def request(self, method, path, body, headers):
            calls.append((method, path))

        def getresponse(self):
            return Response()

        def close(self):
            calls.append("close")

    real = http.client.HTTPSConnection
    http.client.HTTPSConnection = Connection
    try:
        status = REAL_REQUEST("GET", "https://host.example.invalid/a?b=1", {}, limit=5)[0]
        REAL_REQUEST("GET", "https://host.example.invalid/", {}, timeout=3, limit=0)
    finally:
        http.client.HTTPSConnection = real
    want = [("host.example.invalid", 443, 10), ("GET", "/a?b=1"), ("read", 6), "close", ("host.example.invalid", 443, 3), ("GET", "/"), "close"]
    check(status == 302 and calls == want, "request: no redirect followed, bounded read, no body read for the public names")

    with open(HERE + "/cronjob.yaml") as f:
        text = f.read()
    found = re.search(r"command: (\[\"/bin/sh\".*\])$", text, re.MULTILINE)
    assert found
    command = json.loads(found[1].replace("'[ ! -e /work/dump ] || exec \"$@\"'", json.dumps('[ ! -e /work/dump ] || exec "$@"')))
    with tempfile.TemporaryDirectory() as tmp:
        command = [c.replace("/work/dump", tmp + "/dump") for c in command]
        without = subprocess.run(command + ["exit 75"], check=False).returncode
        open(tmp + "/dump", "w").close()
        with_marker = [subprocess.run(command + [f"exit {n}"], check=False).returncode for n in (0, 75, 76)]
    check(without == 0 and with_marker == [0, 75, 76], "dump container: runs the script only with the marker and keeps its exit code")


for case in (returned_pair, normal_and_test_value, never_confirmed, live_down_dump_and_cutoff, cuts, reruns_and_syncs, source, refusals, page, holds, plumbing):
    case()

everything = "".join(OUTPUT)
check(not VIOLATIONS, "order: only get and patch of the two Deployments, no spec patch from plan without dryRun=All " + " ".join(sorted(set(VIOLATIONS))))
check(set(AGENTS) == {"homelab-deploy/1"}, "page: own agent on every public request")
check(not LEAKS, "requests: each token only where it belongs " + " ".join(sorted(set(LEAKS))))
secrets = [*TOKENS.values(), "signature-value", "blob.core", "example.invalid", "body-of-the-denial", "Bearer", "Traceback"]
check(bool(everything) and not [s for s in secrets if s in everything], "output: no token, no redirect address, no response body")
line = re.compile(r"state=\S+ id=\S+ sha=\S+ backend=\S+ frontend=\S+ guard=\S+ reason=\S+")
odd = sorted({x for x in OUTPUT if x and not line.fullmatch(x.rstrip("\n"))})
check(not odd, "output: one line of fixed fields per container " + repr(odd[:3]))
print("RESULT OK" if not fails else f"RESULT FAIL ({fails} failed)")
sys.exit(1 if fails else 0)
