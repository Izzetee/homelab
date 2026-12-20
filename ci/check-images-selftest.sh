#!/usr/bin/env bash
# Offline self-test of ci/check-images.sh on the fixtures of ci/testdata/images/ with a stub `docker buildx`: image volume
# references are listed and checked like container images; a volume with an image source and no reference fails.
#   ci/check-images-selftest.sh     prints `ok ...` per case and `OK images-selftest cases=<n>`; exit 1 on any failure
# YQ=<command> runs a local yq instead of the pinned image.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
FX=ci/testdata/images
t=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/images-selftest.XXXXXX")
trap 'rm -rf "$t"' EXIT
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER

# stub docker: `buildx imagetools inspect --raw <ref>` answers for example.test/* (amd64 only for amd64only:*), everything
# else (the pinned yq image) goes to the real docker
cat >"$t/docker" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == buildx && ${2:-} == imagetools && ${3:-} == inspect && ${4:-} == --raw ]]; then
  case ${5:-} in
    example.test/amd64only:*) echo '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}}]}' ;;
    example.test/*) echo '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"},"digest":"x"},{"platform":{"os":"linux","architecture":"arm64"}}]}' ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exec "$REAL_DOCKER" "$@"
STUB
chmod +x "$t/docker"

b=$(printf '%064d' 0 | tr 0 b)
c=$(printf '%064d' 0 | tr 0 c)
fails=0 cases=0
check() { # check <label> <fixture> <rc> <expected output lines...>
  local label=$1 file=$2 want=$3 out rc=0 exp
  shift 3
  exp=$(printf '%s\n' "$@")
  out=$(PATH="$t:$PATH" ci/check-images.sh "$FX/$file" 2>&1) || rc=$?
  cases=$((cases + 1))
  if [[ $rc == "$want" && $out == "$exp" ]]; then
    echo "ok   $label"
  else
    fails=$((fails + 1))
    echo "FAIL $label: rc=$rc got: ${out//$'\n'/ ; }"
  fi
}

check "container and quoted volume reference" ok.yaml 0 "OK images n=2"
check "volume references: digest-only, one arch, tag-only" fail.yaml 1 \
  "FAIL image example.test/amd64only:1.0@sha256:$c arch arm64 missing" \
  "FAIL image example.test/vol:1.0 not digest-pinned" \
  "FAIL image example.test/vol@sha256:$b not digest-pinned"
check "volume image with reference null" null-ref.yaml 1 "FAIL image null not digest-pinned"
check "volume image without reference" missing-ref.yaml 1 "FAIL image null not digest-pinned"

[[ $fails == 0 ]] || exit 1
echo "OK images-selftest cases=$cases"
