#!/usr/bin/env bash
# Image pinning and architecture check on rendered Kubernetes manifests (containers, init and ephemeral containers
# and image volumes, also in a CronJob template). An image must be <name>:<tag>@sha256:<64 hex>; without a kubernetes.io/arch
# nodeSelector the pod must run on both linux/amd64 and linux/arm64 images, with one the selected
# architecture must be in the image platforms.
#   ci/check-images.sh [file ...]         default: stdin (kustomize build ... | ci/check-images.sh)
# Prints `FAIL image <ref> <reason>` per finding and `OK images n=<count>`; exit 1 on any FAIL.
# Platforms come from `docker buildx imagetools inspect` (index, or the image config of a single manifest).
# A read that fails or comes back empty is retried with backoff, 6 attempts in all (5, 10, 20, 40, 80 s), each retry printed as
# RETRY image ...; a private image of the skip below is read once. The RETRY and the final FAIL line name the read error: the first
# line of the buildx error output, without URL query strings, a digest shortened to sha256:*, log command markers (## [ and two colons) broken up,
# printable characters only, at most 200 characters.
# IMAGES_RETRY_DELAY=<seconds> is the first backoff (default 5, doubled per retry; the self-test uses 0).
# YQ=<command> runs a local yq instead of the pinned image (tests, local use).
set -euo pipefail

YQ_IMAGE=docker.io/mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
yq_docs() { # one compact JSON document per line
  if [[ -n ${YQ:-} ]]; then
    # shellcheck disable=SC2086 # YQ is a command line on purpose
    $YQ -o=json -I=0 '.' -
  else
    docker run --rm -i "$YQ_IMAGE" -o=json -I=0 '.' -
  fi
}
ATTEMPTS=6
RETRY_DELAY=${IMAGES_RETRY_DELAY:-5}
[[ $RETRY_DELAY =~ ^(0|[1-9][0-9]{0,3})$ ]] || { echo "FAIL images IMAGES_RETRY_DELAY is not a number of seconds from 0 to 9999"; exit 2; }

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/images.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
if [[ $# -gt 0 ]]; then cat "$@" >"$tmp/in.yaml"; else cat >"$tmp/in.yaml"; fi

yq_docs <"$tmp/in.yaml" | jq -r '
  def pod: if .kind == "Pod" then .spec
    elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec
    elif (.kind | IN("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "ReplicationController")) then .spec.template.spec
    else empty end;
  select(type == "object") | pod | . as $p | ($p.nodeSelector["kubernetes.io/arch"] // "-") as $a
  | (if (($p.imagePullSecrets // []) | length) > 0 then "pull" else "-" end) as $s
  | ((($p.containers // []) + ($p.initContainers // []) + ($p.ephemeralContainers // []) | map(.image))
     + (($p.volumes // []) | map(select(has("image")) | .image.reference)))[] | "\(.)\t\($a)\t\($s)"' |
  sort -u >"$tmp/images.tsv"

if [[ ! -s $tmp/images.tsv ]]; then
  echo "SKIP images no files"
  exit 0
fi

platforms() { # platforms <ref>: linux architectures, one per line; non-zero when unreadable; buildx errors go to $tmp/err
  local raw
  raw=$(docker buildx imagetools inspect --raw "$1" 2>"$tmp/err") || return 1
  if jq -e 'has("manifests")' >/dev/null 2>&1 <<<"$raw"; then
    jq -r '.manifests[].platform | select(. != null and .os == "linux") | .architecture' <<<"$raw" | sort -u
  else
    docker buildx imagetools inspect --format '{{json .Image}}' "$1" 2>"$tmp/err" |
      jq -r 'if has("architecture") then (select(.os == "linux") | .architecture) else (to_entries[] | .value | select(.os == "linux") | .architecture) end' | sort -u
  fi
}

reason() { # " (<first line of the last read error>)", sanitized (see the header); empty when there was no error output
  local l
  l=$(sed -n '/./{p;q;}' "$tmp/err" | sed -E 's/\?[^" ]*//g; s/sha256:[0-9a-f]{64}/sha256:*/g' | tr -cd '[:print:]' | cut -c1-200)
  while [[ $l == *'::'* || $l == *'##['* ]]; do l=${l//::/: :} l=${l//'##['/'# #['}; done # until no log command marker is left
  l=${l:0:200}
  [[ -z $l ]] || printf ' (%s)' "$l"
}

read_platforms() { # read_platforms <ref> <attempts>: sets pl and why, retried with backoff; non-zero when unreadable
  local try delay
  for ((try = 1; ; try++)); do
    : >"$tmp/err"
    pl=$(platforms "$1") && [[ -n $pl ]] && return 0
    why=$(reason)
    ((try < $2)) || return 1
    delay=$((RETRY_DELAY * 2 ** (try - 1)))
    echo "RETRY image $1 platforms unreadable$why, attempt $try of $2, next in ${delay}s"
    sleep "$delay"
  done
}

fail=0 n=0
while IFS=$'\t' read -r ref sel pull; do
  n=$((n + 1))
  if [[ ! $ref =~ ^[^[:space:]@]+:[A-Za-z0-9_][A-Za-z0-9._-]*@sha256:[0-9a-f]{64}$ ]]; then
    echo "FAIL image $ref not digest-pinned"
    fail=1
    continue
  fi
  private=0
  [[ $ref == ghcr.io/izzetee/lawnews/* && $sel != - && $pull == pull ]] && private=1
  if ! read_platforms "$ref" $((private ? 1 : ATTEMPTS)); then
    if ((private)); then
      echo "SKIP image $ref private"
      continue
    fi
    echo "FAIL image $ref platforms unreadable$why"
    fail=1
    continue
  fi
  need=$sel
  [[ $need != - ]] || need="amd64 arm64"
  for a in $need; do
    if ! grep -qx "$a" <<<"$pl"; then
      echo "FAIL image $ref arch $a missing"
      fail=1
    fi
  done
done <"$tmp/images.tsv"
[[ $fail == 0 ]] || exit 1
echo "OK images n=$n"
