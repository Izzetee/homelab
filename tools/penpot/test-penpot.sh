#!/usr/bin/env bash
# Self-test of tools/penpot: the launcher and the installer in a temporary home, the exporter against a fake MCP server, the pi extension
# with stubs, shellcheck, and a check that the real install targets of this machine were not touched. Nothing is written outside a
# temporary directory. Canaries are built at run time. Last line `test-penpot OK` when everything passed.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$PWD
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
skip() { echo "skip $1"; }
AT=@ # an at sign is written through a variable: this tree holds no e-mail-shaped literal

# sha256 of the real install targets of this machine (read only), compared at the end
realsha() {
  local f
  for f in "$HOME/.local/bin/penpot-export" "$HOME/.local/bin/pi-design" "$HOME/.local/bin/homelab-bao" \
    "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions/penpot-export.ts"; do
    if [[ -f $f ]]; then { shasum -a 256 "$f" 2>/dev/null || sha256sum "$f"; } | cut -c1-12; else echo none; fi
  done
}
real_before=$(realsha)

t=$(mktemp -d "${TMPDIR:-/tmp}/test-penpot.XXXXXX")
trap 'rm -rf "$t"' EXIT
t=$(cd "$t" && pwd -P)
PY=$(command -v python3)
NODE=$(command -v node || true)

# clean <home> <tmpdir> [NAME=value ...] -- <command ...>: run with an environment of exactly HOME, TMPDIR, a fixed PATH and the named
# variables; returns the command's exit code (nothing is inherited, and no env binary is involved)
clean() {
  local home=$1 tmp=$2 named=()
  shift 2
  while [[ $1 != -- ]]; do named+=("$1"); shift; done
  shift
  "$PY" -c '
import subprocess, sys
home, tmp, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
env = {"HOME": home, "TMPDIR": tmp, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"}
env.update(a.split("=", 1) for a in sys.argv[4:4 + n])
sys.exit(subprocess.run(sys.argv[4 + n:], env=env).returncode)
' "$home" "$tmp" "${#named[@]}" ${named[@]+"${named[@]}"} "$@"
}
fresh() { rm -rf "$t/h" "$t/tmp"; mkdir -p "$t/h" "$t/tmp"; }
# every fixture git call ignores the user's and the system's configuration, runs no hook and signs nothing
# and none of the variables that select a repository is inherited
nogitvars() { unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE GIT_CEILING_DIRECTORIES; }
gitc() (
  nogitvars
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 command git -C "$t/repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false \
    -c user.name=t -c user.email=t${AT}example.invalid "$@"
)
mkrepo() {
  rm -rf "$t/repo"
  mkdir -p "$t/repo/tools/penpot" "$t/repo/tools/bao"
  cp "$HERE/penpot-export" "$HERE/pi-design" "$HERE/install.sh" "$HERE/penpot-export.ts" "$t/repo/tools/penpot/"
  cp "$HERE/../bao/homelab-bao" "$t/repo/tools/bao/"
  gitc init -q -b main
  gitc add tools
  gitc commit -q -m fixture
  gitc update-ref refs/remotes/origin/main HEAD
}
files() { find "$t/h" | wc -l | tr -d ' '; }
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
alloutput=""
inst() { # inst [NAME=value ...] -- args: run the fixture's install.sh, output in $out, code in $rc
  rc=0
  out=$(clean "$t/h" "$t/tmp" "$@" 2>&1) || rc=$?
  alloutput+="$out"$'\n'
}
INSTALL=(bash "$t/repo/tools/penpot/install.sh")
P=PI_DESIGN_LAN_PREFIX=192.0.2.

# ---- install: gates refuse before any write
mkrepo
# a decoy repository selected through GIT_DIR must stay untouched while the fixture is built
( nogitvars; GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 command git init -q --bare "$t/decoy" )
snap() { find "$t/decoy" -type f -exec cksum {} + | LC_ALL=C sort; }
decoy_before=$(snap)
GIT_DIR="$t/decoy" GIT_WORK_TREE="$t/decoy" GIT_INDEX_FILE="$t/decoy/index" mkrepo
[[ $(snap) == "$decoy_before" && $(gitc rev-parse --git-dir) == .git && -n $(gitc rev-parse HEAD) ]] && ok "fixture git ignores repository-selecting variables (decoy unchanged)" || bad "decoy repository touched or fixture not built"
fresh
before=$(files)
touch "$t/repo/untracked"
inst $P -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'FAIL source not clean main'* && $(files) == "$before" ]] && ok "install: dirty tree refused, nothing written" || bad "install dirty: rc=$rc $out"
rm "$t/repo/untracked"
gitc commit -q --allow-empty -m extra
inst $P -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'FAIL source not clean main'* && $(files) == "$before" ]] && ok "install: HEAD != origin/main refused, nothing written" || bad "install head: rc=$rc $out"
gitc update-ref refs/remotes/origin/main HEAD
for v in "" "PI_DESIGN_LAN_PREFIX=192.0.2" "PI_DESIGN_LAN_PREFIX=abc." "PI_DESIGN_LAN_PREFIX=300.1." "PI_DESIGN_LAN_PREFIX=1.2.3.4."; do
  inst ${v:+"$v"} -- "${INSTALL[@]}"
  [[ $rc != 0 && $out == *FAIL* && $(files) == "$before" ]] && ok "install: prefix '${v#*=}' refused, nothing written" || bad "install prefix '$v': rc=$rc $out"
