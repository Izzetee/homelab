#!/usr/bin/env bash
# Offline self-test of ci/check-images.sh on the fixtures of ci/testdata/images/ with a stub `docker buildx`: image volume
# references are listed and checked like container images; a volume with an image source and no reference fails.
#   ci/check-images-selftest.sh     prints `ok ...` per case and `OK images-selftest cases=<n>`; exit 1 on any failure
# A read that recovers after two failures passes, one that never recovers fails after six reads; the RETRY and FAIL lines carry the first line of the read error, without a URL query string or log command marker.
# YQ=<command> runs a local yq instead of the pinned image.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
FX=ci/testdata/images
t=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/images-selftest.XXXXXX")
trap 'rm -rf "$t"' EXIT
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
export STUB_LOG="$t/log" IMAGES_RETRY_DELAY=0

# stub docker: `buildx imagetools inspect --raw <ref>` answers for example.test/* (amd64 only for amd64only:*), everything
# else (the pinned yq image) goes to the real docker; every --raw ref is logged to $STUB_LOG, example.test/flaky:* fails
# while the log holds at most 2 flaky lines, example.test/down:* and example.test/signed:* always fail; a failed read writes
# error lines to stderr (two for down: only the first may show up; the signed one carries a URL query string)
cat >"$t/docker" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == buildx && ${2:-} == imagetools && ${3:-} == inspect && ${4:-} == --raw ]]; then
  echo "${5:-}" >>"$STUB_LOG"
  if [[ ${5:-} == example.test/flaky:* ]] && (($(grep -c '^example.test/flaky:' "$STUB_LOG") <= 2)); then echo "ERROR: unexpected status 503" >&2; exit 1; fi
  case ${5:-} in
    example.test/down:*) printf 'ERROR: read timed out\nsecond error line\n' >&2; exit 1 ;;
    example.test/signed:*) echo 'ERROR: Head "https://registry.example.test/v2/signed/manifests/sha256:0000000000000000000000000000000000000000000000000000000000000000?sig=abc&exp=1": EOF' >&2; exit 1 ;;
    example.test/forged:*) echo 'ERROR: ::error::x ##[error]x EOF' >&2; exit 1 ;;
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
  : >"$t/log"
  [[ -f $FX/$file ]] && file=$FX/$file
  out=$(PATH="$t:$PATH" ci/check-images.sh "$file" 2>&1) || rc=$?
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

h=$(printf '%064d' 0 | tr 0 a)
d=example.test/down:1.0@sha256:$h
f=example.test/flaky:1.0@sha256:$h
sg=example.test/signed:1.0@sha256:$h
fg=example.test/forged:1.0@sha256:$h
check "a read that recovers after two failures" flaky.yaml 0 \
  "RETRY image $f platforms unreadable (ERROR: unexpected status 503), attempt 1 of 6, next in 0s" \
  "RETRY image $f platforms unreadable (ERROR: unexpected status 503), attempt 2 of 6, next in 0s" \
  "OK images n=1"
[[ $(wc -l <"$t/log" | tr -d ' ') == 3 ]] || { fails=$((fails + 1)); echo "FAIL flaky: $(wc -l <"$t/log") reads, want 3"; }
check "a read that never recovers fails after six reads, first error line only" down.yaml 1 \
  "RETRY image $d platforms unreadable (ERROR: read timed out), attempt 1 of 6, next in 0s" \
  "RETRY image $d platforms unreadable (ERROR: read timed out), attempt 2 of 6, next in 0s" \
  "RETRY image $d platforms unreadable (ERROR: read timed out), attempt 3 of 6, next in 0s" \
  "RETRY image $d platforms unreadable (ERROR: read timed out), attempt 4 of 6, next in 0s" \
  "RETRY image $d platforms unreadable (ERROR: read timed out), attempt 5 of 6, next in 0s" \
  "FAIL image $d platforms unreadable (ERROR: read timed out)"
[[ $(wc -l <"$t/log" | tr -d ' ') == 6 ]] || { fails=$((fails + 1)); echo "FAIL down: $(wc -l <"$t/log") reads, want 6"; }
r='(ERROR: Head "https://registry.example.test/v2/signed/manifests/sha256:*": EOF)'
check "the read error carries no URL query string and a short digest" signed.yaml 1 \
  "RETRY image $sg platforms unreadable $r, attempt 1 of 6, next in 0s" \
  "RETRY image $sg platforms unreadable $r, attempt 2 of 6, next in 0s" \
  "RETRY image $sg platforms unreadable $r, attempt 3 of 6, next in 0s" \
  "RETRY image $sg platforms unreadable $r, attempt 4 of 6, next in 0s" \
  "RETRY image $sg platforms unreadable $r, attempt 5 of 6, next in 0s" \
  "FAIL image $sg platforms unreadable $r"
fr='(ERROR: : :error: :x # #[error]x EOF)'
check "the read error cannot forge log commands" forged.yaml 1 \
  "RETRY image $fg platforms unreadable $fr, attempt 1 of 6, next in 0s" \
  "RETRY image $fg platforms unreadable $fr, attempt 2 of 6, next in 0s" \
  "RETRY image $fg platforms unreadable $fr, attempt 3 of 6, next in 0s" \
  "RETRY image $fg platforms unreadable $fr, attempt 4 of 6, next in 0s" \
  "RETRY image $fg platforms unreadable $fr, attempt 5 of 6, next in 0s" \
  "FAIL image $fg platforms unreadable $fr"

[[ $fails == 0 ]] || exit 1
echo "OK images-selftest cases=$cases"
