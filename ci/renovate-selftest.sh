#!/usr/bin/env bash
# Offline self-test of the custom managers of renovate.json: the pinned Renovate image (the pin of the `lint` job) runs
# --dry-run=extract --network none on a temp tree of fixtures (ci/testdata/renovate/) plus the real node-prep defaults, and the
# dependency list must equal the expected one exactly. The fixture git-collections.yml, copied to ansible/requirements.yml, holds git-sourced collections with and without a dot in the repository name and with and without .git. It also proves that the stock kubernetes manager reads image volume
# `reference:` lines (plugin-github and runtime appear only there) and that three malformed chart pins extract nothing.
#   ci/renovate-selftest.sh      prints `OK renovate-selftest deps=<n>` or `FAIL renovate-selftest` and the diff; exit 1 on failure
# CONTAINER=<command> picks the container tool (default docker).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
CONTAINER=${CONTAINER:-docker}
FX=ci/testdata/renovate

pin=$(grep -oE 'ghcr\.io/renovatebot/renovate:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' .github/workflows/ci.yml | head -n 1 || true)
[[ -n $pin ]] || { echo "FAIL renovate-selftest renovate pin not found in the workflow"; exit 1; }

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/renovate-selftest.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
tree=$tmp/tree out=$tmp/out
mkdir -p "$out" "$tree/apps/tools/dark-factory" "$tree/ansible/roles/node-prep/defaults"
cp renovate.json "$tree/"
cp "$FX/chart.txt" "$FX/rendered.yaml" "$tree/apps/tools/dark-factory/"
cp ansible/roles/node-prep/defaults/main.yml "$tree/ansible/roles/node-prep/defaults/"
cp "$FX/git-collections.yml" "$tree/ansible/requirements.yml"
for bad in comment extra hash65; do
  mkdir -p "$tree/apps/tools/bad-$bad"
  cp "$FX/bad-$bad.txt" "$tree/apps/tools/bad-$bad/chart.txt"
done

"$CONTAINER" run --rm --user "$(id -u):$(id -g)" --network none -v "$tree:/repo:ro" -v "$out:/out" -w /repo "$pin" \
  --platform=local --dry-run=extract --onboarding=false --require-config=optional \
  --base-dir=/out/dir --report-type=file --report-path=/out/report.json >"$tmp/renovate.log" 2>&1 ||
  { echo "FAIL renovate-selftest renovate run failed"; tail -n 5 "$tmp/renovate.log"; exit 1; }

# Kubernetes API version deps are left out; manager, file, dep, value, digest prefix; the gVisor value and digest are normalised only when both have the expected shape, so a bump never breaks the test and a missing or malformed one fails it
jq -r '.repositories.local.packageFiles | to_entries[] | .key as $m | .value[] | .packageFile as $f | .deps[] | select(.datasource != "kubernetes-api")
  | if .depName == "gvisor/gvisor" and (.currentValue // "" | test("^release-[0-9]{8}\\.[0-9]+$")) and (.currentDigest // "" | test("^[a-f0-9]{64}$")) then [$m, $f, .depName, "release-N", "hex"]
    else [$m, $f, .depName, .currentValue, (.currentDigest // "-")[0:15]] end | join(" ")' "$out/report.json" | sort >"$tmp/got.txt"

cat >"$tmp/want.txt" <<'WANT'
ansible-galaxy ansible/requirements.yml github.com/example-org/dotted.name v2.0.0 -
ansible-galaxy ansible/requirements.yml github.com/example-org/no.suffix 4.0.0 -
ansible-galaxy ansible/requirements.yml github.com/example-org/plain-name 1.0.0 -
ansible-galaxy ansible/requirements.yml github.com/example-org/two.dots_and_under 3.0.0 -
kubernetes apps/tools/dark-factory/rendered.yaml ghcr.io/prskr/dark-factory/control-plane 2026.12.2 sha256:796ed02d
kubernetes apps/tools/dark-factory/rendered.yaml ghcr.io/prskr/dark-factory/plugin-github 2026.12.2 sha256:e42b73ef
kubernetes apps/tools/dark-factory/rendered.yaml ghcr.io/prskr/dark-factory/runtime 2026.12.2 sha256:f05ad3a9
regex ansible/requirements.yml example-org/dotted.name v2.0.0 -
regex ansible/requirements.yml example-org/no.suffix 4.0.0 -
regex ansible/requirements.yml example-org/plain-name 1.0.0 -
regex ansible/requirements.yml example-org/two.dots_and_under 3.0.0 -
regex ansible/roles/node-prep/defaults/main.yml gvisor/gvisor release-N hex
regex apps/tools/dark-factory/chart.txt ghcr.io/prskr/dark-factory/charts/dark-factory 2026.12.2 sha256:37b546b3
WANT

if diff "$tmp/want.txt" "$tmp/got.txt" >"$tmp/diff.txt"; then
  echo "OK renovate-selftest deps=$(wc -l <"$tmp/got.txt" | tr -d ' ')"
else
  echo "FAIL renovate-selftest"
  cat "$tmp/diff.txt"
  exit 1
fi