done
mkdir -p "$t/repo/x" "$t/h/.local"
ln -s "$t/repo/x" "$t/h/.local/bin"
inst $P -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'inside checkout'* && -z $(ls -A "$t/repo/x") ]] && ok "install: ~/.local/bin inside the checkout refused" || bad "install bin link: rc=$rc $out"
rm "$t/h/.local/bin"
ln -s "$t/repo/x" "$t/h/.local/state"
inst $P -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'inside checkout'* && -z $(ls -A "$t/repo/x") ]] && ok "install: backup dir inside the checkout refused" || bad "install state link: rc=$rc $out"
rm "$t/h/.local/state"
inst $P "TMPDIR=$t/repo" -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'FAIL scratch inside checkout'* && -z $(gitc status --porcelain) ]] && ok "install: scratch inside the checkout refused, tree still clean" || bad "install scratch: rc=$rc $out"

# ---- install: dry run, real run, same, changed
fresh
before=$(files)
inst $P -- "${INSTALL[@]}" --dry-run
[[ $rc == 0 && $(grep -c '^PLAN install ' <<<"$out") == 4 && $(grep -vc '^PLAN ' <<<"$out") == 0 && $(files) == "$before" && -z $(ls -A "$t/tmp") ]] && ok "install --dry-run: 4 PLAN lines only, nothing written, scratch removed" || bad "install dry-run: rc=$rc $out"
inst $P "PI_CODING_AGENT_DIR=$t/h/nope/../../repo/x" -- "${INSTALL[@]}"
[[ $rc != 0 && $out == *'FAIL target unresolvable'* && $(files) == "$before" ]] && ok "install: a .. component in a missing target path refused, nothing written" || bad "install dotdot: rc=$rc $out"
inst $P -- "${INSTALL[@]}"
B=$t/h/.local/bin
X=$t/h/.pi/agent/extensions/penpot-export.ts
[[ $rc == 0 && $(grep -c '^OK install ' <<<"$out") == 4 && $(mode "$B/penpot-export") == 700 && $(mode "$B/pi-design") == 700 && $(mode "$B/homelab-bao") == 700 && $(mode "$X") == 600 ]] && ok "install: 4 files, modes 700/700/700/600" || bad "install real: rc=$rc $out"
cmp -s "$B/penpot-export" "$t/repo/tools/penpot/penpot-export" && cmp -s "$B/homelab-bao" "$t/repo/tools/bao/homelab-bao" && cmp -s "$X" "$t/repo/tools/penpot/penpot-export.ts" && ok "install: exporter, helper and extension are verbatim copies" || bad "install cmp"
[[ $(grep -c '@[A-Z_]*@' "$B/pi-design" || true) == 0 && $(grep -c "^LAN_PREFIX='192.0.2.'" "$B/pi-design" || true) == 1 ]] && ok "install: the launcher is rendered, no placeholder left" || bad "install render"
inst $P -- "${INSTALL[@]}"
[[ $rc == 0 && $(grep -c '^OK same ' <<<"$out") == 4 && ! -e $t/h/.local/state ]] && ok "install: second run 4x OK same, no backup" || bad "install same: rc=$rc $out"
inst $P -- "${INSTALL[@]}" --dry-run
[[ $rc == 0 && $(grep -c '^PLAN keep ' <<<"$out") == 4 && $(grep -vc '^PLAN ' <<<"$out") == 0 ]] && ok "install --dry-run: unchanged targets print PLAN keep" || bad "install dry-run keep: rc=$rc $out"
chmod 755 "$B/pi-design"
inst $P -- "${INSTALL[@]}"
[[ $rc == 0 && $(grep -c '^OK same ' <<<"$out") == 3 && $(grep -c '^OK install pi-design ' <<<"$out") == 1 && $(mode "$B/pi-design") == 700 ]] \
  && ok "install: equal content with a wrong mode is replaced with the right mode" || bad "install mode: rc=$rc $out"
