#!/usr/bin/env bash
# Self-test of ci/render-argocd-helm.sh with a stub helm (offline): the helm command line ArgoCD would run, the
# refusals, and that an unpinned image in a rendered chart reaches the image check and fails it, and that the rule check runs on the out file and its failure fails the render.
#   ci/render-argocd-helm-selftest.sh
# YQ=<command> runs a local yq instead of the pinned image.
# shellcheck disable=SC2015,SC2016 # `A && ok || bad` reports, and $values is a literal ArgoCD reference
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SRC=$PWD
t=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/render-selftest.XXXXXX")
trap 'rm -rf "$t"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL selftest $1"; fails=$((fails + 1)); }

# stub helm: logs its argv, renders one Deployment whose image is $STUB_IMAGE; STUB_FAIL=1 fails every call with
# "chart not found", STUB_FAIL_TIMES=<n> fails the first n calls (counted by the log lines) with STUB_ERR
cat >"$t/helm" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
[[ -z ${STUB_FAIL:-} ]] || { echo "Error: chart not found" >&2; exit 1; }
if [[ -n ${STUB_FAIL_TIMES:-} ]] && (($(wc -l <"$STUB_LOG") <= STUB_FAIL_TIMES)); then echo "$STUB_ERR" >&2; exit 1; fi
cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: x
spec:
  template:
    spec:
      nodeSelector:
        kubernetes.io/arch: amd64
      containers:
        - name: c
          image: ${STUB_IMAGE:-example.test/app:1.0.0@sha256:0000000000000000000000000000000000000000000000000000000000000000}
YAML
STUB
chmod +x "$t/helm"
# stub rule check: logs "$APPS_DIR $1" to $STUB_RULES_LOG, exits $STUB_RULES_RC (default 0)
cat >"$t/check-rules" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "$APPS_DIR" "$1" >>"$STUB_RULES_LOG"
exit "${STUB_RULES_RC:-0}"
STUB
chmod +x "$t/check-rules"
export CHECK_RULES="$t/check-rules" STUB_RULES_LOG="$t/rules.log"

