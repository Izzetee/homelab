#!/usr/bin/env bash
# Renders every Helm source of an ArgoCD Application under apps/ the way ArgoCD does (chart from its repository
# at the pinned targetRevision, with the values files, inline values and parameters the Application names), so the
# rendered manifests can go through kubeconform and the image check like every other manifest.
#   ci/render-argocd-helm.sh <out-file>      appends the rendered documents to <out-file> (created empty)
# Run from anywhere; it works on the repository root. A Helm source is a source that sets `chart`; a source that
# is a path with its own Chart.yaml is rendered by the local-chart step of CI. Value files must be `$ref/path` of
# a source of this repository (`ref:`), the layout ArgoCD needs to read values from Git next to a chart.
# Prints `OK render <app> <chart>@<version>` per source, `SKIP render no files`, `FAIL render <app> <reason>`;
# exit 1 on any FAIL. A chart or index download that fails with a transient error (HTTP 429, 5xx, GitHub's
# `618 jwt:expired` of an expired release-asset link, a network timeout or reset) is retried with backoff, 4 attempts
# in all, each retry printed as `RETRY render ...`; any other error fails at once. No cache: CI keeps no state.
# After a successful render it runs ci/check-rules.sh on <out-file>: the alert rule tests need the chart default rules of this render.
# CHECK_RULES=<command> replaces it (self-test).
# HELM=<command> runs a local helm instead of the pinned image, YQ=<command> a local yq (tests, local use).
# RENDER_RETRY_DELAY=<seconds> is the first backoff (default 5, doubled per retry; the self-test uses 0).
# Before the rendering, independent of it: every $APPS_DIR/**/chart.txt (an OCI chart pin, the file Renovate reads) is one line
# `name:tag@sha256:<64 hex>` plus a final newline, and the NOTICE beside it names the same chart: exactly one line
# `Chart: <that line>` and exactly one line `Release: v<tag> <40 hex>`; every other NOTICE line is free text. A chart bump must
# update NOTICE in the same pull request. Prints `OK chart-pin <dir>`, `FAIL chart-pin <dir> <reason>`, `SKIP chart-pin no files`.
# This repository is $GITHUB_REPOSITORY (owner/name, set on the runner), else the owner/name of the `origin` remote; a values
# source of any other repository is refused. KUBE_VERSION sets --kube-version (default 1.34.0, the version kubeconform checks).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

HELM_IMAGE=alpine/helm:4.3.3@sha256:7a67b35df96f2ebc295072d4748a82853224c8ea70eed5aaddc107482d0589ba
YQ_IMAGE=docker.io/mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
KUBE_VERSION=${KUBE_VERSION:-1.34.0}
APPS_DIR=${APPS_DIR:-apps}
EXACT_VERSION='^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
ATTEMPTS=4
RETRY_DELAY=${RENDER_RETRY_DELAY:-5}
# helm's fetch errors: `failed to fetch <url> : <status>` and Go's `Get "<url>": <network error>`
TRANSIENT='failed to fetch [^ ]+ : (429|5[0-9][0-9]|618)( |$)|Get "https://[^"]+": .*(i/o timeout|connection reset by peer|TLS handshake timeout|unexpected EOF|Client\.Timeout exceeded)'

