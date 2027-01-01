"""Keeps the Deployments `backend` and `frontend` on the newest successful `main` build of their repository.

`deploy.py plan` decides, makes every refusal and writes a plan into /work; `deploy.py deploy` carries the plan out.
The repository is derived from the live image names. No token, redirect address or response body is ever printed.
State, in annotations of `backend`: `good` = `<run>.<attempt> <backend ref> <frontend ref>` (last confirmed pair), `tried` = `<run>.<attempt>`.
"""
import contextlib
import http.client
import json
import os
import re
import ssl
import sys
import time
from urllib.parse import urlsplit

NS = "juraticker"
SLOTS = ("backend", "frontend")
GOOD, TRIED = "deploy.homelab.io/good", "deploy.homelab.io/tried"
POLICY = "app-images-only"
AGENT = "homelab-deploy/1"
WORKFLOW = "ci.yml"
PAGES = (
    ("https://juraticker.chill-town.de/", 200),
    ("https://juraticker.chill-town.de/api/users/me", 401),
    ("https://api-juraticker.chill-town.de/health", 200),
)
LOG_HOST = r"productionresultssa[0-9]+\.blob\.core\.windows\.net"
PART = r"[0-9a-f]{40}@sha256:[0-9a-f]{64}"
REF = r"[^\s:@]+:" + PART
ID = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
STAMP = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+Z "
TEST_ID = (0, 1)
HOLDS = ((20, 240), (450, 500))  # minutes of the UTC day in which no build is started
FORWARD, ROLLOUT, RETURN = 900, 240, 260  # seconds: all forward steps, one rollout, the whole return
API_DIR, GITHUB_DIR, WORK = "/var/run/deploy/api", "/var/run/deploy/github", "/work"
MESSAGE = "/dev/termination-log"
now, sleep = time.time, time.sleep
fields = {}


class Refused(Exception):
    """A fixed, printable reason."""


def why(error):
    return error.args[0] if isinstance(error, Refused) else "error-" + type(error).__name__


def report(code, **new):
    fields.update(new)
    line = " ".join(f"{k}={fields.get(k, '-')}" for k in ("state", "id", "sha", "backend", "frontend", "guard", "reason"))
    print(line, flush=True)
    with open(MESSAGE, "w") as f:
        f.write(line)
    return code


def read(path):
    with open(path) as f:
        return f.read().strip()


def request(method, url, headers, body=None, timeout=10, limit=1 << 20, cafile=None):
    """One HTTPS request, no redirect followed, no proxy; at most limit + 1 bytes of the body (none with limit 0)."""
    u = urlsplit(url)
    c = http.client.HTTPSConnection(u.hostname, u.port or 443, timeout=timeout, context=ssl.create_default_context(cafile=cafile))
    try:
        c.request(method, (u.path or "/") + ("?" + u.query if u.query else ""), body, headers)
        r = c.getresponse()
        return r.status, r.headers, r.read(limit + 1) if limit else b""
    finally:
        c.close()


# ---------------------------------------------------------------- Deployments
def kube(method, name, body=None, query=""):
    host = f"{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ.get('KUBERNETES_SERVICE_PORT', '443')}"
    headers = {"Authorization": "Bearer " + read(API_DIR + "/token"), "User-Agent": AGENT}
    if body is not None:
        headers["Content-Type"] = "application/strategic-merge-patch+json"
        body = json.dumps(body)
    url = f"https://{host}/apis/apps/v1/namespaces/{NS}/deployments/{name}{query}"
    status, _, data = request(method, url, headers, body, cafile=API_DIR + "/ca.crt")
    return status, data


def get_all():
    out = {}
    for name in SLOTS:
        status, data = kube("GET", name)
        if status != 200:
            raise Refused(f"api-{status}")
        out[name] = json.loads(data)
    return out


def patch(name, body):
    status, _ = kube("PATCH", name, body)
    if status != 200:
        raise Refused(f"api-{status}")


def images(live):
    def one(slot, key, name):
        return next(c["image"] for c in live[slot]["spec"]["template"]["spec"][key] if c["name"] == name)

    return one("backend", "containers", "backend"), one("frontend", "containers", "frontend"), one("frontend", "initContainers", "web-root")