mkrepo() { # mkrepo <dir>: apps tree with a values file
  rm -rf "$1"
  mkdir -p "$1/apps/platform/demo"
  printf 'replicas: 1\n' >"$1/apps/platform/demo/values.yaml"
}
app() { # app <dir> <name> <extra source fields...> : multi-source Application, values from this repository
  local d=$1 name=$2 rev=$3 vf=${4:-\$values/apps/platform/demo/values.yaml} refrepo=${5:-https://github.com/example-owner/homelab.git}
  cat >"$d/apps/$name.yaml" <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $name
  namespace: argocd
spec:
  project: platform
  destination:
    server: https://kubernetes.default.svc
    namespace: demo-ns
  sources:
    - repoURL: https://charts.example.test/stable
      chart: demo-chart
      targetRevision: "$rev"
      helm:
        releaseName: demo
        valueFiles:
          - $vf
    - repoURL: $refrepo
      targetRevision: main
      ref: values
YAML
}
run() { # run <repo dir> [env...]: out, rc
  rc=0
  : >"$t/log"
  : >"$t/rules.log"
  out=$(cd "$1" && shift && env HELM="$t/helm" STUB_LOG="$t/log" "$@" APPS_DIR=apps bash "$SRC/ci/render-argocd-helm.sh" "$t/rendered.yaml" 2>&1) || rc=$?
}
# the script works on the repository root of its own location: run a copy placed under the fixture repo
expect() { # expect <label> <rc 0|1> <regex>
  if { [[ $2 == 0 && $rc == 0 ]] || [[ $2 == 1 && $rc != 0 ]]; } && [[ $out =~ $3 ]]; then ok "$1"; else bad "$1 (rc=$rc out=$out)"; fi
}
fixture() { mkrepo "$t/r"; mkdir -p "$t/r/ci"; cp "$SRC/ci/render-argocd-helm.sh" "$t/r/ci/"; }
runfx() { # run the copy inside the fixture repo
  rc=0
  : >"$t/log"
  : >"$t/rules.log"
  out=$(env HELM="$t/helm" STUB_LOG="$t/log" GITHUB_REPOSITORY=example-owner/homelab RENDER_RETRY_DELAY=0 "$@" bash "$t/r/ci/render-argocd-helm.sh" "$t/rendered.yaml" 2>&1) || rc=$?
}
rulecalls() { wc -l <"$t/rules.log" | tr -d ' '; }
calls() { wc -l <"$t/log" | tr -d ' '; }

fixture
runfx
expect "no Application: SKIP, exit 0" 0 'SKIP render no files'
expect "no chart.txt: SKIP chart-pin" 0 'SKIP chart-pin no files'

# chart pins: chart.txt and the NOTICE beside it; each FAIL case changes one thing of the good fixture
pin='example.test/charts/demo:2026.12.5@sha256:8ea01d0432ebe16ab90f33a1e497c2d914acfa50704c5607966caeb68bcbe181'
sha40=0123456789abcdef0123456789abcdef01234567
pinfx() { # pinfx: the good fixture, the owner's NOTICE form with extra free-text lines
  mkdir -p "$t/r/apps/tools/demo"
  printf '%s\n' "$pin" >"$t/r/apps/tools/demo/chart.txt"
  cat >"$t/r/apps/tools/demo/NOTICE" <<NOTICE
Demo bundles a chart under a licence.
Release: v2026.12.5 $sha40
Chart: $pin
License text: copied at commit $sha40
Licence confirmation: confirmed on 2026-12-21
NOTICE
}
pinfx
runfx
expect "chart pin with the full NOTICE form passes" 0 'OK   chart-pin apps/tools/demo'
rm "$t/r/apps/tools/demo/NOTICE"
runfx
expect "no NOTICE beside chart.txt fails" 1 'FAIL chart-pin apps/tools/demo NOTICE is missing'
pinfx; sed -i.bak 's/@sha256:8ea0/@sha256:9ea0/' "$t/r/apps/tools/demo/NOTICE"; rm "$t/r/apps/tools/demo/NOTICE.bak"
runfx
expect "a NOTICE digest that differs fails" 1 'FAIL chart-pin apps/tools/demo NOTICE has no single Chart line'
pinfx; sed -i.bak 's/^Release: v2026.12.5/Release: v2026.12.4/' "$t/r/apps/tools/demo/NOTICE"; rm "$t/r/apps/tools/demo/NOTICE.bak"
runfx
expect "a NOTICE release tag that differs fails" 1 'FAIL chart-pin apps/tools/demo NOTICE Release line is not'
pinfx; printf 'Release: v2026.12.5 %s\n' "$sha40" >>"$t/r/apps/tools/demo/NOTICE"
runfx
expect "two Release lines fail" 1 'FAIL chart-pin apps/tools/demo NOTICE has not exactly one Release line'
pinfx; printf '%s\n' "$pin" >>"$t/r/apps/tools/demo/chart.txt"
runfx
expect "two lines in chart.txt fail" 1 'FAIL chart-pin apps/tools/demo chart.txt is not exactly one line'
pinfx; printf '%s' "$pin" >"$t/r/apps/tools/demo/chart.txt"
runfx
expect "chart.txt without a final newline fails" 1 'FAIL chart-pin apps/tools/demo chart.txt has no final newline'
pinfx; printf '%sf\n' "$pin" >"$t/r/apps/tools/demo/chart.txt"
runfx
expect "a 65-hex digest in chart.txt fails" 1 'FAIL chart-pin apps/tools/demo chart.txt is not name:tag'
pinfx; printf '%s\0\n' "$pin" >"$t/r/apps/tools/demo/chart.txt"
runfx
expect "a NUL byte before the newline fails" 1 'FAIL chart-pin apps/tools/demo chart.txt holds bytes other than'
pinfx; { printf 'example.test/charts/de'; printf '\0'; printf 'mo:2026.12.5@sha256:8ea01d0432ebe16ab90f33a1e497c2d914acfa50704c5607966caeb68bcbe181\n'; } >"$t/r/apps/tools/demo/chart.txt"
runfx
expect "a NUL byte inside the pin line fails" 1 'FAIL chart-pin apps/tools/demo chart.txt (holds bytes|is not name)'
pinfx; mv "$t/r/apps/tools/demo/chart.txt" "$t/real-chart.txt"; ln -s "$t/real-chart.txt" "$t/r/apps/tools/demo/chart.txt"
runfx
expect "a chart.txt that is a symlink fails" 1 'FAIL chart-pin apps/tools/demo chart.txt is a symlink'
# a pin FAIL next to a chart that renders: both lines print, the run ends at the final exit 1
rm "$t/r/apps/tools/demo/chart.txt"; pinfx; printf '%s\n' "$pin" >>"$t/r/apps/tools/demo/chart.txt"
app "$t/r" good 1.2.3
runfx
expect "a pin FAIL while a chart renders still exits 1" 1 'FAIL chart-pin apps/tools/demo chart.txt is not exactly one line.*OK   render good demo-chart@1.2.3'
rm "$t/r/apps/good.yaml"
rm -rf "$t/r/apps/tools"

app "$t/r" good 1.2.3
runfx
expect "an exact version renders" 0 'OK   render good demo-chart@1.2.3'
want='template demo demo-chart --repo https://charts.example.test/stable --version 1.2.3 --namespace demo-ns --kube-version 1.34.0 --include-crds -f apps/platform/demo/values.yaml'
[[ $(cat "$t/log") == "$want" ]] && ok "helm command line equals ArgoCD's (release, repo, version, namespace, crds, values)" || bad "helm argv: $(cat "$t/log")"
grep -q 'kind: Deployment' "$t/rendered.yaml" && ok "rendered documents land in the out file" || bad "out file"

# the render reaches the image check: a pinned image passes, an unpinned one fails
STUB_IMAGE='example.test/app:1.0.0' runfx
if env YQ="${YQ:-}" bash "$SRC/ci/check-images.sh" "$t/rendered.yaml" >"$t/img.out" 2>&1; then bad "unpinned image canary passed the image check"; else
  grep -q 'FAIL image example.test/app:1.0.0 not digest-pinned' "$t/img.out" && ok "an unpinned image in a rendered chart fails the image check" || bad "canary output: $(cat "$t/img.out")"
fi

rm "$t/r/apps/good.yaml"
for rev in '^1.2.0' '~1.2' '*' latest 1.x '>=1.0.0' '1.2' ''; do
  app "$t/r" bad "$rev"
  runfx
  expect "targetRevision '$rev' refused" 1 'FAIL render bad targetRevision .* is not an exact version'
  [[ ! -s $t/log ]] || bad "helm ran for targetRevision '$rev'"
done
rm "$t/r/apps/bad.yaml"

app "$t/r" refs 1.2.3 '$other/apps/platform/demo/values.yaml'
runfx
expect "a values file naming no ref source is refused" 1 'names no source with ref other'
app "$t/r" refs 1.2.3 '$values/apps/platform/demo/values.yaml' https://github.com/example-owner/other-repo.git
runfx
expect "values from another repository refused" 1 'comes from a repository other than this one'
app "$t/r" refs 1.2.3 '$values/apps/platform/demo/values.yaml' https://github.com/other-owner/homelab.git
runfx
expect "values from the same repository name under another owner refused" 1 'comes from a repository other than this one'
app "$t/r" refs 1.2.3 '$values/apps/platform/demo/values.yaml' https://github.com/Example-Owner/Homelab
runfx
expect "the own repository (URL without .git, any case) is accepted" 0 'OK   render refs demo-chart@1.2.3'
runfx GITHUB_REPOSITORY=
expect "without GITHUB_REPOSITORY and an origin remote the repository is unknown: refused" 1 'this repository is unknown'
git -C "$t/r" init -q && git -C "$t/r" remote add origin https://github.com/example-owner/homelab.git
runfx GITHUB_REPOSITORY=
expect "the origin remote identifies this repository when GITHUB_REPOSITORY is unset" 0 'OK   render refs demo-chart@1.2.3'
rm -rf "$t/r/.git"
app "$t/r" refs 1.2.3 '$values/apps/platform/missing.yaml'
runfx
expect "a missing values file refused" 1 'not found in this repository'
app "$t/r" refs 1.2.3 '$values/../outside.yaml'
runfx
expect "a path with .. refused" 1 'not found in this repository'
app "$t/r" refs 1.2.3 'values.yaml'
runfx
expect "a plain values path (a file of the chart repository) refused" 1 'is not of the form'
rm "$t/r/apps/refs.yaml"

# inline values, valuesObject, parameters, skipCrds, single source
cat >"$t/r/apps/inline.yaml" <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: inline
spec:
  destination:
    namespace: other-ns
  source:
    repoURL: https://charts.example.test/stable
    chart: other-chart
    targetRevision: v2.0.0-rc.1
    helm:
      skipCrds: true
      values: |
        a: 1
      valuesObject:
        b: 2
      parameters:
        - name: image.tag
          value: v2
YAML
runfx
expect "inline values, object and parameters render" 0 'OK   render inline other-chart@v2.0.0-rc.1'
grep -q -- '--set image.tag=v2' "$t/log" && ! grep -q -- 'other-chart.*--include-crds' "$t/log" && grep -c -- ' -f ' "$t/log" >/dev/null && ok "parameter passed as --set, skipCrds drops --include-crds" || bad "inline argv: $(cat "$t/log")"
rm "$t/r/apps/inline.yaml"

# an Application whose source is a path (no chart) and other kinds are ignored
cat >"$t/r/apps/path.yaml" <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: path-app
spec:
  source:
    repoURL: https://github.com/example-owner/homelab.git
    path: apps/x
    targetRevision: main
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: not-an-app
YAML
rm -f "$t/r/apps/good.yaml"
runfx
expect "path sources and other kinds are ignored" 0 'SKIP render no files'
rm "$t/r/apps/path.yaml"

app "$t/r" good 1.2.3
runfx STUB_FAIL=1
expect "a failing helm template fails the step" 1 'FAIL render good helm template of demo-chart@1.2.3 failed \(Error: chart not found\)'
[[ $(calls) == 1 ]] && ok "a non-transient error is not retried" || bad "chart not found ran helm $(calls) times"

# transient download errors are retried with backoff; a persistent one still fails after 4 attempts
jwt='Error: failed to fetch https://github.com/example-owner/charts/releases/download/demo-chart-1.2.3/demo-chart-1.2.3.tgz : 618 jwt:expired'
runfx STUB_FAIL_TIMES=1 STUB_ERR="$jwt"
expect "618 jwt:expired once, then the retry renders" 0 'RETRY render good demo-chart@1.2.3 attempt 1 of 4 .*618 jwt:expired.*OK   render good demo-chart@1.2.3'
[[ $(calls) == 2 ]] && ok "one retry after one transient failure" || bad "jwt once: helm ran $(calls) times"
runfx STUB_FAIL_TIMES=1 STUB_ERR='Error: looks like "https://charts.example.test/stable" is not a valid chart repository or cannot be reached: failed to fetch https://charts.example.test/stable/index.yaml : 503 Service Unavailable'
expect "a 503 on the index is retried and renders" 0 'OK   render good demo-chart@1.2.3'
runfx STUB_FAIL_TIMES=1 STUB_ERR='Error: Get "https://charts.example.test/stable/index.yaml": net/http: TLS handshake timeout'
expect "a network timeout is retried and renders" 0 'OK   render good demo-chart@1.2.3'
runfx STUB_FAIL_TIMES=9 STUB_ERR="$jwt"
expect "a persistent 618 jwt:expired still fails the step" 1 'FAIL render good helm template of demo-chart@1.2.3 failed \(.*618 jwt:expired\)'
[[ $(calls) == 4 ]] && ok "a persistent transient error stops after 4 attempts" || bad "persistent jwt: helm ran $(calls) times"
runfx STUB_FAIL_TIMES=9 STUB_ERR='Error: failed to fetch https://charts.example.test/stable/demo-chart-1.2.3.tgz : 404 Not Found'
expect "a 404 fails the step" 1 'failed \(.*404 Not Found\)'
[[ $(calls) == 1 ]] && ok "a 404 is not retried" || bad "404: helm ran $(calls) times"
# a printed helm error carries no URL query string (a signed download link) in RETRY and FAIL lines
runfx STUB_FAIL_TIMES=9 STUB_ERR='Error: failed to fetch https://example.test/demo-chart-1.2.3.tgz?sp=r&sig=example-only : 618 jwt:expired'
expect "a signed link fails after its retries" 1 'RETRY render good .*failed to fetch https://example.test/demo-chart-1.2.3.tgz : 618 jwt:expired.*FAIL render good .*failed to fetch https://example.test/demo-chart-1.2.3.tgz : 618 jwt:expired'
[[ $out != *sig=* && $out != *'?'* ]] && ok "the query string is stripped from RETRY and FAIL lines" || bad "query string printed: $out"
for d in x 08 -1 10000 '1 2'; do
  runfx RENDER_RETRY_DELAY="$d"
  expect "RENDER_RETRY_DELAY '$d' refused" 1 'RENDER_RETRY_DELAY is not a number of seconds from 0 to 9999'
  [[ ! -s $t/log ]] || bad "helm ran with RENDER_RETRY_DELAY '$d'"
done
runfx RENDER_RETRY_DELAY=9999 STUB_FAIL_TIMES=0
expect "RENDER_RETRY_DELAY 9999 (the bound) is accepted" 0 'OK   render good demo-chart@1.2.3'

# the rule check runs after a successful render, on the out file; its failure fails the render
runfx
expect "rule check runs on the out file" 0 'OK   render good demo-chart@1.2.3'
[[ $(rulecalls) == 1 && $(cat "$t/rules.log") == "apps $t/rendered.yaml" ]] && ok "the rule check ran once, with APPS_DIR and the out file" || bad "rule check log: $(cat "$t/rules.log")"
runfx STUB_RULES_RC=1
expect "a failing rule check fails the render" 1 'OK   render good demo-chart@1.2.3'
[[ $(rulecalls) == 1 ]] && ok "the failing rule check ran once" || bad "failing rule check ran $(rulecalls) times"
runfx STUB_FAIL=1
[[ $(rulecalls) == 0 ]] && ok "no rule check after a failed render" || bad "rule check ran after a failed render"
rm -f "$t/r/apps/good.yaml"
runfx
expect "no Helm source still runs the rule check" 0 'SKIP render no files'
[[ $(rulecalls) == 1 ]] && ok "the rule check ran with no Helm source" || bad "no Helm source: rule check ran $(rulecalls) times"
app "$t/r" good 1.2.3

# ci/check-rules.sh itself: an empty apps dir skips, a missing one fails (not a silent skip)
mkdir -p "$t/emptyapps"
rc=0; out=$(APPS_DIR="$t/emptyapps" bash "$SRC/ci/check-rules.sh" "$t/rendered.yaml" 2>&1) || rc=$?
[[ $rc == 0 && $out == 'SKIP rules no files' ]] && ok "check-rules: an empty apps dir is a SKIP" || bad "check-rules empty dir (rc=$rc out=$out)"
rc=0; out=$(APPS_DIR="$t/no-such-dir" bash "$SRC/ci/check-rules.sh" "$t/rendered.yaml" 2>&1) || rc=$?
[[ $rc == 1 && $out == FAIL\ rules\ *'is not a readable directory' ]] && ok "check-rules: a missing apps dir fails" || bad "check-rules missing dir (rc=$rc out=$out)"
# no test names an alert (expression tests only): no chart group loads, only the repository rule file (one group)
mkdir -p "$t/ex/apps/o/rules/tests"
printf 'kind: PrometheusRule\nspec:\n  groups:\n    - name: own\n      rules:\n        - alert: OwnAlert\n          expr: up == 0\n' >"$t/ex/apps/o/rules/own.yaml"
printf 'tests:\n  - interval: 1m\n    promql_expr_test:\n      - expr: up\n        eval_time: 0m\n        exp_samples: []\n' >"$t/ex/apps/o/rules/tests/expr.yaml"
printf 'kind: PrometheusRule\nspec:\n  groups:\n    - name: chart\n      rules:\n        - record: chart:up\n          expr: up\n        - alert: ChartAlert\n          expr: up == 0\n' >"$t/ex/render.yaml"
rc=0; out=$(cd "$SRC" && APPS_DIR="$t/ex/apps" PROMTOOL=true bash ci/check-rules.sh "$t/ex/render.yaml" 2>&1) || rc=$?
[[ $rc == 0 && $out == 'OK rules tests=1 groups=1' ]] && ok "check-rules: no alert named by a test loads no chart group" || bad "check-rules empty alert list (rc=$rc out=$out)"

[[ $fails == 0 ]] || { echo "render-argocd-helm-selftest: $fails failure(s)"; exit 1; }
echo "render-argocd-helm-selftest OK"
