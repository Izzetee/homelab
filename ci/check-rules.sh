#!/usr/bin/env bash
# promtool unit tests of the alert rules. The PrometheusRule objects of a rendered file (the chart default rules that
# ci/render-argocd-helm.sh renders; only the groups that hold an alert a test names) and the PrometheusRule files under $APPS_DIR
# (whole) become one rule file, rules.yml, which every test file under $APPS_DIR/**/rules/tests/ names in rule_files.
#   ci/check-rules.sh <rendered-file>
# Prints promtool's result per test file and `OK rules tests=<n> groups=<g>`; `SKIP rules no files` when $APPS_DIR holds neither
# rule files nor tests; `FAIL rules ...` and exit 1 when rule files have no tests, a test names an alert no rule defines, or a test fails.
# PROMTOOL=<command> and YQ=<command> run a local promtool and yq instead of the pinned images (no network, read-only work directory).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PROMTOOL_IMAGE=docker.io/prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c
YQ_IMAGE=docker.io/mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
APPS_DIR=${APPS_DIR:-apps}
yq_docs() { # one compact JSON document per line
  if [[ -n ${YQ:-} ]]; then
    # shellcheck disable=SC2086 # YQ is a command line on purpose
    $YQ -o=json -I=0 '.' -
  else
    docker run --rm -i --network none "$YQ_IMAGE" -o=json -I=0 '.' -
  fi
}
promtool() {
  if [[ -n ${PROMTOOL:-} ]]; then
    # shellcheck disable=SC2086 # PROMTOOL is a command line on purpose
    (cd "$tmp" && $PROMTOOL "$@")
  else
    docker run --rm --network none --user "$(id -u):$(id -g)" -v "$tmp:/w:ro" -w /w --entrypoint /bin/promtool "$PROMTOOL_IMAGE" "$@"
  fi
}

[[ $# -eq 1 && -f $1 ]] || { echo "FAIL rules usage: $0 <rendered-file>"; exit 2; }
[[ -d $APPS_DIR && -r $APPS_DIR && -x $APPS_DIR ]] || { echo "FAIL rules $APPS_DIR is not a readable directory"; exit 1; }
# a discovery error fails; only "nothing found" may lead to SKIP (grep exits 1 for no match, 2 for an error)
rc=0
own_out=$(grep -rlx --include='*.yaml' 'kind: PrometheusRule' "$APPS_DIR") || rc=$?
((rc <= 1)) || { echo "FAIL rules cannot read the rule files under $APPS_DIR"; exit 1; }
tests_out=$(find "$APPS_DIR" -path '*/rules/tests/*.yaml' -type f) || { echo "FAIL rules cannot list the tests under $APPS_DIR"; exit 1; }
mapfile -t own < <(sort <<<"$own_out" | sed '/^$/d')
mapfile -t tests < <(sort <<<"$tests_out" | sed '/^$/d')
if ((${#own[@]} == 0 && ${#tests[@]} == 0)); then
  echo "SKIP rules no files"
  exit 0
fi
((${#tests[@]} > 0)) || { echo "FAIL rules ${#own[@]} rule files under $APPS_DIR but no tests in rules/tests/"; exit 1; }

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rules.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# the alerts the tests name; of the rendered chart rules only the groups that hold one of them are loaded (the others cost
# minutes of promtool time and no test reads them), the rule files of $APPS_DIR always stay whole
want=$(for f in "${tests[@]}"; do echo "---"; cat "$f"; done | yq_docs | jq -r '.tests[]?.alert_rule_test[]?.alertname' | sort -u | sed '/^$/d')
yq_docs <"$1" | jq -s --argjson want "$(printf '%s' "$want" | jq -Rn '[inputs | select(. != "")]')" \
  '[.[] | select(type == "object" and .kind == "PrometheusRule") | .spec.groups[]
    | select(any(.rules[]; (.alert // "") as $a | $want | index($a)))]' >"$tmp/chart.json"
{ for f in "${own[@]}"; do echo "---"; cat "$f"; done; } | yq_docs |
  jq -s '[.[] | select(type == "object" and .kind == "PrometheusRule") | .spec.groups[]]' >"$tmp/own.json"
jq -s '{groups: (.[0] + .[1])}' "$tmp/chart.json" "$tmp/own.json" >"$tmp/rules.yml"
names=()
for f in "${tests[@]}"; do
  b=$(basename "$f")
  [[ ! -e $tmp/$b ]] || { echo "FAIL rules two test files named $b"; exit 1; }
  cp "$f" "$tmp/$b"
  names+=("$b")
done
# every alert a test names must have a rule (the chart default rules come only from the render)
missing=$(comm -23 <(printf '%s\n' "$want") <(jq -r '.groups[].rules[].alert // empty' "$tmp/rules.yml" | sort -u))
if [[ -n $missing ]]; then
  while IFS= read -r a; do echo "FAIL rules alert $a is tested but has no rule"; done <<<"$missing"
  exit 1
fi
if promtool test rules "${names[@]}"; then
  echo "OK rules tests=${#names[@]} groups=$(jq '.groups | length' "$tmp/rules.yml")"
else
  echo "FAIL rules promtool test rules"
  exit 1
fi