def backend_patch(image, tried=None):
    body = {"spec": {"template": {"spec": {"containers": [{"name": "backend", "image": image}]}}}}
    if tried:
        body["metadata"] = {"annotations": {TRIED: tried}}
    return body


def frontend_patch(image):
    one = [{"name": "frontend", "image": image}]
    return {"spec": {"template": {"spec": {"containers": one, "initContainers": [{"name": "web-root", "image": image}]}}}}


def good_patch(ident, backend, frontend):
    return {"metadata": {"annotations": {GOOD: f"{ident} {backend} {frontend}"}}}


def complete(d):
    """The current spec is observed and no old replica is left: wanted = all = updated = available."""
    n, s = d["spec"]["replicas"], d.get("status") or {}
    return s.get("observedGeneration", 0) >= d["metadata"]["generation"] and all(s.get(k, 0) == n for k in ("replicas", "updatedReplicas", "availableReplicas"))


def wait(names, deadline):
    while True:
        with contextlib.suppress(Exception):  # one failed read is not a failed rollout
            live = get_all()
            if all(complete(live[n]) for n in names):
                return True
        if now() >= deadline:
            return False
        sleep(5)


def confirmed(pair):
    """Read again: the three images are `pair` (backend, frontend) and both Deployments are complete. Asked before every write of `good`."""
    with contextlib.suppress(Exception):
        live = get_all()
        return images(live) == (pair[0], pair[1], pair[1]) and all(complete(d) for d in live.values())
    return False


# ---------------------------------------------------------------- public names
def round_ok():
    for url, want in PAGES:
        try:
            if request("GET", url, {"User-Agent": AGENT}, timeout=3, limit=0)[0] != want:
                return False
        except Exception:
            return False
    return True


def page_check(deadline):
    """A round every 10 s: three good ones in a row pass; four bad ones in a row, 120 s or the deadline fail."""
    end = min(now() + 120, deadline)
    good = bad = 0
    while now() < end:
        started = now()
        if round_ok():
            good, bad = good + 1, 0
        else:
            good, bad = 0, bad + 1
        if good == 3:
            return True
        if bad == 4:
            return False
        sleep(max(0, min(started + 10, end) - now()))
    return False


# ---------------------------------------------------------------- GitHub
def github(path, limit=8 << 20):
    headers = {
        "Authorization": "Bearer " + read(GITHUB_DIR + "/token"),
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": AGENT,
    }
    return request("GET", "https://api.github.com/repos/" + path, headers, timeout=30, limit=limit)


def github_json(path):
    status, _, data = github(path)
    if status != 200:
        raise Refused(f"github-{status}")
    return json.loads(data)


def main_runs(slug):
    runs = github_json(f"{slug}/actions/workflows/{WORKFLOW}/runs?branch=main&event=push&per_page=50")["workflow_runs"]
    return [
        r
        for r in runs
        if r["path"] == ".github/workflows/" + WORKFLOW
        and r["event"] == "push"
        and r["head_branch"] == "main"
        and ((r.get("head_repository") or {}).get("full_name") or "").lower() == slug
        and re.fullmatch("[0-9a-f]{40}", r["head_sha"])
    ]


def build_log(slug, run):
    jobs = [j for j in github_json(f"{slug}/actions/runs/{int(run['id'])}/jobs?filter=latest&per_page=100")["jobs"] if j["name"] == "build"]
    if len(jobs) != 1 or jobs[0]["conclusion"] != "success":
        raise Refused("build-job")
    status, headers, _ = github(f"{slug}/actions/jobs/{int(jobs[0]['id'])}/logs")
    if status != 302:
        raise Refused(f"github-{status}")
    target = headers.get("Location") or ""
    u = urlsplit(target)
    if u.scheme != "https" or not re.fullmatch(LOG_HOST, u.netloc):
        raise Refused("redirect")
    limit = 10 << 20
    status, _, data = request("GET", target, {"User-Agent": AGENT}, timeout=30, limit=limit)  # without the token
    if status != 200:
        raise Refused(f"log-{status}")
    if len(data) > limit:
        raise Refused("log-size")
    return data.decode("utf-8-sig", "replace")