rm -rf "$t/h/.local/state"
echo "# changed" >> "$B/penpot-export"
inst $P -- "${INSTALL[@]}"
bk=$(find "$t/h/.local/state/penpot-tools" -type f | wc -l | tr -d ' ')
[[ $rc == 0 && $bk == 1 && $(grep -c '^OK install penpot-export old=' <<<"$out") == 1 && $(mode "$t/h/.local/state/penpot-tools") == 700 \
  && $(mode "$(find "$t/h/.local/state/penpot-tools" -type f)") == 600 ]] && ok "install: a changed target is backed up (0600 in a 0700 dir) and replaced" || bad "install changed: rc=$rc bk=$bk $out"
# two installs in the same second keep both backups; a planted link at a backup name is not followed (the stub date fixes the stamp)
mkdir -p "$t/fakebin"
printf '#!/bin/sh\necho 20000101T000000Z\n' > "$t/fakebin/date"
chmod 755 "$t/fakebin/date"
FP=PATH=$t/fakebin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
echo "# one" >> "$B/penpot-export"
inst $P "$FP" -- "${INSTALL[@]}"
echo "# two" >> "$B/penpot-export"
inst $P "$FP" -- "${INSTALL[@]}"
[[ $(find "$t/h/.local/state/penpot-tools" -name 'penpot-export.20000101T000000Z.*' | wc -l | tr -d ' ') == 2 ]] && ok "install: two installs in the same second keep both backups" || bad "install same-second backups: $out"
printf keep > "$t/victim"
ln -s "$t/victim" "$t/h/.local/state/penpot-tools/homelab-bao.20000101T000000Z"
echo "# three" >> "$B/homelab-bao"
inst $P "$FP" -- "${INSTALL[@]}"
[[ $rc == 0 && $(cat "$t/victim") == keep && $(find "$t/h/.local/state/penpot-tools" -name 'homelab-bao.20000101T000000Z.*' | wc -l | tr -d ' ') == 1 ]] && ok "install: a planted link at a backup name is not followed" || bad "install backup link: rc=$rc $out"
[[ $(grep -c '192\.0\.2\|/' <<<"$alloutput" || true) == 0 && $alloutput != *"$t"* ]] && ok "install: no output line holds the prefix or a path" || bad "install output has a value or a path"