[[ $# -eq 1 ]] || { echo "FAIL render usage: $0 <out-file>"; exit 2; }
[[ $RETRY_DELAY =~ ^(0|[1-9][0-9]{0,3})$ ]] || { echo "FAIL render RENDER_RETRY_DELAY is not a number of seconds from 0 to 9999"; exit 2; }
out=$1
tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/render.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$out"
fail=0

lasterr() { # last line of a helm error file, without URL query strings (signed download links), at most 200 characters
  tail -n 1 "$1" | sed -E 's/\?[^" ]*//g' | cut -c1-200
}
self_slug() { # owner/name of this repository, lowercase, without .git; empty when unknown
  local u=${GITHUB_REPOSITORY:-}
  [[ -n $u ]] || u=$(git config --get remote.origin.url 2>/dev/null | sed -E 's#^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)##' || true)
  u=${u%.git}
  [[ $u =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && printf '%s' "$u" | tr '[:upper:]' '[:lower:]'
  return 0
}
SELF=$(self_slug)
yq_docs() { # one compact JSON document per line
  if [[ -n ${YQ:-} ]]; then
    # shellcheck disable=SC2086 # YQ is a command line on purpose
    $YQ -o=json -I=0 '.' -
  else
    docker run --rm -i "$YQ_IMAGE" -o=json -I=0 '.' -
  fi
}
helm() {
  if [[ -n ${HELM:-} ]]; then
    # shellcheck disable=SC2086 # HELM is a command line on purpose
    $HELM "$@"
  else
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/work" -v "$tmp:$tmp:ro" -w /work "$HELM_IMAGE" "$@"
  fi
}

# chart pins: chart.txt and the NOTICE beside it
PIN_RE='^[a-z0-9][a-z0-9./_-]*:[A-Za-z0-9_][A-Za-z0-9._-]*@sha256:[a-f0-9]{64}$'
pin_reason() { # pin_reason <dir>: prints why the pin of the directory is wrong, nothing when it is right
  local f=$1/chart.txt n=$1/NOTICE lines pin tag rel
  [[ ! -L $f ]] || { echo "chart.txt is a symlink"; return; }
  mapfile -t lines <"$f"
  ((${#lines[@]} == 1)) || { echo "chart.txt is not exactly one line"; return; }
  [[ -z $(tail -c 1 "$f") ]] || { echo "chart.txt has no final newline"; return; }
  pin=${lines[0]}
  [[ $pin =~ $PIN_RE ]] || { echo "chart.txt is not name:tag@sha256:<64 hex>"; return; }
  cmp -s "$f" <(printf '%s\n' "$pin") || { echo "chart.txt holds bytes other than the pin and one newline"; return; }
  tag=${pin#*:} tag=${tag%%@*}
  [[ -f $n ]] || { echo "NOTICE is missing"; return; }
  [[ $(grep -c '^Chart: ' "$n" || true) == 1 && $(grep -cxF "Chart: $pin" "$n" || true) == 1 ]] ||
    { echo "NOTICE has no single Chart line equal to chart.txt"; return; }
  [[ $(grep -c '^Release: ' "$n" || true) == 1 ]] || { echo "NOTICE has not exactly one Release line"; return; }
  rel=$(grep '^Release: ' "$n")
  [[ $rel == "Release: v$tag "* && ${rel#"Release: v$tag "} =~ ^[0-9a-f]{40}$ ]] ||
    { echo "NOTICE Release line is not 'Release: v$tag <40 hex>'"; return; }
}
pins=0
while IFS= read -r f; do
  pins=$((pins + 1))
  why=$(pin_reason "$(dirname "$f")")
  if [[ -n $why ]]; then echo "FAIL chart-pin $(dirname "$f") $why"; fail=1; else echo "OK   chart-pin $(dirname "$f")"; fi
done < <(find "$APPS_DIR" \( -type f -o -type l \) -name chart.txt 2>/dev/null | sort)
((pins > 0)) || echo "SKIP chart-pin no files"

# one JSON job per Helm source of every Application
: >"$tmp/jobs.jsonl"
while IFS= read -r f; do
  # shellcheck disable=SC2094 # $f is only read (the second use is a label for the job)
  yq_docs <"$f" | jq -c --arg f "$f" '
    select(type == "object" and ((.apiVersion // "") | tostring | startswith("argoproj.io/")) and .kind == "Application")
    | . as $a | (if .spec.sources then .spec.sources else [.spec.source // empty] end) as $src
    | ($src | map(select(.ref != null) | {(.ref): .repoURL}) | add // {}) as $refs
    | $src[] | select(.chart != null)
    | {file: $f, app: $a.metadata.name, ns: ($a.spec.destination.namespace // "default"), repo: .repoURL, chart: .chart,
       rev: ((.targetRevision // "") | tostring), release: (.helm.releaseName // $a.metadata.name),
       files: (.helm.valueFiles // []), values: (.helm.values // ""), obj: (.helm.valuesObject // null),
       params: [(.helm.parameters // [])[] | "\(.name)=\(.value)"], skipCrds: (.helm.skipCrds // false), refs: $refs}' >>"$tmp/jobs.jsonl" ||
    { echo "FAIL render $f is not readable YAML"; exit 1; }
done < <(find "$APPS_DIR" -type f \( -name '*.yaml' -o -name '*.yml' \) 2>/dev/null | sort)

[[ -s $tmp/jobs.jsonl ]] || echo "SKIP render no files"

n=0
while IFS= read -r job; do
  n=$((n + 1))
  j() { jq -r "$1" <<<"$job"; }
  app=$(j .app) chart=$(j .chart) rev=$(j .rev) repo=$(j .repo)
  if [[ ! $rev =~ $EXACT_VERSION ]]; then
    echo "FAIL render $app targetRevision '$rev' of $chart is not an exact version"
    fail=1
    continue
  fi
  if [[ ! $repo =~ ^https://[A-Za-z0-9._/-]+$ ]]; then
    echo "FAIL render $app chart repository '$repo' is not an https URL"
    fail=1
    continue
  fi
  args=(template "$(j .release)" "$chart" --repo "$repo" --version "$rev" --namespace "$(j .ns)" --kube-version "$KUBE_VERSION")
  [[ $(j .skipCrds) == true ]] || args+=(--include-crds)
  bad=""
  while IFS= read -r vf; do
    [[ -n $vf ]] || continue
    if [[ $vf =~ ^\$([A-Za-z0-9_-]+)/([A-Za-z0-9_./-]+)$ ]]; then
      ref=${BASH_REMATCH[1]} path=${BASH_REMATCH[2]}
      refrepo=$(jq -r --arg r "$ref" '.refs[$r] // ""' <<<"$job")
      if [[ -z $refrepo ]]; then bad="values file $vf names no source with ref $ref"
      elif [[ -z $SELF ]]; then bad="this repository is unknown (set GITHUB_REPOSITORY or an origin remote), values file $vf cannot be checked"
      elif [[ $(sed -E 's#^https://github\.com/##; s#\.git$##' <<<"$refrepo" | tr '[:upper:]' '[:lower:]') != "$SELF" ]]; then bad="values file $vf comes from a repository other than this one"
      elif [[ $path == *..* || ! -f $path ]]; then bad="values file $path not found in this repository"
      fi
      args+=(-f "$path")
    else
      bad="values file $vf is not of the form \$<ref>/<path>"
    fi
  done < <(jq -r '.files[]' <<<"$job")
  if [[ -n $bad ]]; then
    echo "FAIL render $app $bad"
    fail=1
    continue
  fi
  if [[ -n $(j .values) ]]; then
    j .values >"$tmp/$n-values.yaml"
    args+=(-f "$tmp/$n-values.yaml")
  fi
  if [[ $(j '.obj != null') == true ]]; then
    jq '.obj' <<<"$job" >"$tmp/$n-object.yaml"
    args+=(-f "$tmp/$n-object.yaml")
  fi
  while IFS= read -r p; do
    [[ -z $p ]] || args+=(--set "$p")
  done < <(jq -r '.params[]' <<<"$job")
  rendered=0
  for ((try = 1; ; try++)); do
    if helm "${args[@]}" >"$tmp/$n-render.yaml" 2>"$tmp/$n-helm.err"; then rendered=1; break; fi
    if ((try >= ATTEMPTS)) || ! grep -Eq "$TRANSIENT" "$tmp/$n-helm.err"; then break; fi
    delay=$((RETRY_DELAY * 2 ** (try - 1)))
    echo "RETRY render $app $chart@$rev attempt $try of $ATTEMPTS ($(lasterr "$tmp/$n-helm.err")), next in ${delay}s"
    sleep "$delay"
  done
  if [[ $rendered == 1 ]]; then
    { cat "$tmp/$n-render.yaml"; echo "---"; } >>"$out"
    echo "OK   render $app $chart@$rev"
  else
    echo "FAIL render $app helm template of $chart@$rev failed ($(lasterr "$tmp/$n-helm.err"))"
    fail=1
  fi
done <"$tmp/jobs.jsonl"
if [[ $fail == 0 ]]; then APPS_DIR="$APPS_DIR" "${CHECK_RULES:-ci/check-rules.sh}" "$out" || fail=1; fi
[[ $fail == 0 ]] || exit 1