def proven(slug, repos, run):
    """The two image references of a run, from the push lines of its build log: exactly four, in this order."""
    found = []
    for line in build_log(slug, run).split("\n"):  # only a line feed ends a line
        line = line.removesuffix("\r")
        if m := re.fullmatch(STAMP + r"The push refers to repository \[([^\]]*)\]", line):
            found.append(("repository", m[1]))
        elif m := re.fullmatch(STAMP + r"(\S+): digest: (sha256:[0-9a-f]{64}) size: [0-9]+", line):
            found.append((m[1], m[2]))
    sha = run["head_sha"]
    if len(found) != 4 or (found[0], found[2]) != (("repository", repos[0]), ("repository", repos[1])) or (found[1][0], found[3][0]) != (sha, sha):
        raise Refused("log-lines")
    return f"{repos[0]}:{sha}@{found[1][1]}", f"{repos[1]}:{sha}@{found[3][1]}"


# ---------------------------------------------------------------- plan
def ident(text):
    m = re.fullmatch(ID, text)
    if not m:
        raise Refused("annotation")
    return int(m[1]), int(m[2])


def dotted(pair):
    return f"{pair[0]}.{pair[1]}"


def run_id(run):
    return int(run["run_number"]), int(run["run_attempt"])


def show(run, refs=None):
    fields.update(id=dotted(run_id(run)), sha=run["head_sha"])
    if refs:
        fields.update(backend=refs[0].split(":", 1)[1], frontend=refs[1].split(":", 1)[1])