# ---- launcher, installed copy in the temporary home, stub helper, fake resolver
inst $P -- "${INSTALL[@]}"
cp "$HERE/test/stub-bao" "$B/homelab-bao"
{ echo "#!$PY"; cat "$HERE/test/stub-python3"; } > "$B/python3"
chmod 700 "$B/homelab-bao" "$B/python3"
pd() { # pd <dns answers as JSON> [NAME=value ...]: run the installed launcher; stdout in $lo, stderr in $le, code in $rc
  rm -f "$t/h/bao-calls.log" "$t/h/fake-python.log"
  printf '%s' "$1" > "$t/h/fake-dns.json"
  shift
  rc=0
  clean "$t/h" "$t/tmp" "$@" -- bash "$B/pi-design" --x > "$t/lo" 2> "$t/le" || rc=$?
  lo=$(cat "$t/lo")
  le=$(cat "$t/le")
}
pd '["v4 192.0.2.10"]'
[[ $rc == 0 && $(sed -n 1p "$t/h/bao-calls.log") == "self=$B/homelab-bao" && $(sed -n 2p "$t/h/bao-calls.log") == "argv=status" \
  && $(sed -n 4p "$t/h/bao-calls.log") == "argv=run penpot-mcp -- $t/h/.pi/agent/bin/pi --x" ]] && ok "launcher: all addresses in the prefix: status, then run penpot-mcp -- pi" || bad "launcher accept: rc=$rc $le"
[[ $(cat "$t/h/fake-python.log") == "host=penpot.chill-town.de" ]] && ok "launcher: the host is passed as an argument" || bad "launcher host argument"
for a in '["v4 192.0.2.10", "v6 2001:db8::10"]' '["v6 2001:db8::10"]' '["v4 198.51.100.7"]' '["v4 192.0.2.10", "v4 198.51.100.7"]' '"gaierror"' '[]'; do
  pd "$a"
  [[ $rc == 1 && -z $lo && ! -s $t/h/bao-calls.log && $le == *'does not resolve into the configured prefix'* && $le != *192.0.2* && $le != *198.51.100* && $le != *2001:db8* ]] \
    && ok "launcher: refused for $a" || bad "launcher refuse $a: rc=$rc $lo $le"
done
pd '["v4 192.0.2.10"]' STUB_STATUS_FAIL=1 STUB_LOGIN_FAIL=1
[[ $rc == 1 && $le == *'FAIL login did not complete'* ]] && ok "launcher: status and login failing: FAIL" || bad "launcher login fail: rc=$rc $le"
rc=0
out=$(clean "$t/h" "$t/tmp" -- bash "$t/repo/tools/penpot/pi-design" 2>&1) || rc=$?
[[ $rc == 1 && $out == *'FAIL not installed'* ]] && ok "launcher: the unrendered repo copy refuses to start" || bad "launcher unrendered: rc=$rc $out"

# ---- exporter against the fake server
sub() { # sub <name> <home> <command ...>: a sub-test that prints ok/FAIL lines
  local name=$1 home=$2
  shift 2
  rc=0
  out=$(clean "$home" "$t/tmp" PYTHONDONTWRITEBYTECODE=1 PENPOT_TEST_OTHER=1 -- "$@" 2>&1) || rc=$?
  echo "$out"
  if [[ $rc == 0 && $out != *$'\nFAIL'* && $out != FAIL* ]]; then ok "$name"; else bad "$name: rc=$rc"; fi
}
fresh
sub "exporter test" "$t/h" "$PY" "$HERE/test/test-export.py"

# ---- extension
if [[ -z $NODE ]]; then
  skip "extension test: node not found"
else
  fresh
  sub "extension test" "$t/h" "$NODE" "$HERE/test/extension.test.mjs"
  [[ $out != skip* && $out != *$'\nskip'* ]] || skip "extension test: node too old"
fi

# ---- shellcheck
if command -v shellcheck >/dev/null; then
  shellcheck "$HERE/pi-design" "$HERE/install.sh" "$HERE/test-penpot.sh" "$HERE/test/stub-bao" && ok "shellcheck: launcher, installer, runner, stub" || bad "shellcheck"
else
  skip "shellcheck not installed"
fi

# ---- the real install targets of this machine were not touched
[[ $(realsha) == "$real_before" ]] && ok "real targets unchanged (4)" || bad "real targets changed"

if ((fails)); then echo "test-penpot: $fails FAILED"; exit 1; fi
echo "test-penpot OK"
