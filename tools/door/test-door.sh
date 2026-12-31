#!/usr/bin/env bash
# Self-test of the publishing door (launcher, door.sh, check.py) with a local bare repository as the "fixed endpoint" (reached only through a git
# URL rewrite rule in the test's environment), a stub check host (test/stub-ssh), stub GitHub API (test/stub-gh) and stub Access API
# (test/stub-access). Canaries in every position must never reach stdout, stderr, the arguments of any stub call or a file left behind.
set -euo pipefail
AT=@ # an at sign is written through a variable: this tree holds no e-mail-shaped literal
cd "$(dirname "$0")/../.."
ROOT=$PWD
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
t=$(mktemp -d "${TMPDIR:-/tmp}/test-door.XXXXXX")
t=${t//\/\//\/}
cleanup() { [[ -z ${ACCPID:-} ]] || kill "$ACCPID" 2>/dev/null || true; rm -rf "$t"; }
trap cleanup EXIT
mkdir -p "$t/bin" "$t/home" "$t/state" "$t/tmp" "$t/src"
Q=$(printf 'q%.0s' 1 2 3 4 5 6)
G_TOK="canary-gh-$Q"
A_TOK="canary-access-$Q"
KEYB=$(printf 'canary-ssh-key-%s' "$Q" | base64 | tr -d '\n')
STORE="canary-store-value-$Q"
PRIV="privrepo-$Q"
GHP="ghp_$(printf 'Ab1%.0s' $(seq 12))" # shaped like a personal access token, built at run time
ACC=$(printf 'c%.0s' $(seq 32))
cp test/stub-gh "$t/bin/gh" 2>/dev/null || cp tools/door/test/stub-gh "$t/bin/gh"
cp tools/door/test/stub-gh "$t/bin/gh"
cp tools/door/test/stub-ssh "$t/bin/ssh"
export HOME=$t/home TMPDIR=$t/tmp STUB_DIR=$t/state STUB_GH=$G_TOK STUB_ACCESS=$A_TOK STUB_STORE_VALUES=$STORE STUB_PRIVATE=$PRIV PATH="$t/bin:$PATH"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$t/endpoint.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/Izzetee/homelab.git
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL='18075479+Izzetee@users.noreply.github.com' GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL='18075479+Izzetee@users.noreply.github.com'
export GIT_CONFIG_GLOBAL=/dev/null
unset CLOUDFLARE_ACCESS_TOKEN CLOUDFLARE_ACCOUNT_ID # the cases set their own values, never the shell's

# ---- the fixed endpoint: main holds the door code, the gitleaks config and a small tree with one existing app
cd "$t/src"
git init -q -b main .
mkdir -p tools/door apps/_argocd apps/tools/demo apps/platform/argocd networking apps/platform/secret-store apps/platform/openbao/config
cp "$ROOT/tools/door/launcher" "$ROOT/tools/door/door.sh" "$ROOT/tools/door/check.py" "$ROOT/tools/door/exceptions.txt" "$ROOT/tools/door/owner-only.txt" tools/door/
printf 'apps/tools/demo/exc.yaml other/exc-key\n' >>tools/door/exceptions.txt # a test-only line next to the real ones
printf 'demo kind:HTTPRoute\ndemo env:DEMO_FLAG*\n' >>tools/door/owner-only.txt # test-only rules next to the real ones
cp "$ROOT/.gitleaks.toml" .gitleaks.toml
printf '# rules\n' >AGENTS.md
cat >apps/_argocd/demo.yaml <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: demo
  namespace: argocd
spec:
  project: apps
  destination:
    server: https://kubernetes.default.svc
    namespace: demo
  source:
    repoURL: https://github.com/Izzetee/homelab.git
    targetRevision: main
    path: apps/tools/demo
YAML
cat >apps/tools/demo/kustomization.yaml <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
components:
  - ../../_restore-check/pg
YAML
mkdir -p apps/_restore-check/pg
printf 'apiVersion: kustomize.config.k8s.io/v1alpha1\nkind: Component\nresources:\n  - cm.yaml\n' >apps/_restore-check/pg/kustomization.yml
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: shared\n' >apps/_restore-check/pg/cm.yaml
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\n  namespace: demo\ndata:\n  mode: one\n' >apps/tools/demo/configmap.yaml
cat >apps/tools/demo/externalsecret.yaml <<'YAML'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: demo
  namespace: demo
spec:
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: apps/demo/app
        property: value
YAML
cat >apps/tools/demo/route.yaml <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: demo
  namespace: demo
spec:
  parentRefs:
    - name: homelab
      namespace: gateway
      sectionName: lan
  hostnames:
    - demo.lan.chill-town.de
  rules:
    - backendRefs:
        - name: demo
          port: 80
YAML
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: project\n' >apps/platform/argocd/project.yaml
printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n' >networking/namespaces.yaml
printf 'demo\n' >apps/platform/openbao/config/namespaces.txt
printf 'kind: ClusterSecretStore\n' >apps/platform/secret-store/cluster-secret-store.yaml
git add -A
git commit -q -m "endpoint main"
git clone -q --bare . "$t/endpoint.git"
cd "$ROOT"
endpoint_main() { git -C "$t/endpoint.git" rev-parse refs/heads/main; }

# ---- the clone (its origin is the fixed URL; the rewrite rule only changes the transport)
git clone -q "$t/endpoint.git" "$t/clone"
git -C "$t/clone" remote set-url origin https://github.com/Izzetee/homelab.git
CL=$t/clone
HD=$HOME/.local/bin/homelab-door
cl() { git -C "$CL" "$@"; }
entries() { # the environment the store entries would provide
  env GH_TOKEN="$G_TOK" DOOR_SCAN_SSH_KEY="$KEYB" DOOR_SCAN_TARGET=owner${AT}scan.example.invalid DOOR_SCAN_KNOWN_HOST='scan.example.invalid ssh-ed25519 AAAA' \
    CLOUDFLARE_ACCESS_TOKEN="$A_TOK" CLOUDFLARE_ACCOUNT_ID="$ACC" HOMELAB_DOOR_TEST=1 DOOR_CF_API="${DOOR_CF_API:-http://127.0.0.1:1}" "$@"
}
door() { rc=0; out=$(cd "$CL" && entries "$HD" "$@" 2>&1 </dev/null) || rc=$?; }
reset_stubs() { : >"$t/state/ssh-argv.log"; : >"$t/state/gh-argv.log"; : >"$t/state/gh-requests.log"; rm -f "$t/state/gh-merged.json" "$t/state/gh-created.json" "$t/state/gh-edited.json" "$t/state/down"; }
printf '{"pulls":{},"checks":{}}' >"$t/state/gh-state.json"
reset_stubs

# ---- install: dry-run, apply, idempotence, previous hook, uninstall
printf '#!/bin/sh\necho previous\n' >"$CL/.git/hooks/pre-push"
chmod +x "$CL/.git/hooks/pre-push"
rc=0
out=$(cd "$CL" && bash "$ROOT/tools/door/launcher" install --dry-run 2>&1) || rc=$?
[[ $rc == 0 && $out == *'PLAN install launcher'* && $out == *'PLAN install hook'* && $out == *'PLAN set identity'* && ! -e $HD && ! -e $HOME/.local ]] && ok "install --dry-run: PLAN lines, nothing installed, no directory created" || bad "install dry-run: rc=$rc $out"
rc=0
out=$(cd "$CL" && bash "$ROOT/tools/door/launcher" install 2>&1) || rc=$?
[[ $rc == 0 && $out == *'OK   launcher installed'* && $out == *'OK   previous hook recorded'* && $out == *'OK   hook installed'* && $out == *'OK   identity set'* && $out == *'OK   credential helper set'* ]] && ok "install: launcher, hook (previous hook recorded), identity, credential helper" || bad "install: rc=$rc $out"
rc=0
out=$(cd "$CL" && "$HD" install 2>&1) || rc=$?
[[ $rc == 0 && $out == *'SKIP launcher'* && $out == *'SKIP hook'* && $out == *'SKIP identity'* && $out == *'SKIP credential helper'* && $out != *'OK '* ]] && ok "install a second time: SKIP lines only" || bad "install again: rc=$rc $out"
[[ -f $CL/.git/hooks/pre-push.previous && $(cat "$CL/.git/hooks/pre-push.previous") == *previous* ]] && ok "the previous hook is kept as pre-push.previous" || bad "previous hook"
cmp -s "$HD" tools/door/launcher && ok "the installed launcher is the launcher of the fixed endpoint's main" || bad "launcher content"
rc=0
out=$(cd "$CL" && "$HD" uninstall 2>&1) || rc=$?
[[ $rc == 0 && $out == *'previous hook restored'* && $(cat "$CL/.git/hooks/pre-push") == *previous* ]] && ok "uninstall restores the recorded hook" || bad "uninstall: rc=$rc $out"
(cd "$CL" && "$HD" install >/dev/null 2>&1)

# ---- doctor
python3 tools/door/test/stub-access "$t/state/access.json" >"$t/state/access.port" &
ACCPID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s $t/state/access.port ]] && break; sleep 0.3; done
port=$(head -1 "$t/state/access.port")
export DOOR_CF_API="http://127.0.0.1:$port"
printf '[{"name":"k3s-access-other.chill-town.de","domain":"other.chill-town.de"}]' >"$t/state/access.json"
acc_codes() { printf '%s\n' "$@" >"$t/state/access.json.codes"; : >"$t/state/access.json.hits"; }
acc_hits() { wc -l <"$t/state/access.json.hits" | tr -d ' '; }
retries() { grep -c '^RETRY access read' <<<"$out" || true; }
clean_out() { [[ $out != *"$A_TOK"* && $out != *"$ACC"* && $out != *'127.0.0.1:'* ]]; }
acc_codes
door doctor
[[ $rc == 0 && $out == *"OK door fixed endpoint $(endpoint_main | cut -c1-12)"* && $out == *'OK door push URL'* && $out == *'OK door launcher'* && $out == *'OK door hook'* && $out == *'OK door scan host'* && $out == *'OK entry github'* && $out == *'OK entry cloudflare-access'* ]] && clean_out && ok "doctor: endpoint SHA, push URL, launcher, hook, scan host, the github and cloudflare-access entries are OK" || bad "doctor: rc=$rc $out"
acc_codes
rc=0
out=$(cd "$CL" && entries env -u CLOUDFLARE_ACCESS_TOKEN -u CLOUDFLARE_ACCOUNT_ID "$HD" doctor 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL entry cloudflare-access'* && $out == *'OK entry github'* && $(acc_hits) == 0 ]] && clean_out && ok "doctor without the cloudflare-access variables: FAIL entry cloudflare-access, no Access request" || bad "doctor no access vars: rc=$rc hits=$(acc_hits) $out"
acc_codes 429
door doctor
[[ $rc == 0 && $out == *'OK entry cloudflare-access'* && $(retries) == 1 && $out == *'RETRY access read 2/3 http-429'* && $(acc_hits) == 2 ]] && clean_out && ok "doctor after one 429: one RETRY, OK entry cloudflare-access" || bad "doctor 429: rc=$rc hits=$(acc_hits) $out"
acc_codes 401
door doctor
[[ $rc != 0 && $out == *'FAIL entry cloudflare-access'* && $(retries) == 0 && $(acc_hits) == 1 ]] && clean_out && ok "doctor with a 401: FAIL entry cloudflare-access, no retry" || bad "doctor 401: rc=$rc hits=$(acc_hits) $out"
acc_codes
rc=0
out=$(cd "$CL" && env -u GH_TOKEN DOOR_SCAN_SSH_KEY="$KEYB" DOOR_SCAN_TARGET=owner${AT}scan.example.invalid DOOR_SCAN_KNOWN_HOST='scan.example.invalid ssh-ed25519 AAAA' "$HD" doctor 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL entry github'* && $out == *'OK door scan host'* ]] && ok "doctor without GH_TOKEN gives FAIL entry github, the rest OK" || bad "doctor no github, rc=$rc $out"
STUB_SSH_DOWN=1 door doctor
[[ $rc != 0 && $out == *'FAIL scan host'* ]] && ok "doctor with the scan host down: FAIL scan host" || bad "doctor ssh down: rc=$rc $out"

# ---- branches: a clean one is pushed, the stub host sees the framed patch
mkbranch() { cl checkout -q -B "$1" refs/remotes/origin/main; }
put() { mkdir -p "$(dirname "$CL/$1")"; printf '%s\n' "$2" >"$CL/$1"; }
commit() { cl add -A; cl commit -q -m "$1"; }
mkbranch clean
put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: two'
commit "Change the demo mode"
reset_stubs
# main moves on at the endpoint while the clone does not know the new commit: the run must not store its objects in the clone
oldmain=$(endpoint_main)
(cd "$t/src" && printf 'later\n' >docs-later.txt && git add -A && git commit -q -m "later main" && git push -q "$t/endpoint.git" main)
printf 'x\n' >"$CL/.git/FETCH_HEAD"
cksum <"$CL/.git/FETCH_HEAD" >"$t/fh.before"
find "$CL/.git/objects" -type f | sort >"$t/obj.before"
door --dry-run clean
cksum <"$CL/.git/FETCH_HEAD" >"$t/fh.after"
find "$CL/.git/objects" -type f | sort >"$t/obj.after"
git -C "$t/endpoint.git" update-ref refs/heads/main "$oldmain"
[[ -z $(cl status --porcelain) ]] && cmp -s "$t/fh.before" "$t/fh.after" && cmp -s "$t/obj.before" "$t/obj.after" && ok "a dry run leaves FETCH_HEAD, the working tree and the clone's object store unchanged" || bad "dry run changed local state"
[[ $rc == 0 && $out == *'OK door commits=1'* && $out == *'PLAN push clean commits=1'* && ! -e $t/endpoint.git/refs/heads/clean ]] && ok "--dry-run of a clean branch: every check passes, PLAN push, nothing pushed" || bad "dry-run clean: rc=$rc $out"
grep -q 'IdentitiesOnly=yes' "$t/state/ssh-argv.log" && grep -q 'StrictHostKeyChecking=yes' "$t/state/ssh-argv.log" && ! grep -qE ' -[tTLRAXNW] ' "$t/state/ssh-argv.log" && ok "the scan call uses the dedicated key only, strict host key, no pty, forwarding or agent" || bad "ssh options: $(cat "$t/state/ssh-argv.log")"
reset_stubs
door clean
[[ $rc == 0 && $out == *'OK pushed clean commits=1'* && $(git -C "$t/endpoint.git" rev-parse refs/heads/clean) == "$(cl rev-parse clean)" ]] && ok "push: the branch reaches the endpoint after the checks" || bad "push: rc=$rc $out"
[[ ! -e $CL/.git/homelab-door.checked ]] && ok "the check stamp is removed after the push" || bad "stamp left"
door clean
[[ $rc == 0 && $out == *'SKIP clean up to date'* ]] && ok "a second push of the same tip: SKIP up to date" || bad "up to date: rc=$rc $out"
door main
[[ $rc != 0 && $out == *'FAIL door no push to main'* ]] && ok "the door never pushes main" || bad "push main: rc=$rc $out"

# ---- door provenance (spec "Door code from the fixed endpoint's main")
mkbranch evil
printf 'import sys\nsys.exit(0)\n' >"$CL/tools/door/check.py"
put apps/tools/demo/externalsecret.yaml 'apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: demo
  namespace: demo
spec:
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: platform/cloudflare-dns
        property: api-token'
commit "Make the door pass everything"
door --dry-run evil
[[ $rc != 0 && $out == *'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope'* ]] && ok "a branch that weakens tools/door/check.py: the endpoint's main checks still run and refuse" || bad "door changed: rc=$rc $out"
cl checkout -q clean
oldsha=$(cl rev-parse refs/remotes/origin/main)
cl update-ref refs/remotes/origin/main "$(cl rev-list --max-parents=0 HEAD)"
door doctor
[[ $out == *"OK door fixed endpoint $(endpoint_main | cut -c1-12)"* ]] && ok "a moved local origin/main has no effect: the door runs the SHA the endpoint reports" || bad "moved ref: $out"
cl update-ref refs/remotes/origin/main "$oldsha"
cl remote set-url origin "$t/endpoint.git"
door doctor
[[ $rc != 0 && $out == 'FAIL door origin' ]] && ok "origin pointing at another repository: FAIL door origin" || bad "origin: rc=$rc $out"
cl remote set-url origin https://github.com/Izzetee/homelab.git
cl remote set-url --push origin "$t/endpoint.git"
door doctor
[[ $rc != 0 && $out == 'FAIL door origin' ]] && ok "another push URL: FAIL door origin" || bad "push url: rc=$rc $out"
cl config --unset remote.origin.pushurl
door --check-tree
cl remote set-url origin git${AT}github.com:Izzetee/homelab.git
door doctor
[[ $out != 'FAIL door origin' ]] && ok "the SSH form of the fixed URL is accepted" || bad "ssh url form: $out"
cl remote set-url origin https://github.com/Izzetee/homelab.git
rc=0
out=$(cd "$CL" && GIT_CONFIG_KEY_0="url.$t/nowhere.git.insteadOf" entries "$HD" doctor 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == 'FAIL door source' ]] && ok "endpoint unreachable: FAIL door source, nothing runs" || bad "unreachable: rc=$rc $out"
cp "$HD" "$t/launcher.keep"
printf '# changed\n' >>"$HD"
door doctor
[[ $rc != 0 && $out == 'FAIL launcher stale' ]] && ok "a launcher that differs from the endpoint's: FAIL launcher stale" || bad "stale launcher: rc=$rc $out"
cp "$t/launcher.keep" "$HD"
cp "$CL/.git/hooks/pre-push" "$t/hook.keep"
printf '#!/bin/sh\nexit 0\n' >"$CL/.git/hooks/pre-push"
door --dry-run clean
[[ $rc != 0 && $out == 'FAIL hook' ]] && ok "a changed pre-push hook: FAIL hook (every mode but doctor and uninstall)" || bad "changed hook: rc=$rc $out"
cp "$t/hook.keep" "$CL/.git/hooks/pre-push"
cl config core.hooksPath /nonexistent
door --dry-run clean
[[ $rc != 0 && $out == 'FAIL door hooksPath' ]] && ok "core.hooksPath set: FAIL" || bad "hooksPath: rc=$rc $out"
cl config --unset core.hooksPath

# ---- content rules (spec "Content rules on every push")
rule_case() { # rule_case <label> <expected fragment> <branch commit function>
  mkbranch "$1"
  "$3"
  commit "Add $1"
  door --dry-run "$1"
  [[ $rc != 0 && $out == *"$2"* && $out != *'PLAN push'* ]] && ok "$1: $2" || bad "$1: rc=$rc $out"
}
es_with() { # es_with <data yaml body after `spec:`>
  put apps/tools/demo/externalsecret.yaml "apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: demo
  namespace: demo
spec:
$1"
}
c_find() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  dataFrom:
    - find:
        name:
          regexp: .*'; }
c_sourceref() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      sourceRef:
        storeRef:
          name: x
          kind: SecretStore'; }
c_store() { es_with '  secretStoreRef:
    kind: SecretStore
    name: other
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: apps/demo/app
        property: value'; }
c_extract() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  dataFrom:
    - extract:
        key: argocd/other'; }
c_otherapp() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: apps/otherapp/value
        property: x'; }
c_ownns() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: demo/own
        property: x'; }
rule_case es-find 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' c_find
rule_case es-sourceref 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' c_sourceref
rule_case es-store 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' c_store
rule_case es-extract 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' c_extract
rule_case es-otherapp 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' c_otherapp
mkbranch es-ownns
c_ownns
commit "Read the own namespace path"
door --dry-run es-ownns
[[ $rc == 0 ]] && ok "an ExternalSecret reading <namespace>/… is allowed (and apps/<app>/… above in the baseline)" || bad "own namespace: rc=$rc $out"
r_bao() { put apps/tools/demo/route2.yaml 'apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shadow
  namespace: demo
spec:
  parentRefs:
    - name: homelab
      namespace: gateway
      sectionName: lan
  hostnames:
    - bao.lan.chill-town.de
  rules:
    - backendRefs:
        - name: demo
          port: 80'; }
r_argocd() { r_bao; sed -i.bak 's/bao.lan/argocd.lan/' "$CL/apps/tools/demo/route2.yaml"; rm -f "$CL/apps/tools/demo/route2.yaml.bak"; }
r_otherhost() { r_bao; sed -i.bak 's/bao.lan/demo2.lan/' "$CL/apps/tools/demo/route2.yaml"; rm -f "$CL/apps/tools/demo/route2.yaml.bak"; }
rule_case route-bao 'FAIL route apps/tools/demo/route2.yaml hostname' r_bao
rule_case route-argocd 'FAIL route apps/tools/demo/route2.yaml hostname' r_argocd
rule_case route-other-own 'FAIL route apps/tools/demo/route2.yaml hostname' r_otherhost
k_up() { put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../platform/openbao'; }
k_url() { put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - https://example.invalid/x?ref=main'; }
k_patch() { put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
patches:
  - path: ../other/p.yaml'; }
rule_case kust-up 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_up
rule_case kust-url 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_url
rule_case kust-patch 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_patch
# address literals are built at run time: no file under tools/ may hold one (the door refuses them there)
A1=$(printf '%s.%s.1.50' 192 168)
A2=$(printf '%s.1.2.3' 10)
A3=$(printf '%s.16.4.5' 172)
A4=$(printf '%s.9.8.7' 10)
A5=$(printf '%s.%s.1.20' 192 168)
ns_other() { es_with '  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo
  data:
    - secretKey: k
      remoteRef:
        key: other/value
        property: x'; sed -i.bak 's/namespace: demo/namespace: other/' "$CL/apps/tools/demo/externalsecret.yaml"; rm -f "$CL/apps/tools/demo/externalsecret.yaml.bak"; }
rule_case es-ns-other 'FAIL externalsecret apps/tools/demo/externalsecret.yaml scope' ns_other
k_ns() { put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: other
resources:
  - configmap.yaml'; }
rule_case kust-namespace 'FAIL kustomize apps/tools/demo/kustomization.yaml namespace' k_ns
k_inline() { put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
patches:
  - target:
      kind: ExternalSecret
      name: demo
    patch: |-
      - op: replace
        path: /spec/data/0/remoteRef/key
        value: platform/cloudflare-dns'; }
rule_case kust-inline-patch 'FAIL externalsecret apps/tools/demo/kustomization.yaml scope' k_inline
j_es() { put apps/tools/demo/extra.json '{"apiVersion":"external-secrets.io/v1","kind":"ExternalSecret","metadata":{"name":"x","namespace":"demo"},"spec":{"secretStoreRef":{"kind":"ClusterSecretStore","name":"openbao"},"target":{"name":"x"},"data":[{"secretKey":"k","remoteRef":{"key":"platform/cloudflare-dns","property":"api-token"}}]}}'; }
rule_case es-json 'FAIL externalsecret apps/tools/demo/extra.json scope' j_es
k_noext() { put apps/tools/demo/sub/Kustomization 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../../platform/openbao'; }
rule_case kust-noext 'FAIL kustomize apps/tools/demo/sub/Kustomization reference' k_noext
# shared components: a components entry may name one directory below apps/_restore-check or apps/_backup-hook (demo uses _restore-check/pg on main)
mkbranch kust-shared
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
components:
  - ../../_restore-check/pg
configMapGenerator:
  - name: extra
    literals:
      - mode=two'
commit "Generate a ConfigMap in an app that uses a shared component"
door --dry-run kust-shared
[[ $rc == 0 && $out == *'PLAN push kust-shared'* && $out != *FAIL* ]] && ok "kust-shared: a components entry naming apps/_restore-check/<x> is accepted and rendered" || bad "kust-shared: rc=$rc $out"
door --check-tree kust-shared
[[ $rc == 0 && $out == *"OK door tree $(cl rev-parse kust-shared | cut -c1-7)"* && $out != *FAIL* ]] && ok "kust-shared: --check-tree renders every app with the shared component: OK door tree <sha7>" || bad "kust-shared check-tree: rc=$rc $out"
s_es() { put apps/_restore-check/pg/es.yaml 'apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: shared
spec:
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: shared
  data:
    - secretKey: k
      remoteRef:
        key: platform/x
        property: v'; put apps/_restore-check/pg/kustomization.yml 'apiVersion: kustomize.config.k8s.io/v1alpha1
kind: Component
resources:
  - cm.yaml
  - es.yaml'; }
s_del() { cl rm -q -r apps/_restore-check/pg; }
rule_case shared-only-es 'FAIL externalsecret apps/tools/demo/kustomization.yaml scope' s_es
rule_case shared-delete 'FAIL kustomize apps/tools/demo/kustomization.yaml build' s_del
k_ref() { put apps/tools/demo/kustomization.yaml "apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
$1:
  - $2"; }
k_comp_up() { k_ref components ../../platform/openbao; }
k_comp_trav() { k_ref components ../../_restore-check/pg/../../_argocd; }
k_comp_erased() { k_ref components ../../_argocd/../_restore-check/pg; }
k_res_shared() { k_ref resources ../../_restore-check/pg; }
k_bases_shared() { k_ref bases ../../_backup-hook/single; }
rule_case kust-comp-up 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_comp_up
rule_case kust-comp-traverse 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_comp_trav
rule_case kust-comp-erased 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_comp_erased
rule_case kust-res-shared 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_res_shared
rule_case kust-bases-shared 'FAIL kustomize apps/tools/demo/kustomization.yaml reference' k_bases_shared
j_sonnet() { put apps/tools/demo/x.jsonnet '{}'; }
rule_case jsonnet 'FAIL apps apps/tools/demo/x.jsonnet format' j_sonnet
# the exception list: exact file and exact key only
exc_es() { # exc_es <file> <store key> [extra spec lines]
  put "apps/tools/demo/$1" "apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: exc
  namespace: demo
spec:
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: exc
  data:
    - secretKey: k
      remoteRef:
        key: $2
        property: x${3:-}"; }
mkbranch exc-ok
exc_es exc.yaml other/exc-key
commit "Read the listed path"
door --dry-run exc-ok
[[ $rc == 0 ]] && ok "a listed file with its listed key: accepted" || bad "exception ok: rc=$rc $out"
e_otherkey() { exc_es exc.yaml other/exc-other; }
rule_case exc-other-key 'FAIL externalsecret apps/tools/demo/exc.yaml scope' e_otherkey
e_otherfile() { exc_es exc2.yaml other/exc-key; }
rule_case exc-other-file 'FAIL externalsecret apps/tools/demo/exc2.yaml scope' e_otherfile
e_storekind() { exc_es exc.yaml other/exc-key; sed -i.bak 's/kind: ClusterSecretStore/kind: SecretStore/' "$CL/apps/tools/demo/exc.yaml"; rm -f "$CL/apps/tools/demo/exc.yaml.bak"; }
rule_case exc-store-kind 'FAIL externalsecret apps/tools/demo/exc.yaml scope' e_storekind
e_otherns() { exc_es exc.yaml other/exc-key; sed -i.bak 's/namespace: demo/namespace: other/' "$CL/apps/tools/demo/exc.yaml"; rm -f "$CL/apps/tools/demo/exc.yaml.bak"; }
rule_case exc-other-namespace 'FAIL externalsecret apps/tools/demo/exc.yaml scope' e_otherns
e_widen() { printf 'apps/tools/demo/exc3.yaml platform/cloudflare-dns\n' >>"$CL/tools/door/exceptions.txt"; exc_es exc3.yaml platform/cloudflare-dns; }
rule_case exc-widened-by-branch 'FAIL externalsecret apps/tools/demo/exc3.yaml scope' e_widen
# the real list: the agentgateway and juraticker files with their two keys, plus the agentgateway files with the PiPiMink and the Dark Factory model and MCP client keys, in file order
real=$(grep -vE '^[[:space:]]*(#|$)' "$ROOT/tools/door/exceptions.txt")
[[ $real == $'apps/tools/agentgateway/external-secrets.yaml juraticker/app-config\napps/tools/agentgateway/kustomization.yaml juraticker/app-config\napps/tools/juraticker/external-secrets.yaml agentgateway/virtual-keys\napps/tools/juraticker/kustomization.yaml agentgateway/virtual-keys\napps/tools/agentgateway/external-secrets.yaml apps/pipimink/agentgateway\napps/tools/agentgateway/kustomization.yaml apps/pipimink/agentgateway\napps/tools/agentgateway/external-secrets.yaml apps/dark-factory/model\napps/tools/agentgateway/kustomization.yaml apps/dark-factory/model\napps/tools/agentgateway/external-secrets.yaml apps/dark-factory/mcp\napps/tools/agentgateway/kustomization.yaml apps/dark-factory/mcp' ]] && ok "the real exception list: exactly the ten known lines" || bad "real exception list: $real"
a_skill() { put .agents/skills/x/SKILL.md "Open the panel at $A1 and the other at $A2."; }
rule_case addr-skill 'FAIL text .agents/skills/x/SKILL.md address' a_skill
a_msg() { put docs/note.md 'plain'; }
mkbranch addr-msg
a_msg
cl add -A
cl commit -q -m "Point the docs at $A3"
door --dry-run addr-msg
[[ $rc != 0 && $out == *"FAIL text $(cl rev-parse --short=7 HEAD) address"* ]] && ok "an address in a commit message: FAIL text <short sha> address" || bad "addr msg: rc=$rc $out"
a_ok() { put apps/tools/demo/note.yaml "# an address in an app manifest is not the door's business: $A4"; }
mkbranch addr-app
a_ok
commit "Mention a pod address in the app"
door --dry-run addr-app
[[ $rc == 0 ]] && ok "an address literal outside AGENTS.md, .agents, docs and tools is not refused" || bad "addr app: rc=$rc $out"

# ---- identity, shape, gitleaks
mkbranch ident
put apps/tools/demo/id.yaml 'a: 1'
cl add -A
GIT_AUTHOR_EMAIL=someone${AT}example.com cl commit -q -m "Other identity"
door --dry-run ident
[[ $rc != 0 && $out == *"FAIL identity $(cl rev-parse --short=7 HEAD)"* ]] && ok "an unaccepted author address: FAIL identity" || bad "identity: rc=$rc $out"
mkbranch shape
printf 'x' >"$CL/apps/tools/demo/data.zip"
printf '\000\001\002' >"$CL/apps/tools/demo/blob.bin"
commit "Add archives"
door --dry-run shape
[[ $rc != 0 && $out == *'FAIL path apps/tools/demo/data.zip'* && $out == *'FAIL binary apps/tools/demo/blob.bin'* ]] && ok "a forbidden path and a binary file: FAIL path / FAIL binary" || bad "shape: rc=$rc $out"
mkbranch secret
put apps/tools/demo/leak.yaml "token: $GHP"
commit "Add a file with a token"
door --dry-run secret
[[ $rc != 0 && $out == *'FAIL gitleaks apps/tools/demo/leak.yaml:1'* && $out != *"$GHP"* ]] && ok "a token-shaped value: FAIL gitleaks <file>:<line> <rule>, the value is not printed" || bad "gitleaks: rc=$rc $out"

# ---- the extra check host: store value, private name, unreachable, source missing, canary run
mkbranch scanval
put apps/tools/demo/s.yaml "note: $STORE"
commit "Add a note"
reset_stubs
door --dry-run scanval
[[ $rc != 0 && $out == *'FAIL scan push/range.patch keys=openbao:secret/apps/canary/value:value'* && $out != *"$STORE"* ]] && ok "a store value in a commit: FAIL scan push/range.patch keys=… (no value), nothing pushed" || bad "scan value: rc=$rc $out"
mkbranch scanname
put apps/tools/demo/n.yaml 'a: 1'
cl add -A
cl commit -q -m "Mention $PRIV"
door --dry-run scanname
[[ $rc != 0 && $out == *"FAIL text $(cl rev-parse --short=7 HEAD) name"* ]] && ok "a private name in a commit message: FAIL text <short sha> name" || bad "scan name: rc=$rc $out"
cl checkout -q clean
cl branch -q -f scanok clean
reset_stubs
STUB_SSH_DOWN=1 door scanok
[[ $rc != 0 && $out == *'FAIL scan host'* && ! -e $t/endpoint.git/refs/heads/scanok ]] && ok "the check host unreachable: FAIL scan host, nothing pushed" || bad "ssh down: rc=$rc $out"
STUB_SSH_NOSTORE=1 door scanok
[[ $rc != 0 && $out == *'FAIL scan patterns openbao'* && ! -e $t/endpoint.git/refs/heads/scanok ]] && ok "the store unreadable on the host: FAIL scan patterns openbao, nothing pushed" || bad "no store: rc=$rc $out"
rc=0
out=$(cd "$CL" && env -u DOOR_SCAN_SSH_KEY GH_TOKEN="$G_TOK" "$HD" --dry-run scanok 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL entry door-scan'* && $out == *'FAIL scan host'* ]] && ok "the door-scan entry missing: FAIL entry door-scan, FAIL scan host" || bad "no entry: rc=$rc $out"
rc=0
out=$(cd "$CL" && env -u GH_TOKEN DOOR_SCAN_SSH_KEY="$KEYB" DOOR_SCAN_TARGET=o${AT}h.invalid DOOR_SCAN_KNOWN_HOST='h.invalid ssh-ed25519 AAAA' "$HD" scanok 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL entry github'* && ! -e $t/endpoint.git/refs/heads/scanok ]] && ok "a push without GH_TOKEN gives FAIL entry github, nothing pushed" || bad "no gh token, rc=$rc $out"

# ---- public routes (spec "Public routes need a live Access application")
pub_route() { put apps/tools/demo/public.yaml "apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: public
  namespace: demo
  annotations:
    homelab.io/public-dns: \"true\"
spec:
  parentRefs:
    - name: homelab
      namespace: gateway
      sectionName: tunnel
  hostnames:
    - \"$1\"
  rules:
    - backendRefs:
        - name: demo
          port: 80"; }
mkbranch pub-noaccess
pub_route nopub.chill-town.de
commit "Opt a route in"
door --dry-run pub-noaccess
[[ $rc != 0 && $out == *'FAIL public-dns nopub.chill-town.de no access'* ]] && ok "an opted-in route without an Access application: FAIL public-dns <host> no access" || bad "no access: rc=$rc $out"
mkbranch pub-access
pub_route other.chill-town.de
commit "Opt another route in"
door --dry-run pub-access
[[ $rc == 0 && $out == *'PLAN push pub-access'* ]] && ok "an opted-in route with k3s-access-<host> (live read): accepted" || bad "with access: rc=$rc $out"
acc_codes 503
door --dry-run pub-access
[[ $rc == 0 && $out == *'PLAN push pub-access'* && $(retries) == 1 && $out == *'RETRY access read 2/3 http-503'* && $(acc_hits) == 2 ]] && clean_out && ok "public-dns: one 503 then 200: one RETRY, accepted" || bad "503 once: rc=$rc hits=$(acc_hits) $out"
acc_codes 503 503 503
door --dry-run pub-access
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* && $(retries) == 2 && $(acc_hits) == 3 ]] && clean_out && ok "public-dns: three 503: two RETRY, FAIL public-dns access unreadable" || bad "503 x3: rc=$rc hits=$(acc_hits) $out"
acc_codes 401
door --dry-run pub-access
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* && $(retries) == 0 && $(acc_hits) == 1 ]] && clean_out && ok "public-dns: 401: no retry, FAIL public-dns access unreadable" || bad "401: rc=$rc hits=$(acc_hits) $out"
acc_codes badjson
door --dry-run pub-access
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* && $(retries) == 0 && $(acc_hits) == 1 ]] && clean_out && ok "public-dns: a 200 that is not JSON: no retry, FAIL public-dns access unreadable" || bad "badjson: rc=$rc hits=$(acc_hits) $out"
acc_codes badshape
door --dry-run pub-access
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* && $out != *'could not run'* && $(retries) == 0 && $(acc_hits) == 1 ]] && clean_out && ok "public-dns: a 200 with a malformed nested payload: no retry, FAIL public-dns access unreadable" || bad "badshape: rc=$rc hits=$(acc_hits) $out"
acc_codes
DOOR_CF_API=http://127.0.0.1:1 door --dry-run pub-access
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* && $(grep -c '^RETRY access read [23]/3 network$' <<<"$out") == 2 && $(retries) == 2 && $(acc_hits) == 0 ]] && clean_out && ok "public-dns: API unreachable: two RETRY network, FAIL public-dns access unreadable" || bad "unreachable: rc=$rc hits=$(acc_hits) $out"
acc_codes
mkbranch pub-wild
pub_route '*.chill-town.de'
commit "Opt a wildcard in"
door --dry-run pub-wild
[[ $rc != 0 && $out == *'.chill-town.de wildcard'* && $out == *'FAIL public-dns '* ]] && ok "a wildcard opt-in: FAIL public-dns <host> wildcard" || bad "wildcard: rc=$rc $out"
# R20: a public route that only exists after rendering (a JSON manifest in the kustomization, an inline JSON6902 patch) is judged like a plain one
mkbranch pub-json
put apps/tools/demo/public.json '{"apiVersion":"gateway.networking.k8s.io/v1","kind":"HTTPRoute","metadata":{"name":"pubjson","namespace":"demo","annotations":{"homelab.io/public-dns":"true"}},"spec":{"parentRefs":[{"name":"homelab","namespace":"gateway","sectionName":"tunnel"}],"hostnames":["nojson.chill-town.de"],"rules":[{"backendRefs":[{"name":"demo","port":80}]}]}}'
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
  - public.json'
commit "Publish a JSON route"
door --dry-run pub-json
[[ $rc != 0 && $out == *'FAIL public-dns nojson.chill-town.de no access'* ]] && ok "a public route in a JSON manifest of the kustomization, without an Access application: FAIL public-dns <host> no access" || bad "json public: rc=$rc $out"
mkbranch pub-json6902
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
patches:
  - target:
      kind: HTTPRoute
      name: demo
    patch: |-
      - op: add
        path: /metadata/annotations
        value: {}
      - op: add
        path: /metadata/annotations/homelab.io~1public-dns
        value: "true"
      - op: replace
        path: /spec/hostnames/0
        value: nopatch.chill-town.de
      - op: replace
        path: /spec/parentRefs/0/sectionName
        value: tunnel'
commit "Opt the route in by a patch"
door --dry-run pub-json6902
[[ $rc != 0 && $out == *'FAIL public-dns nopatch.chill-town.de no access'* ]] && ok "an opt-in added by an inline JSON6902 patch, without an Access application: FAIL public-dns <host> no access" || bad "json6902 public: rc=$rc $out"
printf '[{"name":"k3s-access-nopatch.chill-town.de","domain":"nopatch.chill-town.de"}]' >"$t/state/access.json"
door --dry-run pub-json6902
[[ $rc == 0 && $out != *'no access'* ]] && ok "the same patch with the Access application present: accepted" || bad "json6902 with access: rc=$rc $out"
printf '[{"name":"k3s-access-other.chill-town.de","domain":"other.chill-town.de"}]' >"$t/state/access.json"
mkbranch tun-nohost
put apps/tools/demo/t.yaml 'apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: t
  namespace: demo
spec:
  parentRefs:
    - name: homelab
      namespace: gateway
      sectionName: tunnel
  rules:
    - backendRefs:
        - name: demo
          port: 80'
commit "Attach a route to the tunnel without a host"
door --dry-run tun-nohost
[[ $rc != 0 && $out == *'FAIL tunnel-route demo/t no hostname'* ]] && ok "a tunnel route without hostnames: FAIL tunnel-route <ns>/<name> no hostname" || bad "tunnel nohost: rc=$rc $out"
rc=0
out=$(cd "$CL" && env GH_TOKEN="$G_TOK" DOOR_SCAN_SSH_KEY="$KEYB" DOOR_SCAN_TARGET=o${AT}h.invalid DOOR_SCAN_KNOWN_HOST='h.invalid ssh-ed25519 AAAA' HOMELAB_DOOR_TEST=1 DOOR_CF_API="$DOOR_CF_API" "$HD" --dry-run pub-access 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL public-dns access unreadable'* ]] && ok "no Access token in the environment gives FAIL public-dns access unreadable" || bad "no access token, rc=$rc $out"
door --dry-run clean
[[ $rc == 0 ]] && ok "a range without an opted-in route needs no Access read" || bad "clean again: rc=$rc $out"

# ---- merge allowlist (spec "Merge allowlist")
dm() { # dm <pr> <branch> [door merge option...]: a merge bound to the branch tip as the expected head
  local n=$1 b=$2
  shift 2
  door merge "$n" --expect-head "$(cl rev-parse "refs/heads/$b")" "$@"
}
add_pr() { # add_pr <n> <branch>: the PR head is the branch tip, reachable at refs/pull/<n>/head of the endpoint
  local sha
  sha=$(cl rev-parse "refs/heads/$2")
  git -C "$t/endpoint.git" fetch -q "$CL" "refs/heads/$2:refs/heads/$2-pr" 2>/dev/null || git -C "$t/endpoint.git" fetch -q "$CL" "$sha"
  git -C "$t/endpoint.git" update-ref "refs/pull/$1/head" "$sha"
  python3 - "$t/state/gh-state.json" "$1" "$sha" "${3:-success}" <<'PYX'
import json, sys
p, n, sha, concl = sys.argv[1:]
s = json.load(open(p))
s["pulls"][n] = {"state": "open", "base": {"ref": "main", "repo": {"full_name": "Izzetee/homelab"}}, "head": {"sha": sha, "repo": {"full_name": "Izzetee/homelab"}}}
s["checks"][sha] = [{"name": "ci-ok", "app": {"slug": "github-actions"}, "status": "completed", "conclusion": concl}]
json.dump(s, open(p, "w"))
PYX
}
reset_stubs
add_pr 1 clean
dm 1 clean
[[ $rc == 0 && $out == *'OK merge 1'* && $out == *'NEXT changelog homelab#1'* && $(jq -r '.merge_method' "$t/state/gh-merged.json") == rebase && $(jq -r '.sha' "$t/state/gh-merged.json") == "$(cl rev-parse clean)" ]] && ok "an existing app's change: merged by API rebase on the checked head, NEXT changelog homelab#<n>" || bad "merge allowed: rc=$rc $out"
owner_case() { # owner_case <label> <branch> <pr>
  reset_stubs
  add_pr "$3" "$2"
  dm "$3" "$2"
  [[ $rc != 0 && $out == *"FAIL merge $3 owner"* && ! -e $t/state/gh-merged.json && $(grep -c '^PUT' "$t/state/gh-requests.log" || true) == 0 ]] && ok "$1: FAIL merge <n> owner, no merge request" || bad "$1: rc=$rc $out"
}
mkbranch m-newapp
put apps/_argocd/x.yaml 'apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: x
spec:
  project: apps
  source:
    path: apps/tools/x'
commit "Add an application"
owner_case "a new Application" m-newapp 2
mkbranch m-project
put apps/platform/argocd/project.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: project2'
commit "Change the project"
owner_case "the AppProject" m-project 3
mkbranch m-ns
put networking/namespaces.yaml 'apiVersion: v1
kind: Namespace
metadata:
  name: demo2'
commit "Change the namespaces"
owner_case "networking/namespaces.yaml" m-ns 4
mkbranch m-store
put apps/platform/secret-store/cluster-secret-store.yaml 'kind: ClusterSecretStore
spec: {}'
put apps/platform/openbao/config/namespaces.txt 'demo
extra'
commit "Change the store"
owner_case "the ClusterSecretStore and namespaces.txt" m-store 5
for pth in AGENTS.md .agents/skills/a/SKILL.md tools/x.sh docs/a.md ci/a.sh .github/workflows/a.yml; do
  mkbranch m-guard
  put "$pth" 'x'
  commit "Touch $pth"
  owner_case "a change of $pth" m-guard 6
done
mkbranch m-two
put apps/tools/demo/a.yaml 'a: 1'
put apps/tools/other/b.yaml 'b: 1'
commit "Two app directories"
owner_case "a PR touching two app directories" m-two 7
mkbranch m-mixed
put apps/tools/demo/a.yaml 'a: 1'
put docs/a.md 'x'
commit "An app and a doc"
owner_case "a PR touching an app and a doc" m-mixed 8
mkbranch m-noapp
put apps/tools/ghost/a.yaml 'a: 1'
commit "An app directory that does not exist at main"
owner_case "a directory of an app that does not exist at main" m-noapp 9
mkbranch m-shared
put apps/_restore-check/pg/cm.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: shared2'
commit "Change a shared component"
owner_case "a change of apps/_restore-check" m-shared 50
# owner-only parts (tools/door/owner-only.txt): inside an allowed directory a change of a listed part is still an owner merge
mkbranch m-oo-route
sed 's/port: 80/port: 81/' "$CL/apps/tools/demo/route.yaml" >"$CL/apps/tools/demo/route.yaml.new" && mv "$CL/apps/tools/demo/route.yaml.new" "$CL/apps/tools/demo/route.yaml"
commit "Change the route's backend port"
owner_case "a listed kind (HTTPRoute) changed inside the app" m-oo-route 60
mkbranch m-oo-deploy
put apps/tools/demo/deploy.yaml 'apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: demo
spec:
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: web
          image: x'
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
  - deploy.yaml
components:
  - ../../_restore-check/pg'
commit "Add a workload"
owner_case "a new workload (pod labels) in an app with rules" m-oo-deploy 61
mkbranch m-oo-labels
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
components:
  - ../../_restore-check/pg
labels:
  - pairs:
      app: demo'
commit "Label every document"
owner_case "a label on every document reaches the listed route" m-oo-labels 62
mkbranch m-oo-patch
put apps/tools/demo/kustomization.yaml 'apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
  - externalsecret.yaml
  - route.yaml
components:
  - ../../_restore-check/pg
patches:
  - target:
      kind: HTTPRoute
      name: demo
    patch: |-
      - op: replace
        path: /spec/rules/0/backendRefs/0/port
        value: 82'
commit "Patch the route inline"
owner_case "a listed kind changed only by an inline kustomize patch" m-oo-patch 63
rc=0
out=$(python3 - "$ROOT/tools/door" 2>&1 <<'PYX'

import copy, sys
sys.dont_write_bytecode = True  # nothing is left in the tree
sys.path.insert(0, sys.argv[1])
import check
from check import owner_parts
S = {"kind:*Route", "kind:*NetworkPolicy", "env:PENPOT_FLAGS", "env:PENPOT_OIDC_*", "env:*JAVA*", "env:JVM*"}
c = {"name": "be", "env": [{"name": "PENPOT_FLAGS", "value": "a"}, {"name": "PENPOT_OIDC_ROLES", "value": "g"}, {"name": "JAVA_OPTS", "value": "x"}, {"name": "TZ", "value": "x"}]}
dep = {"kind": "Deployment", "metadata": {"name": "be"}, "spec": {"template": {"metadata": {"labels": {"n": "be"}}, "spec": {"initContainers": [{"name": "be"}], "containers": [c]}}}}
cj = {"kind": "CronJob", "metadata": {"name": "d"}, "spec": {"jobTemplate": {"spec": {"template": {"spec": {"containers": [{"name": "d", "env": [{"name": "PENPOT_FLAGS", "value": "a"}]}]}}}}}}
cnp = {"kind": "CiliumNetworkPolicy", "metadata": {"name": "p"}, "spec": {"endpointSelector": {}}}
cm = {"kind": "ConfigMap", "metadata": {"name": "c"}, "data": {"a": "1"}}
base = [dep, cj, cnp, cm]
p0 = owner_parts(base, S)
def changed(f):
    docs = copy.deepcopy(base)
    f(docs)
    return owner_parts(docs, S) != p0
c0 = lambda d: d[0]["spec"]["template"]["spec"]["containers"][0]
assert not changed(lambda d: c0(d)["env"][3].update(value="y")), "an unlisted env name"
assert changed(lambda d: c0(d)["env"][2].update(value="y")), "JAVA_OPTS is listed"
assert changed(lambda d: c0(d)["env"].append({"name": "JAVA_TOOL_OPTIONS", "value": "y"})), "JAVA_TOOL_OPTIONS is listed"
assert changed(lambda d: c0(d)["env"].append({"name": "JVM_OPTS", "value": "y"})), "a JVM_ name is listed"
assert not changed(lambda d: d[3]["data"].update(a="2")), "an unlisted kind"
assert not changed(lambda d: c0(d).update(image="new")), "an image"
assert changed(lambda d: c0(d)["env"][0].update(value="b")), "a listed env value"
assert changed(lambda d: c0(d)["env"][1].update(value="h")), "a glob env name"
assert changed(lambda d: c0(d)["env"].pop(0)), "a listed env removed"
assert changed(lambda d: c0(d).update(envFrom=[{"configMapRef": {"name": "c"}}])), "an envFrom"
assert changed(lambda d: d[0]["spec"]["template"]["metadata"]["labels"].update(n="fe")), "pod template labels"
assert changed(lambda d: d[1]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"][0].update(value="b")), "a CronJob env"
assert changed(lambda d: d[2]["metadata"].update(annotations={"x": "y"})), "a listed kind's metadata"
assert changed(lambda d: d.pop(2)), "a listed kind removed"
assert changed(lambda d: d.append({"kind": "HTTPRoute", "metadata": {"name": "r"}})), "a listed kind added"
def to_init(d):  # the listed env leaves the app container for the init container of the same name
    spec = d[0]["spec"]["template"]["spec"]
    spec["initContainers"][0]["env"] = [spec["containers"][0]["env"].pop(0)]
assert changed(to_init), "a listed env moved into an init container of the same name"
assert changed(lambda d: d.append({"kind": "ReferenceGrant", "metadata": {"name": "g"}})), "a new kind"
assert not changed(lambda d: d.append({"kind": "ConfigMap", "metadata": {"name": "c2"}})), "another document of a present unlisted kind"
assert changed(lambda d: c0(d).update(args=["--flag"])), "container args"
for nm in ("penpot_flags", "penpot.flags", "Penpot_Flags", "penpot_oidc_roles"):
    assert changed(lambda d, nm=nm: c0(d)["env"].append({"name": nm, "value": "y"})), "a folded env name " + nm
assert changed(lambda d: c0(d).update(workingDir="/proc/self", volumeMounts=[{"name": "v", "mountPath": "/x", "subPath": "environ"}])), "workingDir and a subPath mount"
assert changed(lambda d: c0(d).update(volumeMounts=[{"name": "v", "mountPath": "/x"}])), "a volume mount"
assert changed(lambda d: d[0]["spec"]["template"]["spec"].update(volumes=[{"name": "v", "emptyDir": {}}])), "pod volumes"
assert changed(lambda d: c0(d).update(command=["sh", "-c", "x"])), "container command"
check.owner_only = lambda app: S
for old, new in (([], base), (base, []), (None, base), ([], [])):
    check.render_app = lambda repo, rev, app, shared_rev, o=old, n=new: o if rev == "base" else n
    assert not check.owner_parts_same(".", "base", "tip", "demo"), "an empty or failed render"
check.render_app = lambda repo, rev, app, shared_rev: base
assert check.owner_parts_same(".", "base", "tip", "demo"), "equal renders"
print("units ok")
PYX
) || rc=$?
[[ $rc == 0 && $out == 'units ok' ]] && ok "owner_parts: kind set, listed kinds, env names and globs, container list role, folded env names, envFrom, command, args, working directory, volume mounts, pod volumes, pod labels and nested CronJob containers count; unlisted env, kinds and images do not; an empty or failed render refuses" || bad "owner_parts units: rc=$rc $out"
GOOO=2026-11-24T10:06Z
reset_stubs
add_pr 60 m-oo-route
dm 60 m-oo-route --user-go "$GOOO #60 @ $(cl rev-parse m-oo-route)"
[[ $rc == 0 && $out == *'OK merge 60'* ]] && ok "a listed part under a GO record naming the PR: merged" || bad "owner-only go: rc=$rc $out"
# the real list: penpot's and pipimink's routes, entry kinds, Services, network policies, flags and OIDC settings, nothing else
real=$(grep -vE '^[[:space:]]*(#|$)' "$ROOT/tools/door/owner-only.txt")
[[ $real == $'penpot kind:*Route\npenpot kind:Ingress\npenpot kind:Gateway\npenpot kind:Service\npenpot kind:*NetworkPolicy\npenpot env:PENPOT_FLAGS\npenpot env:PENPOT_OIDC_*\npenpot env:*JAVA*\npenpot env:JVM*\npipimink kind:*Route\npipimink kind:Ingress\npipimink kind:Gateway\npipimink kind:Service\npipimink kind:*NetworkPolicy\npipimink env:OAUTH_*\npipimink env:REQUIRE_AUTH_FOR_CHAT\npipimink env:CONFIG_READONLY\npipimink env:PROVIDERS_FILE' ]] && ok "the real owner-only list: exactly penpot's nine and pipimink's nine rules" || bad "real owner-only list: $real"
mkbranch m-secret
c_otherapp
commit "A cross-app secret inside the allowed directory"
reset_stubs
add_pr 10 m-secret
dm 10 m-secret
[[ $rc != 0 && $out == *'FAIL externalsecret'* && ! -e $t/state/gh-merged.json ]] && ok "an allowed directory does not excuse a content rule: the merge is refused" || bad "merge content: rc=$rc $out"
reset_stubs
add_pr 11 clean failure
dm 11 clean
[[ $rc != 0 && $out == *'FAIL merge 11 ci-ok'* && ! -e $t/state/gh-merged.json ]] && ok "ci-ok not successful on the head: FAIL merge <n> ci-ok" || bad "ci-ok: rc=$rc $out"
reset_stubs
add_pr 12 clean
python3 - "$t/state/gh-state.json" <<'PYX'
import json, sys
s = json.load(open(sys.argv[1]))
s["pulls"]["12"]["head"]["sha"] = "f" * 40
json.dump(s, open(sys.argv[1], "w"))
PYX
door merge 12 --expect-head "$(printf 'f%.0s' $(seq 40))"
[[ $rc != 0 && $out == *'FAIL merge 12 head'* && ! -e $t/state/gh-merged.json ]] && ok "the PR head the API names differs from the fetched head: FAIL merge <n> head" || bad "head differs: rc=$rc $out"
reset_stubs
door merge abc --expect-head "$(cl rev-parse clean)"
[[ $rc != 0 && $out == *'FAIL door merge needs a PR number'* ]] && ok "merge needs a number" || bad "merge arg: $out"

# ---- merge bound to an expected head, GO records, rebased heads, rollback, dry-run (spec "Door merge bound to an expected head" and the next ones)
puts() { grep -c '^PUT' "$t/state/gh-requests.log" || true; }
nomerge() { [[ ! -e $t/state/gh-merged.json && $(puts) == 0 ]]; }
HEX40=$(printf 'a%.0s' $(seq 40))
mergeusage_case() { # mergeusage_case <label> <door arg>...: a usage refusal before any API call
  local l=$1
  shift
  reset_stubs
  door "$@"
  [[ $rc != 0 && $out == *'FAIL door usage: merge <n> --expect-head <40-hex>'* && ! -s $t/state/gh-requests.log ]] && ok "$l: FAIL door usage, no API call" || bad "$l: rc=$rc $out"
}
mergeusage_case "merge without --expect-head" merge 7
mergeusage_case "merge with a repeated --expect-head" merge 7 --expect-head "$HEX40" --expect-head "$HEX40"
mergeusage_case "merge with a short --expect-head" merge 7 --expect-head "${HEX40:0:12}"
mergeusage_case "merge with an upper-case --expect-head" merge 7 --expect-head "$(tr a A <<<"$HEX40")"
mergeusage_case "merge with --user-go without a value" merge 7 --expect-head "$HEX40" --user-go
reset_stubs
add_pr 1 clean
door merge 1 --expect-head "$HEX40"
[[ $rc != 0 && $out == *'FAIL merge 1 head moved'* && $(grep -c . "$t/state/gh-requests.log") == 1 ]] && nomerge && ok "an expected head other than the API's: FAIL merge <n> head moved after the PR read only, no merge request" || bad "head moved: rc=$rc $out"

# a GO record binds a PR the allowlist refuses
GOTS=2026-11-24T10:05Z
mkbranch g-guard
put .agents/skills/a/SKILL.md 'x'
commit "Add a skill"
GH=$(cl rev-parse g-guard)
reset_stubs
add_pr 6 g-guard
dm 6 g-guard --user-go "$GOTS #6 @ $GH"
[[ $rc == 0 && $out == *"OK go $GOTS #6 @ $GH head $GH"* && $out == *'OK merge 6'* && $out != *'OK merge 6 allowed'* && $(jq -r '.sha' "$t/state/gh-merged.json") == "$GH" ]] && ok "a guardrail PR under a GO record: OK go line, one rebase merge on the head" || bad "go guardrail: rc=$rc $out"
reset_stubs
dm 6 g-guard
[[ $rc != 0 && $out == *'FAIL merge 6 owner'* ]] && nomerge && ok "the same PR without the record: FAIL merge <n> owner, no merge request" || bad "no record: rc=$rc $out"
for rec in "$GOTS #5 @ $GH" "#6 @ $GH" "$GOTS #6 @ ${GH:0:7}" "$GOTS #6 @ $GH revert #7" "$GOTS #6 @ $(tr a-f A-F <<<"$GH")"; do
  reset_stubs
  dm 6 g-guard --user-go "$rec"
  [[ $rc != 0 && $out == *'FAIL merge 6 go record'* ]] && nomerge && ok "record '${rec:0:24}…': FAIL merge <n> go record, no merge request" || bad "record $rec: rc=$rc $out"
done
reset_stubs
dm 6 g-guard --user-go "$GOTS #6 @ $GH" --dry-run
[[ $rc == 0 && $out == *"OK go $GOTS #6 @ $GH head $GH"* && $out == *"PLAN merge 6 head $GH"* && $out != *'OK merge'* ]] && nomerge && ok "merge --dry-run under a record: OK go and PLAN merge <n> head <h>, no PUT" || bad "dry-run merge: rc=$rc $out"
reset_stubs
add_pr 6 g-guard failure
dm 6 g-guard --user-go "$GOTS #6 @ $GH" --dry-run
[[ $rc != 0 && $out == *'FAIL merge 6 ci-ok'* && $out != *'PLAN merge'* ]] && nomerge && ok "merge --dry-run with ci-ok failed: FAIL merge <n> ci-ok, no PLAN, no PUT" || bad "dry-run ci-ok: rc=$rc $out"
reset_stubs
dm 1 clean --dry-run
[[ $rc == 0 && $out == *"PLAN merge 1 head $(cl rev-parse clean)"* && $out != *'OK go'* ]] && nomerge && ok "merge --dry-run inside the allowlist: PLAN merge, no OK go line, no PUT" || bad "dry-run allowlist: rc=$rc $out"
reset_stubs
add_pr 51 kust-shared
dm 51 kust-shared --dry-run
[[ $rc == 0 && $out == *"PLAN merge 51 head $(cl rev-parse kust-shared)"* && $out != *'OK go'* ]] && nomerge && ok "merge --dry-run of an app change that uses a shared component: PLAN merge, no PUT" || bad "dry-run shared: rc=$rc $out"
label_pr() { python3 - "$t/state/gh-state.json" "$1" <<'PYX'
import json, sys
s = json.load(open(sys.argv[1]))
s["pulls"][sys.argv[2]]["labels"] = [{"name": "needs-user"}]
json.dump(s, open(sys.argv[1], "w"))
PYX
}
reset_stubs
add_pr 2 clean
label_pr 2
dm 2 clean
[[ $rc != 0 && $out == *'FAIL merge 2 needs-user'* ]] && nomerge && ok "a needs-user PR inside one app without a record: FAIL merge <n> needs-user, no merge request" || bad "needs-user: rc=$rc $out"
reset_stubs
dm 2 clean --user-go "$GOTS #2 @ $(cl rev-parse clean)"
[[ $rc == 0 && $out == *'OK merge 2'* ]] && ok "the same PR under a record naming it: merged" || bad "needs-user go: rc=$rc $out"
reset_stubs
add_pr 10 m-secret
dm 10 m-secret --user-go "$GOTS #10 @ $(cl rev-parse m-secret)"
[[ $rc != 0 && $out == *'FAIL externalsecret'* ]] && nomerge && ok "a content rule under a valid GO record: the FAIL line stays, no merge request" || bad "content under go: rc=$rc $out"

# rebased head: the same patch on another commit
rbput() { put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: seven'; }
mkbranch rb-r
rbput
commit "Reviewed head"
RB_R=$(cl rev-parse rb-r)
mkbranch rb-h
rbput
commit "Rebased head"
RB_H=$(cl rev-parse rb-h)
mkbranch rb-x
rbput
put apps/tools/demo/more.yaml 'a: 1'
commit "Rebased head with one more file"
reset_stubs
add_pr 30 rb-h
dm 30 rb-h --user-go "$GOTS #30 @ $RB_R"
[[ $rc == 0 && $out == *"OK go $GOTS #30 @ $RB_R head $RB_H"* && $(jq -r '.sha' "$t/state/gh-merged.json") == "$RB_H" ]] && ok "a rebased head with an equal patch (reviewed head in the clone): OK go @ R head H, merge on H" || bad "rebase equal: rc=$rc $out"
reset_stubs
add_pr 31 rb-x
dm 31 rb-x --user-go "$GOTS #31 @ $RB_R"
[[ $rc != 0 && $out == *'FAIL merge 31 patch-id'* ]] && nomerge && ok "a rebased head with one more changed file: FAIL merge <n> patch-id, no merge request" || bad "rebase patch: rc=$rc $out"
reset_stubs
dm 30 rb-h --user-go "$GOTS #30 @ $(printf '1%.0s' $(seq 40))"
[[ $rc != 0 && $out == *'FAIL merge 30 reviewed head unknown'* ]] && nomerge && ok "a reviewed head that exists nowhere: FAIL merge <n> reviewed head unknown, no merge request" || bad "rebase unknown: rc=$rc $out"
# R exists only at the endpoint: fetched by SHA into the run's object directory
git clone -q "$t/endpoint.git" "$t/scratch"
git -C "$t/scratch" checkout -q -b rb-remote origin/main
mkdir -p "$t/scratch/apps/tools/demo"
cp "$CL/apps/tools/demo/configmap.yaml" "$t/scratch/apps/tools/demo/configmap.yaml"
git -C "$t/scratch" add -A
git -C "$t/scratch" commit -q -m "Reviewed head elsewhere"
RB_E=$(git -C "$t/scratch" rev-parse HEAD)
git -C "$t/scratch" push -q origin rb-remote
cl checkout -q rb-h
! cl cat-file -e "$RB_E^{commit}" 2>/dev/null && ok "the reviewed head of the next case is not in the clone" || bad "the endpoint-only head is in the clone"
reset_stubs
dm 30 rb-h --user-go "$GOTS #30 @ $RB_E"
[[ $rc == 0 && $out == *"OK go $GOTS #30 @ $RB_E head $RB_H"* ]] && ! cl cat-file -e "$RB_E^{commit}" 2>/dev/null && ok "the reviewed head fetched by SHA from the endpoint: equal patch accepted, the clone's objects unchanged" || bad "rebase fetch: rc=$rc $out"
git -C "$t/endpoint.git" update-ref -d refs/heads/rb-remote
rm -rf "$t/scratch"

# rollback under the original GO: the quoted PR #40 had the reviewed head R, was merged at M (a rebase of R) and main now holds a copy of M
set_merged() { # set_merged <pr> <merged true|false> <head sha>
  python3 - "$t/state/gh-state.json" "$@" <<'PYX'
import json, sys
p, n, merged, sha = sys.argv[1:]
s = json.load(open(p))
s["pulls"][n] = {"state": "closed", "merged": merged == "true", "base": {"ref": "main", "repo": {"full_name": "Izzetee/homelab"}}, "head": {"sha": sha, "repo": {"full_name": "Izzetee/homelab"}}}
json.dump(s, open(p, "w"))
PYX
}
for b in rbk-r rbk-m rbk-2; do
  mkbranch "$b"
  rbput
  commit "Original change $b"
done
RK_R=$(cl rev-parse rbk-r)
RK_M=$(cl rev-parse rbk-m)
oldmain=$(endpoint_main)
git -C "$t/endpoint.git" fetch -q "$CL" refs/heads/rbk-2:refs/heads/rbk-2-pr refs/heads/rbk-m:refs/heads/rbk-m-pr
git -C "$t/endpoint.git" update-ref refs/heads/main "$(cl rev-parse rbk-2)"
git -C "$t/endpoint.git" update-ref refs/pull/40/head "$RK_M"
cl checkout -q rbk-2
cl checkout -q -B rbk-rv
cl revert --no-edit HEAD >/dev/null
RK_V=$(cl rev-parse rbk-rv)
reset_stubs
add_pr 41 rbk-rv
set_merged 40 true "$RK_M"
RKREC="$GOTS #40 @ $RK_R"
dm 41 rbk-rv --user-go "$RKREC revert #41"
[[ $rc == 0 && $out == *"OK go $RKREC revert #41 head $RK_V"* && $(jq -r '.sha' "$t/state/gh-merged.json") == "$RK_V" ]] && ok "rollback: the GO named R, #40 was merged at its patch-equal rebase M, the revert inverts it: OK go ... revert #41 head <r>" || bad "rollback R!=M: rc=$rc $out"
reset_stubs
dm 41 rbk-rv --user-go "$RKREC revert #41" --dry-run
[[ $rc == 0 && $out == *"PLAN merge 41 head $RK_V"* ]] && nomerge && ok "rollback --dry-run: PLAN merge, no PUT" || bad "rollback dry-run: rc=$rc $out"
reset_stubs
set_merged 40 true "$RK_R"
dm 41 rbk-rv --user-go "$RKREC revert #41"
[[ $rc == 0 && $out == *"OK go $RKREC revert #41 head $RK_V"* ]] && ok "rollback: #40 merged at the quoted head itself (R = M): accepted" || bad "rollback R=M: rc=$rc $out"
reset_stubs
set_merged 40 false "$RK_M"
dm 41 rbk-rv --user-go "$RKREC revert #41"
[[ $rc != 0 && $out == *'FAIL merge 41 go record'* ]] && nomerge && ok "rollback: the quoted PR is not merged: FAIL merge <n> go record" || bad "rollback open: rc=$rc $out"
reset_stubs
set_merged 40 true "$(cl rev-parse rb-x)"
dm 41 rbk-rv --user-go "$RKREC revert #41"
[[ $rc != 0 && $out == *'FAIL merge 41 go record'* ]] && nomerge && ok "rollback: the quoted PR was merged at a head with another patch than the quoted head: FAIL merge <n> go record" || bad "rollback other head: rc=$rc $out"
reset_stubs
set_merged 40 true "$RK_M"
dm 41 rbk-rv --user-go "$RKREC revert #8"
[[ $rc != 0 && $out == *'FAIL merge 41 go record'* ]] && nomerge && ok "rollback: the suffix names another PR: FAIL merge <n> go record" || bad "rollback suffix: rc=$rc $out"
reset_stubs
dm 41 rbk-rv --user-go "$GOTS #99 @ $RK_R revert #41"
[[ $rc != 0 && $out == *'FAIL merge 41 go record'* ]] && nomerge && ok "rollback: the quoted PR cannot be read: FAIL merge <n> go record" || bad "rollback unknown PR: rc=$rc $out"
git -C "$t/endpoint.git" update-ref refs/heads/main "$oldmain"

# --dry-run <branch> --rebased: the lease line, nothing pushed
mkbranch rbp
put apps/tools/demo/more.yaml 'a: 1'
commit "First version"
git -C "$t/endpoint.git" fetch -q "$CL" refs/heads/rbp:refs/heads/rbp
RBP_T=$(git -C "$t/endpoint.git" rev-parse refs/heads/rbp)
mkbranch rbp
put apps/tools/demo/more.yaml 'a: 2'
commit "Second version"
reset_stubs
door --dry-run rbp
[[ $rc != 0 && $out == *'FAIL door not a fast-forward (use --rebased on a PR branch)'* && $out != *'PLAN'* ]] && ok "dry-run of a rebased branch without --rebased: not a fast-forward" || bad "rebased no flag: rc=$rc $out"
door --dry-run rbp --rebased
[[ $rc == 0 && $out == *'OK door commits=1'* && $out == *"PLAN lease refs/heads/rbp:$RBP_T"* && $out == *'PLAN push rbp commits=1'* && $(git -C "$t/endpoint.git" rev-parse refs/heads/rbp) == "$RBP_T" ]] && ok "--dry-run --rebased: checks run, PLAN lease with the remote tip, PLAN push, endpoint ref unchanged" || bad "rebased dry-run: rc=$rc $out"
cl branch -q -f rbp-new rbp
door --dry-run rbp-new --rebased
[[ $rc == 0 && $out == *'PLAN lease refs/heads/rbp-new:none'* ]] && ok "--dry-run --rebased of a branch the endpoint lacks: PLAN lease ...:none" || bad "rebased none: rc=$rc $out"

# ---- Renovate's own pull requests (spec "The homelab door merges Renovate's own pull requests")
BOT="29139614+renovate[bot]${AT}users.noreply.github.com"
WEBFLOW="noreply${AT}github.com"
renovate_commit() { # renovate_commit <message> <committer email>: a commit authored by the bot address
  cl add -A
  GIT_AUTHOR_EMAIL=$BOT GIT_COMMITTER_EMAIL=$2 cl commit -q -m "$1"
}
add_renovate_pr() { # add_renovate_pr <n> <branch> <login> <type> <head ref> <verified true|false> <reason> [list|nolist]
  add_pr "$1" "$2"
  python3 - "$t/state/gh-state.json" "$1" "$(cl rev-list --reverse "refs/remotes/origin/main..refs/heads/$2" | tr '\n' ' ')" "$3" "$4" "$5" "$6" "$7" "${8:-list}" <<'PYX'
import json, sys
p, n, shas, login, typ, ref, verified, reason, lst = sys.argv[1:]
s = json.load(open(p))
s["pulls"][n]["user"] = {"login": login, "type": typ}
s["pulls"][n]["head"]["ref"] = ref
s.setdefault("commits", {})[n] = [] if lst == "nolist" else [{"sha": c, "commit": {"verification": {"verified": verified == "true", "reason": reason}}} for c in shas.split()]
json.dump(s, open(p, "w"))
PYX
}
renovate_case() { # renovate_case <label> <expected FAIL text> <pr>: refused, no merge request
  [[ $rc != 0 && $out == *"$2"* && ! -e $t/state/gh-merged.json && $(grep -c '^PUT' "$t/state/gh-requests.log" || true) == 0 ]] && ok "$1: $2, no merge request" || bad "$1: rc=$rc $out"
}
mkbranch r-ok
put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: three'
renovate_commit "Update demo" "$WEBFLOW"
reset_stubs
add_renovate_pr 20 r-ok 'renovate[bot]' Bot renovate/demo-3.x true valid
dm 20 r-ok
[[ $rc == 0 && $out == *'OK merge 20'* && $(jq -r '.merge_method' "$t/state/gh-merged.json") == rebase && $(jq -r '.sha' "$t/state/gh-merged.json") == "$(cl rev-parse r-ok)" ]] && grep -q '^GET repos/Izzetee/homelab/pulls/20/commits?per_page=100$' "$t/state/gh-requests.log" && ok "a signed Renovate PR inside one app: merged by API rebase on the checked head (one commit-list read)" || bad "renovate merge: rc=$rc $out"
reset_stubs
add_renovate_pr 21 r-ok Izzetee User renovate/demo-3.x true valid
dm 21 r-ok
renovate_case "the bot address on a PR not opened by renovate[bot]" "FAIL identity $(cl rev-parse --short=7 r-ok)"
reset_stubs
add_renovate_pr 22 r-ok 'renovate[bot]' User renovate/demo-3.x true valid
dm 22 r-ok
renovate_case "login renovate[bot] but a user account" "FAIL identity"
reset_stubs
add_renovate_pr 23 r-ok 'renovate[bot]' Bot someone/branch true valid
dm 23 r-ok
renovate_case "renovate[bot] PR from a branch outside renovate/" "FAIL identity"
reset_stubs
add_renovate_pr 24 r-ok 'renovate[bot]' Bot renovate/demo-3.x false unsigned
dm 24 r-ok
renovate_case "a bot-authored commit GitHub reports unverified" "FAIL identity"
reset_stubs
add_renovate_pr 25 r-ok 'renovate[bot]' Bot renovate/demo-3.x false invalid
dm 25 r-ok
renovate_case "a bot-authored commit with another verification reason" "FAIL identity"
reset_stubs
add_renovate_pr 26 r-ok 'renovate[bot]' Bot renovate/demo-3.x true valid nolist
dm 26 r-ok
renovate_case "a bot-authored commit missing from GitHub's commit list" "FAIL identity"
mkbranch r-pushed
put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: four'
renovate_commit "Update demo again" "$(printf 'someone%s' "${AT}example.com")"
reset_stubs
add_renovate_pr 27 r-pushed 'renovate[bot]' Bot renovate/demo-4.x true valid
dm 27 r-pushed
renovate_case "the bot author with another committer than web-flow" "FAIL identity"
reset_stubs
door r-ok
[[ $rc != 0 && $out == *'FAIL identity'* && ! -e $t/endpoint.git/refs/heads/r-ok ]] && ok "a push of the bot-authored commit: FAIL identity (the strict rule), nothing pushed" || bad "bot push: rc=$rc $out"
mkbranch r-botbot
put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: six'
renovate_commit "Update demo with the bot as committer" "$BOT"
reset_stubs
door r-botbot
[[ $rc != 0 && $out == *'FAIL identity'* && ! -e $t/endpoint.git/refs/heads/r-botbot ]] && ok "a push range with bot author and bot committer: FAIL identity, nothing pushed" || bad "bot/bot push: rc=$rc $out"
mkbranch r-mixed
put apps/tools/demo/configmap.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
  namespace: demo
data:
  mode: five'
renovate_commit "Update demo a third time" "$WEBFLOW"
put apps/tools/demo/other.yaml 'a: 1'
commit "A personal commit on top"
reset_stubs
add_renovate_pr 28 r-mixed 'renovate[bot]' Bot renovate/demo-5.x true valid
dm 28 r-mixed
[[ $rc == 0 && $out == *'OK merge 28'* ]] && ok "a Renovate PR with one more personal commit: the personal commit keeps the strict rule and passes" || bad "renovate mixed: rc=$rc $out"
mkbranch r-docs
put docs/a.md 'x'
renovate_commit "Update docs" "$WEBFLOW"
reset_stubs
add_renovate_pr 29 r-docs 'renovate[bot]' Bot renovate/docs-1.x true valid
dm 29 r-docs
renovate_case "a renovate[bot] PR outside apps/tools/" "FAIL merge 29 owner"
[[ $(grep -c 'pulls/29/commits' "$t/state/gh-requests.log" || true) == 0 ]] && ok "the allowlist is checked before the commit list is read" || bad "commit list read before the allowlist"
grep -qE '^(GET|POST|PATCH|PUT) repos/Izzetee/homelab/(pulls|commits)' "$t/state/gh-requests.log" || true
! grep -qE 'contents|git/' "$t/state/gh-requests.log" && ok "no content or git/ API path was ever called" || bad "forbidden API path"

# ---- `--check --all`: the bot address as author only with API provenance (a PR opened by renovate[bot] and merged)
git clone -q --single-branch -b main "$t/endpoint.git" "$t/clone-all"
git -C "$t/clone-all" remote set-url origin https://github.com/Izzetee/homelab.git
CA=$t/clone-all
cp -p "$CL/.git/hooks/pre-push" "$CA/.git/hooks/pre-push" # the launcher checks the clone's hook; the same installed launcher
door_all() { rc=0; out=$(cd "$CA" && entries "$HD" --check --all 2>&1 </dev/null) || rc=$?; }
# prov_case <label> <author bot|own> <committer email> <pr opener login> <opener type> <merged true|false> <merged_by|none> <expected line>
prov_case() {
  local sha
  git -C "$CA" checkout -q -B prov origin/main
  printf '%s\n' "$1" >"$CA/prov.txt"
  git -C "$CA" add prov.txt
  GIT_AUTHOR_EMAIL=$([[ $2 == bot ]] && echo "$BOT" || echo "$OWN_AT") GIT_COMMITTER_EMAIL=$3 git -C "$CA" commit -q -m "prov: $1"
  sha=$(git -C "$CA" rev-parse HEAD)
  # PROV_SECOND="<login> <type> <merged> <merged_by>" adds a second PR (91) that carried the same commit, listed after the first
  python3 - "$t/state/gh-state.json" "$sha" "$4" "$5" "$6" "$7" "${PROV_SECOND:-}" <<'PYX'
import json, sys
p, sha, login, typ, merged, by, second = sys.argv[1:]
s = json.load(open(p))
s["commit_pulls"] = {} if login == "none" else {sha: [{"number": 90}]}
s["pulls"]["90"] = {"user": {"login": login, "type": typ}, "merged": merged == "true", "merged_by": None if by == "none" else {"login": by}}
if second:
    l2, t2, m2, b2 = second.split()
    s["commit_pulls"].setdefault(sha, []).append({"number": 91})
    s["pulls"]["91"] = {"user": {"login": l2, "type": t2}, "merged": m2 == "true", "merged_by": None if b2 == "none" else {"login": b2}}
json.dump(s, open(p, "w"))
PYX
  reset_stubs
  door_all
  git -C "$CA" checkout -q --detach origin/main
  git -C "$CA" branch -q -D prov
  if [[ $8 == OK ]]; then
    [[ $rc == 0 && $out == *'OK door commits='* ]] && ok "--check --all, $1: OK" || bad "--check --all, $1: rc=$rc $out"
  else
    [[ $rc != 0 && $out == *"FAIL identity ${sha:0:7}"* ]] && ok "--check --all, $1: FAIL identity" || bad "--check --all, $1: rc=$rc $out"
  fi
}
OWN_AT="18075479+Izzetee${AT}users.noreply.github.com"
PERSONAL_AT="martin.huesgen${AT}googlemail.com"
BOTLOGIN='renovate[bot]'
prov_case "forged bot author and bot committer, no PR" bot "$BOT" none Bot true none FAIL
prov_case "forged bot author and web-flow committer, no PR" bot "$WEBFLOW" none Bot true none FAIL
prov_case "proven bot author, bot committer, merged by the bot" bot "$BOT" "$BOTLOGIN" Bot true "$BOTLOGIN" OK
prov_case "proven bot author, web-flow committer, merged by the bot" bot "$WEBFLOW" "$BOTLOGIN" Bot true "$BOTLOGIN" OK
prov_case "bot PR merged by the owner, bot committer" bot "$BOT" "$BOTLOGIN" Bot true Izzetee FAIL
prov_case "bot PR merged by the owner, web-flow committer" bot "$WEBFLOW" "$BOTLOGIN" Bot true Izzetee FAIL
prov_case "bot PR merged by the owner, personal committer" bot "$PERSONAL_AT" "$BOTLOGIN" Bot true Izzetee OK
prov_case "bot author, personal committer, no PR" bot "$PERSONAL_AT" none Bot true none FAIL
prov_case "bot author, personal committer, PR not opened by the bot" bot "$PERSONAL_AT" Izzetee User true Izzetee FAIL
prov_case "bot author, personal committer, PR opened by a user named like the bot" bot "$PERSONAL_AT" "$BOTLOGIN" User true Izzetee FAIL
prov_case "bot author, bot committer, bot PR not merged" bot "$BOT" "$BOTLOGIN" Bot false none FAIL
if grep -qE '^GET repos/Izzetee/homelab/(commits/[0-9a-f]{40}/pulls|pulls/[0-9]+)$' "$t/state/gh-requests.log" && ! grep -qvE '^GET repos/Izzetee/homelab/(commits/[0-9a-f]{40}/pulls|pulls/[0-9]+)$' "$t/state/gh-requests.log"; then
  ok "--check --all reads only commits/<sha>/pulls and pulls/<n>"
else bad "--check --all API paths"; fi
# a commit carried by two PRs: any qualifying association counts, in either order, whatever the other PR is
PROV_SECOND="Izzetee User true Izzetee" prov_case "two PRs, the bot's merge first and a user's PR second, web-flow committer" bot "$WEBFLOW" "$BOTLOGIN" Bot true "$BOTLOGIN" OK
PROV_SECOND="$BOTLOGIN Bot true $BOTLOGIN" prov_case "two PRs, a user's PR first and the bot's merge second, web-flow committer" bot "$WEBFLOW" Izzetee User true Izzetee OK
PROV_SECOND="$BOTLOGIN Bot true $BOTLOGIN" prov_case "two PRs, merged by the owner first and by the bot second, bot committer" bot "$BOT" "$BOTLOGIN" Bot true Izzetee OK
PROV_SECOND="$BOTLOGIN Bot true Izzetee" prov_case "two PRs, both merged by the owner, web-flow committer" bot "$WEBFLOW" "$BOTLOGIN" Bot true Izzetee FAIL
PROV_SECOND="$BOTLOGIN Bot true Izzetee" prov_case "a user's PR first, the bot's PR merged by the owner second, personal committer" bot "$PERSONAL_AT" Izzetee User true Izzetee OK
prov_case "own author and bot committer" own "$BOT" "$BOTLOGIN" Bot true "$BOTLOGIN" FAIL
git -C "$CA" checkout -q -B prov origin/main
door_all
[[ $rc == 0 && $out == *'OK door commits='* && ! -s $t/state/gh-requests.log ]] && ok "--check --all on a history without bot commits: OK, no API read" || bad "--check --all clean: rc=$rc $out"
git -C "$CA" checkout -q --detach origin/main
git -C "$CA" branch -q -D prov

# ---- PR text
reset_stubs
printf 'Change the demo mode\n' >"$t/title.txt"
printf 'Switches the mode of the demo application.\n' >"$t/body.txt"
door pr clean "$t/title.txt" "$t/body.txt"
[[ $rc == 0 && $out == *'OK pr #101' && $(jq -r '.head' "$t/state/gh-created.json") == clean && $(jq -r '.base' "$t/state/gh-created.json") == main && $(jq -r '.title' "$t/state/gh-created.json") == 'Change the demo mode' ]] && ok "pr: checked text, created through the API (head, base, title)" || bad "pr: rc=$rc $out"
door pr-edit 101 "$t/title.txt" "$t/body.txt"
[[ $rc == 0 && $out == *'OK pr-edit #101' && -s $t/state/gh-edited.json ]] && ok "pr-edit: the checked text is sent" || bad "pr-edit: rc=$rc $out"
printf 'See %s for details\n' "$A5" >"$t/body2.txt"
reset_stubs
door pr clean "$t/title.txt" "$t/body2.txt"
[[ $rc != 0 && $out == *'FAIL text address'* && ! -e $t/state/gh-created.json ]] && ok "PR text with an address literal: FAIL text address, nothing sent" || bad "pr address: rc=$rc $out"
printf 'Mentions %s here\n' "$PRIV" >"$t/body3.txt"
door --check-text "$t/title.txt" "$t/body3.txt"
[[ $rc != 0 && $out == *'FAIL text text.txt name'* ]] && ok "PR text with a private name: refused by the extra check (FAIL text text.txt name)" || bad "pr private: rc=$rc $out"
printf 'Mentions %s here\n' "$STORE" >"$t/body4.txt"
door --check-text "$t/title.txt" "$t/body4.txt"
[[ $rc != 0 && $out == *'FAIL scan push/text.txt keys='* && $out != *"$STORE"* ]] && ok "PR text with a store value: FAIL scan push/text.txt (no value)" || bad "pr value: rc=$rc $out"
door --check-text "$t/title.txt" "$t/body.txt"
[[ $rc == 0 && $out == 'OK text' ]] && ok "clean PR text: OK text" || bad "clean text: rc=$rc $out"

# ---- the hook: a manual `git push` runs the same checks and only for the fixed endpoint
git init -q --bare "$t/elsewhere.git"
cl checkout -q clean
cl branch -q -f elsewhere clean
rc=0
out=$(cd "$CL" && entries git push "$t/elsewhere.git" elsewhere 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL door push target'* && -z $(git -C "$t/elsewhere.git" for-each-ref) ]] && ok "git push to another repository: the hook refuses the target (FAIL door push target), nothing arrives" || bad "hook target: rc=$rc $out"
cl remote set-url --push origin "$t/elsewhere.git"
rc=0
out=$(cd "$CL" && entries git push origin elsewhere 2>&1 </dev/null) || rc=$?
cl config --unset remote.origin.pushurl
[[ $rc != 0 && ( $out == *'FAIL door origin'* || $out == *'FAIL door push target'* ) && -z $(git -C "$t/elsewhere.git" for-each-ref) ]] && ok "a push URL other than the fixed endpoint: refused" || bad "hook pushurl: rc=$rc $out"
cl checkout -q scanval
rc=0
out=$(cd "$CL" && entries git push "$t/endpoint.git" scanval 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL scan push/range.patch'* && ! -e $t/endpoint.git/refs/heads/scanval ]] && ok "git push in the clone: the hook runs the door's checks and stops a bad branch" || bad "hook bad: rc=$rc $out"
cl checkout -q clean
cl branch -q -f hookok clean
cl commit -q --allow-empty -m "Another clean change"
cl branch -q -f hookok HEAD
rc=0
out=$(cd "$CL" && entries git push "$t/endpoint.git" hookok 2>&1 </dev/null) || rc=$?
[[ $rc == 0 && -n $(git -C "$t/endpoint.git" rev-parse -q --verify refs/heads/hookok || true) ]] && ok "git push in the clone: a clean branch to the endpoint passes the hook" || bad "hook ok: rc=$rc $out"
rc=0
out=$(cd "$CL" && entries git push "$t/endpoint.git" HEAD:main 2>&1 </dev/null) || rc=$?
[[ $rc != 0 && $out == *'FAIL door no push to main'* ]] && ok "git push to main: refused by the hook" || bad "hook main: rc=$rc $out"

# ---- shared component roots as a rebase merge applies them: one merge base, a refused divergence, no symbolic links in what is unpacked
oldmain2=$(endpoint_main)
adv_main() { git -C "$t/endpoint.git" fetch -q "$CL" "+refs/heads/$1:refs/heads/main"; } # the endpoint's main becomes a branch of the clone
mkbranch sh-bad
s_es
commit "Add an external secret to the shared component"
mkbranch sh-stale
put apps/tools/demo/c.yaml 'c: 2'
commit "Change the demo app"
adv_main sh-bad
door --dry-run sh-stale
[[ $rc != 0 && $out == *'FAIL externalsecret apps/tools/demo/kustomization.yaml scope'* && $out != *'PLAN push'* ]] && ok "an app-only branch on an older base renders with the shared roots of main (stale render): FAIL externalsecret ... scope" || bad "stale shared: rc=$rc $out"
cl checkout -q -B sh-old sh-bad
put apps/tools/demo/c.yaml 'c: 2'
commit "Change the demo app on the older base"
cl checkout -q -B sh-fix sh-bad
cl revert --no-edit sh-bad >/dev/null
adv_main sh-fix
door --dry-run sh-old
[[ $rc == 0 && $out == *'PLAN push sh-old'* && $out != *FAIL* ]] && ok "an app-only branch whose older base had a bad shared component renders with the fixed shared roots of main: PLAN push" || bad "fixed shared: rc=$rc $out"
git -C "$t/endpoint.git" update-ref refs/heads/main "$oldmain2"
mkbranch sh-main2
put apps/_restore-check/pg/cm.yaml 'apiVersion: v1
kind: ConfigMap
metadata:
  name: shared3'
commit "Change a shared component on main"
mkbranch sh-div
put apps/_backup-hook/single/kustomization.yml 'apiVersion: kustomize.config.k8s.io/v1alpha1
kind: Component'
commit "Add another shared component"
adv_main sh-main2
door --dry-run sh-div
[[ $rc != 0 && $out == *'FAIL shared diverged'* && $out != *'PLAN push'* ]] && ok "main and the branch changed different shared components since the merge base: FAIL shared diverged" || bad "diverged: rc=$rc $out"
door --check-tree sh-div
[[ $rc == 0 && $out == *"OK door tree $(cl rev-parse sh-div | cut -c1-7)"* && $out != *FAIL* ]] && ok "--check-tree keeps the tree as it is: no merge base, no divergence check" || bad "whole tree diverged: rc=$rc $out"
cl checkout -q -B sh-div-rb sh-div
cl rebase -q sh-main2
door --dry-run sh-div-rb
[[ $rc == 0 && $out == *'PLAN push sh-div-rb'* && $out != *FAIL* ]] && ok "the same branch rebased onto main: no divergence, shared change judged in every app" || bad "rebased: rc=$rc $out"
git -C "$t/endpoint.git" update-ref refs/heads/main "$oldmain2"
cl checkout -q --orphan sh-unrel
cl commit -q -m "Unrelated root"
door --dry-run sh-unrel
[[ $rc != 0 && $out == *'FAIL shared merge-base'* && $out != *'PLAN push'* ]] && ok "a branch without a merge base with main: FAIL shared merge-base" || bad "no merge base: rc=$rc $out"
mkbranch sh-link
ln -s configmap.yaml "$CL/apps/tools/demo/link.yaml"
commit "Add a link"
door --dry-run sh-link
[[ $rc != 0 && $out == *'FAIL apps apps/tools/demo/link.yaml symlink'* && $out != *'PLAN push'* ]] && ok "a symbolic link in an app directory of the tip: FAIL apps ... symlink" || bad "symlink app: rc=$rc $out"
# render_app itself: a link in the app directory of REV or in a shared root of SHARED_REV stops it before anything is archived
sl=$t/sl
git init -q -b main "$sl"
mkdir -p "$sl/apps/tools/demo" "$sl/apps/_restore-check/pg"
printf 'x\n' >"$sl/apps/tools/demo/a.yaml"
printf 'x\n' >"$sl/apps/_restore-check/pg/a.yaml"
git -C "$sl" add -A
git -C "$sl" commit -q -m clean
ln -s a.yaml "$sl/apps/_restore-check/pg/link"
git -C "$sl" add -A
git -C "$sl" commit -q -m "shared link"
git -C "$sl" checkout -q -b app-link HEAD~1
ln -s a.yaml "$sl/apps/tools/demo/link"
git -C "$sl" add -A
git -C "$sl" commit -q -m "app link"
rc=0
out=$(python3 - "$ROOT/tools/door" "$sl" 2>&1 <<'PYX'
import subprocess, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import check
repo = sys.argv[2]
rev = lambda r: subprocess.run(["git", "-C", repo, "rev-parse", r], capture_output=True, text=True, check=True).stdout.strip()
clean, shared_link, app_link = rev("main~1"), rev("main"), rev("app-link")
calls = []
real = subprocess.run
def spy(cmd, *a, **k):
    if "archive" in cmd:
        calls.append(cmd)
    return real(cmd, *a, **k)
check.subprocess.run = spy
assert check.render_app(repo, clean, "demo", shared_link) is None, "a link in the shared root of SHARED_REV"
assert check.render_app(repo, app_link, "demo", clean) is None, "a link in the app directory of REV"
assert not calls, "an archive call after a link"
print("units ok", check.fails)
PYX
) || rc=$?
[[ $rc == 0 && $out == *'FAIL apps apps/_restore-check/pg/link symlink'* && $out == *'FAIL apps apps/tools/demo/link symlink'* && $out == *'units ok 2'* ]] && ok "render_app: a link in the app directory of the revision or in a shared root of the shared revision: FAIL apps ... symlink, nothing archived" || bad "render_app symlink units: rc=$rc $out"
# render_app: attributes of the host (info/attributes) and of the tree (.gitattributes) with export-subst, export-ignore and ident do not change the render; no git archive is used
at=$t/at
git init -q -b main "$at"
mkdir -p "$at/apps/tools/demo"
printf 'id: $Format:%%H$ $Id$\n' >"$at/apps/tools/demo/a.yaml"
printf 'ignored: 1\n' >"$at/apps/tools/demo/b.yaml"
git -C "$at" add -A
git -C "$at" commit -q -m clean
printf '*.yaml export-subst ident\nb.yaml export-ignore\n' >"$at/.git/info/attributes"
git -C "$at" checkout -q -b app-attr
printf '*.yaml export-subst ident\nb.yaml export-ignore\n' >"$at/apps/tools/demo/.gitattributes"
git -C "$at" add -A
git -C "$at" commit -q -m "app attributes"
git -C "$at" checkout -q -b app-sub
git -C "$at" update-index --add --cacheinfo 160000,0123456789012345678901234567890123456789,apps/tools/demo/sub
git -C "$at" commit -q -m "submodule"
rc=0
out=$(python3 - "$ROOT/tools/door" "$at" 2>&1 <<'PYX'
import subprocess, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import check
repo = sys.argv[2]
rev = lambda r: subprocess.run(["git", "-C", repo, "rev-parse", r], capture_output=True, text=True, check=True).stdout.strip()
clean, attr, sub = rev("main"), rev("app-attr"), rev("app-sub")
import os
os.environ["DOOR_KUSTOMIZE"] = "sh -c 'for f in \"$2\"/*.yaml; do echo ---; cat \"$f\"; done' x"
calls = []
real = subprocess.run
def spy(cmd, *a, **k):
    if "archive" in cmd:
        calls.append(cmd)
    return real(cmd, *a, **k)
check.subprocess.run = spy
docs = check.render_app(repo, clean, "demo", clean)
assert docs is not None and {"id": "$Format:%H$ $Id$"} in docs and {"ignored": 1} in docs, "info/attributes must not change the render"
assert check.render_app(repo, attr, "demo", clean) is not None and not check.fails, "a .gitattributes in the tree is not a failure and changes nothing"
assert check.render_app(repo, sub, "demo", clean) is None, "a submodule"
assert not calls, "an archive call"
print("units ok", check.fails)
PYX
) || rc=$?
[[ $rc == 0 && $out == *'FAIL apps apps/tools/demo/sub submodule'* && $out == *'units ok 1'* ]] && ok "render_app: info/attributes and .gitattributes (export-subst, export-ignore, ident) change nothing; a submodule: FAIL apps ... submodule; no git archive" || bad "render_app attributes units: rc=$rc $out"

# render_app: two entries that write to one file (case-insensitive file system) or a file and a directory of one name: FAIL apps ... collision, None
co=$t/co
git init -q -b main "$co"
mkdir -p "$co/apps/tools/demo"
printf 'x: 1\n' >"$co/apps/tools/demo/k.yaml"
git -C "$co" add -A
git -C "$co" commit -q -m clean
blobx=$(printf 'a: 1\n' | git -C "$co" hash-object -w --stdin)
blobz=$(printf 'a: 2\n' | git -C "$co" hash-object -w --stdin)
git -C "$co" checkout -q -b app-case
git -C "$co" update-index --add --cacheinfo "100644,$blobx,apps/tools/demo/A.yaml"
git -C "$co" update-index --add --cacheinfo "100644,$blobz,apps/tools/demo/a.yaml"
git -C "$co" commit -q -m "case pair"
rc=0
out=$(python3 - "$ROOT/tools/door" "$co" "$t" 2>&1 <<'PYX'
import os, subprocess, sys, tempfile
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import check
repo = sys.argv[2]
rev = lambda r: subprocess.run(["git", "-C", repo, "rev-parse", r], capture_output=True, text=True, check=True).stdout.strip()
clean, case = rev("main"), rev("app-case")
os.environ["DOOR_KUSTOMIZE"] = "sh -c 'for f in \"$2\"/*.yaml; do echo ---; cat \"$f\"; done' x"
with tempfile.TemporaryDirectory(dir=sys.argv[3]) as d:
    open(os.path.join(d, "Probe"), "w").close()
    insensitive = os.path.exists(os.path.join(d, "probe"))
res = check.render_app(repo, case, "demo", clean)
if insensitive:
    assert res is None, "A.yaml and a.yaml on a case-insensitive file system"
    assert check.fails == 1, check.fails
else:
    assert res is not None and not check.fails, "a case-sensitive file system keeps both files"
# a file and a directory of one name cannot be written either way
real = check.tree_entries
def clash(repo, rev, paths):
    out = real(repo, rev, paths)
    return out + [("100644", out[0][1], "apps/tools/demo/k.yaml/inner.yaml")] if rev == clean and paths == ["apps/tools/demo"] else out
check.fails = 0
check.tree_entries = clash
assert check.render_app(repo, clean, "demo", clean) is None, "a file and a directory of one name"
print("units ok", "insensitive" if insensitive else "sensitive", check.fails)
PYX
) || rc=$?
[[ $rc == 0 && $out == *'FAIL apps apps/tools/demo/k.yaml/inner.yaml collision'* && $out == *'units ok'* ]] && ok "render_app: names that collide (case-insensitive file system) or a file and a directory of one name: FAIL apps ... collision" || bad "render_app collision units: rc=$rc $out"

# ---- value-free: canaries in no output, no stub argument list, no file
cl checkout -q -B canary refs/remotes/origin/main
put apps/tools/demo/c.yaml 'c: 1'
commit "A clean canary run"
reset_stubs
door canary
for c in "$G_TOK" "$A_TOK" "$KEYB" "$(printf 'canary-ssh-key-%s' "$Q")"; do
  if [[ $out == *"$c"* ]] || grep -qF -- "$c" "$t/state/ssh-argv.log" "$t/state/gh-argv.log" "$t/state/gh-requests.log" "$t/state/access.json.hits" 2>/dev/null || grep -rqF -- "$c" "$t/tmp" "$CL/.git" 2>/dev/null; then bad "a canary reached the output, a stub's arguments, the clone's git directory or a temp file"; fi
done
[[ $rc == 0 ]] && ok "a clean push with canary credentials in the environment: no token, key or value in the output, any stub's arguments, a temp file or the git directory" || bad "canary run: rc=$rc $out"
[[ -z $(ls -A "$t/tmp") ]] && ok "no temp directory is left behind" || bad "temp left: $(ls "$t/tmp")"
if grep -nE 'set -x|printenv|--no-verify' tools/door/door.sh tools/door/launcher tools/door/check.py >/dev/null; then bad "tracing, printenv or --no-verify in the door"; else ok "no tracing, no printenv, no --no-verify"; fi
if grep -nE 'contents/|git/(refs|trees|blobs|commits)' tools/door/door.sh >/dev/null; then bad "a contents or git/ API path in the door"; else ok "no contents or git/ API path in the door code"; fi

[[ $fails -eq 0 ]] && echo "test-door OK" || { echo "test-door: $fails failure(s)"; exit 1; }