def held(t):
    minute = int(t // 60) % 1440
    return any(a <= minute < b for a, b in HOLDS)


def save(plan_data):
    with open(WORK + "/plan.json", "w") as f:
        json.dump(plan_data, f)


def plan():
    start = now()
    live = get_all()
    for d in live.values():
        strategy = d["spec"]["strategy"]
        if strategy["type"] != "RollingUpdate" or str(strategy["rollingUpdate"]["maxUnavailable"]) != "0":
            raise Refused("strategy")
        if not d["spec"]["replicas"]:
            raise Refused("replicas")
    running = images(live)
    m = re.fullmatch(r"ghcr\.io/([a-z0-9._-]+/[a-z0-9._-]+)/backend:" + PART, running[0])
    if not m:
        raise Refused("image")
    slug = m[1]
    repos = tuple(f"ghcr.io/{slug}/{s}" for s in SLOTS)

    def is_ref(text, repo):
        return re.fullmatch(re.escape(repo) + ":" + PART, text)

    if not (is_ref(running[1], repos[1]) and is_ref(running[2], repos[1])):
        raise Refused("image")
    notes = live["backend"]["metadata"].get("annotations") or {}
    tried = ident(notes.get(TRIED, "0.0"))
    if GOOD in notes:
        m = re.fullmatch(f"({ID}) ({REF}) ({REF})", notes[GOOD])
        if not (m and is_ref(m[4], repos[0]) and is_ref(m[5], repos[1])):
            raise Refused("annotation")
        good, pair = ident(m[1]), (m[4], m[5])
    elif confirmed(running[:2]) and page_check(start + FORWARD) and confirmed(running[:2]):
        good, pair = (0, 0), running[:2]
        patch("backend", good_patch("0.0", *pair))
        live = get_all()
    else:
        with contextlib.suppress(Exception):  # only to print what `main` would bring
            run = max((r for r in main_runs(slug) if r["conclusion"] == "success"), key=run_id)
            show(run, proven(slug, repos, run))
        return report(1, state="stopped", reason="unconfirmed-pair")

    back = {"backend": pair[0], "frontend": pair[1]}
    if running != (pair[0], pair[1], pair[1]):  # a cut run or a sync: back, never forward
        save({"mode": "return", "good": back})
        return report(0, state="return", reason="differs-from-good")

    runs = main_runs(slug)
    if not runs:
        raise Refused("no-run")
    newest = max(runs, key=run_id)
    successful = [r for r in runs if r["conclusion"] == "success"]
    candidate = max(successful, key=run_id) if successful else None
    pin = os.environ.get("DEPLOY_PIN", "")
    refs = None
    if candidate:
        show(candidate)
        if pin or (run_id(candidate) > good and run_id(candidate) > tried):
            try:
                refs = proven(slug, repos, candidate)
                show(candidate, refs)
            except Exception:
                if not pin:
                    raise
    target = run_id(candidate) if candidate else None
    if pin:
        m = re.fullmatch(f"({PART}) ({PART})", pin)
        if not m:
            raise Refused("pin")
        target, refs = TEST_ID, (f"{repos[0]}:{m[1]}", f"{repos[1]}:{m[2]}")
    if not target or not (target > good and target > tried):
        current = run_id(newest)[0] == good[0] and all(complete(d) for d in live.values())
        return report(0 if current else 1, state="idle", reason="current" if current else "newest-not-live")
    if held(now()):
        return report(0, state="wait", reason="hold")

    if not refs:
        raise Refused("no-refs")
    # the guard: a foreign repository must be refused by name, and every patch of `deploy` must pass
    status, data = kube("PATCH", "backend", backend_patch(f"{repos[0]}-x:{refs[0].split(':', 1)[1]}"), "?dryRun=All")
    if status == 200 or f"ValidatingAdmissionPolicy '{POLICY}'" not in json.loads(data).get("message", ""):
        raise Refused("guard")
    fields["guard"] = "denied"
    text = dotted(target)
    for name, body in (("backend", backend_patch(refs[0], text)), ("frontend", frontend_patch(refs[1])), ("backend", good_patch(text, *refs))):
        status, _ = kube("PATCH", name, body, "?dryRun=All")
        if status != 200:
            raise Refused(f"dry-run-{status}")
    save({"mode": "deploy", "start": start, "id": text, "newest": run_id(newest)[0], "backend": refs[0], "frontend": refs[1], "good": back})
    open(WORK + "/dump", "w").close()
    return report(0, state="deploy", reason="test-value" if pin else "new-build")


# ---------------------------------------------------------------- deploy
def forward(p, end):
    """Backend, then frontend, then the public check, then `good`. Returns None or the reason to go back."""
    try:
        for name, body in (("backend", backend_patch(p["backend"], p["id"])), ("frontend", frontend_patch(p["frontend"]))):
            if now() >= end:
                return "cutoff"
            patch(name, body)
            if not wait((name,), min(now() + ROLLOUT, end)):
                return "cutoff" if now() >= end else name + "-rollout"
        if not page_check(end):
            return "cutoff" if now() >= end else "page-check"
        if not confirmed((p["backend"], p["frontend"])):
            return "unsettled"
        patch("backend", good_patch(p["id"], p["backend"], p["frontend"]))
    except Exception as error:
        return why(error)
    return None


def deploy():
    try:
        p = json.loads(read(WORK + "/plan.json"))
    except FileNotFoundError:
        return report(0, state="none")
    reason = "differs-from-good"
    if p["mode"] == "deploy":
        fields.update(id=p["id"], sha=p["backend"].split(":")[1].split("@")[0], backend=p["backend"].split(":", 1)[1], frontend=p["frontend"].split(":", 1)[1])
        end = p["start"] + FORWARD
        if now() >= end:  # nothing was changed
            return report(1, state="stopped", reason="cutoff")
        reason = forward(p, end)
        if reason is None:
            return report(0 if ident(p["id"])[0] == p["newest"] else 1, state="deployed")
    back = p["good"]["backend"], p["good"]["frontend"]
    for name, body in (("backend", backend_patch(back[0])), ("frontend", frontend_patch(back[1]))):
        with contextlib.suppress(Exception):  # the other one still goes back
            patch(name, body)
    wait(SLOTS, now() + RETURN)
    return report(1, state="returned" if confirmed(back) else "return-failed", reason=reason)


def main(argv):
    fields.clear()
    try:
        return {"plan": plan, "deploy": deploy}[argv[1]]()
    except Exception as error:  # no traceback: it could carry an address
        return report(1, state="refused", reason=why(error))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
