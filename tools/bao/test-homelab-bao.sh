#!/usr/bin/env bash
# Self-test of tools/bao/homelab-bao against a stub `bao` (test/stub-bao): canary values in every position must never reach stdout, stderr,
# the arguments of any call, or a file left behind; the probe command sees the variables and nothing else of the store.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$PWD
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
t=$(mktemp -d "${TMPDIR:-/tmp}/test-hbao.XXXXXX")
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/state" "$t/home" "$t/tmp"
# canaries are built at run time (no literal that looks like a credential in this file)
Q=$(printf 'q%.0s' 1 2 3 4 5 6 7 8)
C1="canary-one-$Q"
C2="canary-two-$Q"
C3="canary-three-$Q"
CT="canary-entered-$Q"
export STUB_DIR=$t/state STUB_TOKEN_SUFFIX="canary-bao-session-$Q"
export HOMELAB_BAO_TEST=1 HOMELAB_BAO_BIN=$HERE/test/stub-bao HOMELAB_BAO_ADDR=https://bao.example.invalid HOMELAB_BAO_HOME=$t/home/cache TMPDIR=$t/tmp
H=$HERE/homelab-bao
hb() { rc=0; out=$("$H" "$@" 2>&1 </dev/null) || rc=$?; }
reqs() { cat "$t/state/requests.log" 2>/dev/null || true; }
seed() { # seed <entry> <field> <value>: an entry of the stub store (value from the environment of this one python process)
  SV=$3 python3 - "$t/state/state.json" "$1" "$2" <<'PYX'
import json, os, sys
p, entry, field = sys.argv[1:]
try:
    s = json.load(open(p))
except OSError:
    s = {"tk": None, "ttl": 3600, "revoked": False, "kv": {}, "versions": {}}
s["kv"].setdefault("agents/pi/" + entry, {})[field] = os.environ["SV"]
json.dump(s, open(p, "w"))
PYX
}
nottty() { python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"; }
leftovers() { [[ -z $(ls -A "$t/tmp") ]]; }

seed ghcr GHCR_PULL_TOKEN "$C1"
seed door-scan DOOR_SCAN_TARGET "$C2"
seed door-scan DOOR_SCAN_SSH_KEY "$C3"
seed wiki-pi WIKI_TOKEN "$C1"

# ---- no login: every reading mode says so and reads nothing else
for m in status names "run ghcr -- true" "check ghcr"; do
  # shellcheck disable=SC2086
  hb $m
  [[ $rc != 0 && $out == *'FAIL login needed'* ]] && ok "no login: '$m' prints FAIL login needed" || bad "no login $m: rc=$rc $out"
done

# ---- login
hb login
[[ $rc == 0 && $out == *'OK login ttl=3600s'* && $out != *"$STUB_TOKEN_SUFFIX"* ]] && ok "login: OK with the time to live, no token in the output" || bad "login: rc=$rc $out"
[[ $(stat -f %Lp "$HOMELAB_BAO_HOME/token" 2>/dev/null || stat -c %a "$HOMELAB_BAO_HOME/token") == 600 && $(stat -f %Lp "$HOMELAB_BAO_HOME" 2>/dev/null || stat -c %a "$HOMELAB_BAO_HOME") == 700 ]] && ok "the token file is 0600 in a 0700 directory" || bad "token modes"
STUB_LOGIN_FAIL=1 hb login
[[ $rc != 0 && $out == *'FAIL login did not complete'* ]] && ok "a login that does not complete: FAIL, the old token file stays valid" || bad "login fail: rc=$rc $out"

# ---- status, names, check
hb status
[[ $rc == 0 && $out == 'OK status policies=agents-read,apps-create,default ttl=3600s renewable=true' ]] && ok "status: the three policies and the time left, no token" || bad "status: rc=$rc $out"
python3 - "$t/state/state.json" <<'PYX'
import json, sys
s = json.load(open(sys.argv[1]))
s["ttl"] = 600
json.dump(s, open(sys.argv[1], "w"))
PYX
hb status
[[ $rc == 0 && $out == *'ttl=3600s'* && $(reqs) == *RENEW* ]] && ok "status renews a token with less than 15 minutes left" || bad "renew: rc=$rc $out"
hb names
[[ $rc == 0 && $out == $'door-scan\nghcr\nwiki-pi' ]] && ok "names: the entry names only" || bad "names: rc=$rc $out"
hb check door-scan
[[ $rc == 0 && $out == 'OK check door-scan fields=DOOR_SCAN_SSH_KEY,DOOR_SCAN_TARGET version=1' && $out != *"$C2"* && $out != *"$C3"* ]] && ok "check: field names and the version, no value" || bad "check: rc=$rc $out"
hb check 'Bad Name'
[[ $rc != 0 && $out == *'FAIL entry'* ]] && ok "check: an entry name outside the pattern is refused" || bad "check name: $out"

# ---- run: the probe sees the variables, nothing else; no canary in output, argv, files
cat >"$t/probe.sh" <<'PROBE'
#!/bin/sh
# prints lengths and presence only
printf 'ghcr=%s ' "$(printf '%s' "$GHCR_PULL_TOKEN" | wc -c | tr -d ' ')"
printf 'target=%s ' "$(printf '%s' "$DOOR_SCAN_TARGET" | wc -c | tr -d ' ')"
printf 'baovars=%s ' "$(env | grep -c '^BAO_' || true)"
printf 'wiki=%s\n' "$(printf '%s' "${WIKI_TOKEN-}" | wc -c | tr -d ' ')"
PROBE
chmod +x "$t/probe.sh"
hb run ghcr,door-scan -- "$t/probe.sh"
[[ $rc == 0 && $out == "ghcr=${#C1} target=${#C2} baovars=0 wiki=0" ]] && ok "run: the probe sees the variables of its entries only, no BAO_ variable, no other entry" || bad "run: rc=$rc $out"
hb run wiki-pi -- "$t/probe.sh"
[[ $out == *"wiki=${#C1}"* ]] && ok "run: an entry's own field (the wiki key) reaches the command" || bad "run wiki: $out"
# a command whose stdout shows the value proves nothing is filtered by the helper itself; the helper prints nothing of its own
hb run ghcr -- true
[[ $rc == 0 && -z $out ]] && ok "run: the helper adds no output of its own" || bad "run quiet: rc=$rc $out"
hb run ghcr,missing -- true
[[ $rc != 0 && $out != OK* ]] && ok "run: an entry that cannot be read runs nothing" || bad "run missing: rc=$rc $out"
for f in BASH_ENV PATH LD_PRELOAD git-token GIT_ASKPASS BAO_TOKEN; do
  seed danger "$f" "$C1"
  rm -f "$t/ran"
  hb run danger -- touch "$t/ran"
  [[ $rc != 0 && $out == "FAIL field $f" && ! -e $t/ran ]] && ok "run: field '$f' is refused (FAIL field), nothing executes" || bad "danger $f: rc=$rc $out"
  python3 - "$t/state/state.json" <<'PYX'
import json, sys
s = json.load(open(sys.argv[1]))
s["kv"].pop("agents/pi/danger")
json.dump(s, open(sys.argv[1], "w"))
PYX
done
# no canary anywhere
hb check ghcr
for c in "$C1" "$C2" "$C3" "$STUB_TOKEN_SUFFIX"; do
  if grep -rqF -- "$c" "$t/state/argv.log" "$t/tmp" "$t/home" 2>/dev/null; then
    case $c in "$STUB_TOKEN_SUFFIX") [[ $(grep -rlF -- "$c" "$t/home" "$t/tmp" "$t/state/argv.log" 2>/dev/null | tr '\n' ' ') == "$t/home/cache/token " ]] || bad "a canary outside the token file ($c)" ;; *) bad "a value in a call's arguments or a leftover file ($c)" ;; esac
  fi
done
ok "no value in the arguments of any bao call, no temp file left; the session token only in its own 0600 file"
leftovers && ok "no temp directory left after run, check and login" || bad "temp left"

# ---- put-generated: path rules, dry-run, create only
before=$(reqs | wc -l | tr -d ' ')
for badapp in '../platform' 'Foo' 'a/b' 'agents' ''; do
  hb put-generated "$badapp" value k
  [[ $rc != 0 && $out == "FAIL app $badapp" ]] && ok "put-generated app '$badapp': FAIL app, no request" || bad "put app '$badapp': rc=$rc $out"
done
hb put-generated canary 'a/b' k
[[ $rc != 0 && $out == 'FAIL name a/b' ]] && ok "put-generated name 'a/b': FAIL name" || bad "put name: $out"
[[ $(reqs | wc -l | tr -d ' ') == "$before" ]] && ok "refused paths sent no request" || bad "request sent for a bad path"
hb put-generated --dry-run canary value value
[[ $rc == 0 && $out == 'PLAN create secret/apps/canary/value keys=1' && $(reqs | wc -l | tr -d ' ') == "$before" ]] && leftovers && ok "put-generated --dry-run: PLAN create … keys=1, the request log is unchanged, no temp file" || bad "dry-run: rc=$rc $out"
hb put-generated canary value value other
[[ $rc == 0 && $out == 'OK put secret/apps/canary/value keys=2' ]] && ok "put-generated: created with two random values" || bad "put: rc=$rc $out"
python3 - "$t/state/state.json" <<'PYX' >"$t/put.chk"
import json, re, sys
s = json.load(open(sys.argv[1]))
d = s["kv"]["apps/canary/value"]
print(sorted(d), all(re.fullmatch(r"[0-9a-f]{64}", v) for v in d.values()), len(set(d.values())))
PYX
[[ $(cat "$t/put.chk") == "['other', 'value'] True 2" ]] && ok "the stored values are 32 random bytes in hex, different per key" || bad "stored values: $(cat "$t/put.chk")"
hb put-generated canary value value
[[ $rc != 0 && $out == 'FAIL exists or denied' ]] && ok "a second write of the same path: FAIL exists or denied" || bad "second put: rc=$rc $out"
[[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["versions"]["apps/canary/value"])' "$t/state/state.json") == 1 ]] && ok "the stored version is unchanged" || bad "version changed"
grep -qE '^write secret/data/apps/canary/value @' "$t/state/argv.log" && ! grep -qE 'canary-|[0-9a-f]{64}' <(grep '^write' "$t/state/argv.log" | sed 's#@[^ ]*#@FILE#') && ok "the write names a file, no value in its arguments" || bad "write argv"
leftovers && ok "no temp file left after the writes" || bad "temp left after put"

# ---- put-entered
hb put-entered canary typed key
[[ $rc != 0 ]] && ok "put-entered with extra keys: usage FAIL" || bad "entered usage"
rc=0
out=$(nottty "$H" put-entered canary typed key 2>&1 <<<"$CT") || rc=$?
[[ $rc != 0 && $out == 'FAIL terminal needed' ]] && ok "put-entered without a terminal (a pipe, no controlling terminal): FAIL terminal needed" || bad "terminal: rc=$rc $out"
! grep -q 'apps/canary/typed' "$t/state/requests.log" && ok "nothing was written without a terminal" || bad "written without terminal"
printf '%s\n' "$CT" >"$t/tty.in"
hb put-entered --dry-run canary typed key
[[ $rc == 0 && $out == 'PLAN create secret/apps/canary/typed keys=1' ]] && ok "put-entered --dry-run reads nothing and prints PLAN" || bad "entered dry-run: $out"
HOMELAB_BAO_TTY=$t/tty.in hb put-entered canary typed key
[[ $rc == 0 && $out == 'OK put secret/apps/canary/typed keys=1' && $out != *"$CT"* ]] && ok "put-entered: the typed value is stored, never printed" || bad "entered: rc=$rc $out"
[[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["kv"]["apps/canary/typed"]["key"])' "$t/state/state.json") == "$CT" ]] && ok "the stored value equals the typed one" || bad "entered value"
grep -qF -- "$CT" "$t/state/argv.log" && bad "entered value in argv" || ok "the entered value is in no call's arguments"
leftovers && ok "no temp file left after put-entered" || bad "temp left after entered"

# ---- put-entered --multiline: one PEM block from --file or a regular-file redirect (M1-M16); single-line refusal of a pasted block (P1-P4)
# fixtures are built at run time; the label never contains the words a scanner looks for
LBL="TEST BLOCK"
mkpem() { python3 -I -c 'import base64, os, sys
n, l = int(sys.argv[1]), sys.argv[2]
sys.stdout.write("-----BEGIN %s-----\n" % l)
for _ in range(n):
    sys.stdout.write(base64.b64encode(os.urandom(48)).decode() + "\n")
sys.stdout.write("-----END %s-----\n" % l)' "$@"; }
hbin() { local f=$1; shift; rc=0; out=$("$H" "$@" 2>&1 <"$f") || rc=$?; }
wrote() { grep -qx "WRITE apps/canary/$1" "$t/state/requests.log"; }
stored() { python3 -I -c 'import json, sys; sys.stdout.write(json.load(open(sys.argv[1]))["kv"]["apps/canary/" + sys.argv[2]]["key"])' "$t/state/state.json" "$1"; }
same() { [[ $(stored "$1" | shasum | cut -c1-40) == "$(shasum <"$2" | cut -c1-40)" && $(stored "$1" | wc -c | tr -d ' ') == "$(wc -c <"$2" | tr -d ' ')" ]]; }
refuse() { # refuse <id> <expected output> <name> <text>
  [[ $rc != 0 && $out == "$2" ]] && ! wrote "$3" && leftovers && ok "$1 $4" || bad "$1 $4: rc=$rc $out"
}
mkpem 20 "$LBL" >"$t/a.txt"
mkpem 25 "$LBL" >"$t/b.txt"
printf %s "$(cat "$t/a.txt")" >"$t/nolf.txt"
mkpem 48 "$LBL" >"$t/big.txt"
SRC='FAIL value source: --file <path> or < <path>'
n_req=$(reqs | wc -l | tr -d ' ')
hbin /dev/null put-entered --dry-run --multiline canary m1 key
r1=$out
hbin /dev/null put-entered --dry-run --multiline --file "$t/missing" canary m1 key
[[ $rc == 0 && $r1 == 'PLAN create secret/apps/canary/m1 keys=1' && $out == "$r1" && $(reqs | wc -l | tr -d ' ') == "$n_req" ]] && leftovers && ok "M1 --multiline --dry-run: PLAN only, nothing read, no request" || bad "M1: rc=$rc $r1 $out"
hbin "$t/a.txt" put-entered --multiline canary pem key
[[ $rc == 0 && $out == 'OK put secret/apps/canary/pem keys=1' ]] && same pem "$t/a.txt" && leftovers && ok "M2 stdin redirect: stored byte-equal, final newline kept" || bad "M2: rc=$rc $out"
hb put-entered --multiline --file "$t/nolf.txt" canary pem3 key
[[ $rc == 0 && $out == 'OK put secret/apps/canary/pem3 keys=1' ]] && same pem3 "$t/nolf.txt" && leftovers && ok "M3 --file without a final newline: stored byte-equal, none added" || bad "M3: rc=$rc $out"
hbin "$t/b.txt" put-entered --multiline --file "$t/a.txt" canary pem4 key
[[ $rc == 0 && $out == 'OK put secret/apps/canary/pem4 keys=1' ]] && same pem4 "$t/a.txt" && leftovers && ok "M4 --file wins over stdin" || bad "M4: rc=$rc $out"
# a pty runs <cmd> with <scenario> input: transcript, then PIECE=1 when a 16-character piece of a body line was echoed
cat >"$t/pty.py" <<'PYX'
import os, pty, select, sys, time
scen, fix, cmd = sys.argv[1:4]
data = open(fix, "rb").read()
t0 = time.time()
dl = t0 + 60
pid, fd = pty.fork()
if pid == 0:
    os.execvp("sh", ["sh", "-c", cmd])
os.set_blocking(fd, False)
buf = b""
eof = False
def pump(t):
    global buf, eof
    if eof:
        time.sleep(t)
        return
    if select.select([fd], [], [], t)[0]:
        try:
            c = os.read(fd, 65536)
        except BlockingIOError:
            return
        except OSError:
            eof = True
            return
        if c:
            buf += c
        else:
            eof = True
def send(b):
    off = 0
    while off < len(b) and not eof and time.time() < dl:
        r, w, _ = select.select([fd], [fd], [], 0.2)
        if r:
            pump(0)
        if w:
            try:
                off += os.write(fd, b[off:off + 256])
            except BlockingIOError:
                pass
            except OSError:
                return
def wait(s):
    end = time.time() + s
    while time.time() < end:
        pump(0.05)
if scen != "none":
    while b"value for " not in buf and not eof and time.time() < t0 + 10:
        pump(0.1)
    cut = data.index(b"\n", len(data) // 2) + 1
    if scen == "fast":
        send(data)
    elif scen == "ctrlc":
        send(data[:cut])
        wait(0.3)
        send(b"\x03")
    elif scen == "split":
        send(data[:cut])
        wait(2)
        send(data[cut:])
while not eof and time.time() < dl:
    pump(0.2)
try:
    os.kill(pid, 9)
except OSError:
    pass
body = [x for x in data.split(b"\n") if x and b"-----" not in x]
piece = any(x[i:i + 16] in buf for x in body for i in range(len(x) - 15))
sys.stdout.buffer.write(buf.replace(b"\r", b""))
print("PIECE=%d" % piece)
PYX
pty() { # pty <scenario> <fixture> <command line run by sh>
  H=$H python3 -I "$t/pty.py" "$1" "$2" "$3"
}
TAIL='echo rc=$?; bash -c "if IFS= read -r -t 1 x; then echo LEFT; else echo EMPTY; fi"; stty -a'
echo_on() { grep -Eq '(^| )echo( |$)' <<<"$1" && ! grep -Eq '(^| )-echo( |$)' <<<"$1"; }
: >"$t/none"
# shellcheck disable=SC2016
tr=$(pty none "$t/none" '"$H" put-entered --multiline canary tty key; echo rc=$?')
[[ $tr == *"$SRC"* && $tr != *'value for'* ]] && ! wrote tty && leftovers && ok "M5 a terminal on stdin: FAIL value source, no prompt, nothing written" || bad "M5: $tr"
rc=0
out=$(printf '%s\n' "$CT" | "$H" put-entered --multiline canary m6 key 2>&1) || rc=$?
refuse M6 "$SRC" m6 "a pipe on stdin is refused"
rc=0
out=$(nottty "$H" put-entered --multiline canary m7 key 2>&1 </dev/null) || rc=$?
refuse M7 "$SRC" m7 "/dev/null on stdin is refused"
NF='FAIL file not a readable regular file'
hb put-entered --multiline --file "$t/missing" canary m8a key
refuse M8 "$NF" m8a "--file missing"
hb put-entered --multiline --file "$t" canary m8b key
refuse M8 "$NF" m8b "--file a directory"
mkfifo "$t/fifo"
hb put-entered --multiline --file "$t/fifo" canary m8c key
refuse M8 "$NF" m8c "--file a FIFO"
if [[ $(id -u) != 0 ]]; then
  cp "$t/a.txt" "$t/mode0.txt"
  chmod 000 "$t/mode0.txt"
  hb put-entered --multiline --file "$t/mode0.txt" canary m8d key
  refuse M8 "$NF" m8d "--file mode 000"
fi
rc=0
out=$(printf x | "$H" put-entered --multiline --file /dev/stdin canary m8e key 2>&1) || rc=$?
refuse M8 "$NF" m8e "--file /dev/stdin on a pipe"
rc=0
out=$("$H" put-entered --multiline --file <(printf x) canary m8f key 2>&1 </dev/null) || rc=$?
refuse M8 "$NF" m8f "--file a process substitution"
: >"$t/empty.txt"
hb put-entered --multiline --file "$t/empty.txt" canary m9 key
refuse M9 'FAIL empty value' m9 "an empty file"
head -c 16385 /dev/zero | tr '\0' A >"$t/over.txt"
hb put-entered --multiline --file "$t/over.txt" canary m10 key
refuse M10 'FAIL value over 16384 bytes' m10 "16385 bytes"
mkpem 3 "$LBL" >"$t/v.txt"
python3 -I - "$t/v.txt" "$t" <<'PYX'
import sys
d = open(sys.argv[1], "rb").read()
L = d.split(b"\n")[:-1]
v = {
    "nobegin": b"\n".join(L[1:]) + b"\n",
    "endlabel": b"\n".join(L[:-1] + [b"-----END OTHER-----"]) + b"\n",
    "star": b"\n".join([L[0], b"AAAA*AAAA"] + L[2:]) + b"\n",
    "crlf": b"\r\n".join(L) + b"\r\n",
    "after": d + b"trailing\n",
    "two": d + d,
    "ff": b"\n".join([L[0], L[1][:10] + b"\xff" + L[1][11:]] + L[2:]) + b"\n",
    "nul": b"\n".join([L[0], L[1][:10] + b"\x00" + L[1][11:]] + L[2:]) + b"\n",
}
for k, x in v.items():
    open(sys.argv[2] + "/bad-" + k + ".txt", "wb").write(x)
PYX
i=0
for c in nobegin:'pem begin line' endlabel:'pem end line' star:'pem body' crlf:'pem begin line' after:'pem end line' two:'pem body' ff:'pem body' nul:'pem body'; do
  i=$((i + 1))
  hb put-entered --multiline --file "$t/bad-${c%%:*}.txt" canary "m11-$i" key
  refuse M11 "FAIL ${c#*:}" "m11-$i" "bad PEM '${c%%:*}': FAIL ${c#*:}"
done
hbin "$t/b.txt" put-entered --multiline canary pem key
[[ $rc != 0 && $out == 'FAIL exists or denied' && $(grep -cx 'WRITE apps/canary/pem' "$t/state/requests.log") == 2 && $(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["versions"]["apps/canary/pem"])' "$t/state/state.json") == 1 ]] && same pem "$t/a.txt" && leftovers && ok "M12 a second multiline put: FAIL exists or denied, value and version unchanged" || bad "M12: rc=$rc $out"
hb put-entered --file "$t/a.txt" canary m13a key
refuse M13 'FAIL usage: put-entered [--dry-run] [--multiline [--file <path>]] <app> <name> <key>' m13a "--file without --multiline: usage"
hb put-generated --multiline canary m13b key
refuse M13 'FAIL usage: put-generated [--dry-run] <app> <name> <key>...' m13b "put-generated --multiline: usage"
hb put-entered --multiline --file
refuse M13 'FAIL usage: put-entered [--dry-run] [--multiline [--file <path>]] <app> <name> <key>' m13c "--file without a path: usage"
rc=0
out=$("$H" put-entered --multiline --file '' canary m13d key 2>&1 <"$t/a.txt") || rc=$?
refuse M13 'FAIL usage: put-entered [--dry-run] [--multiline [--file <path>]] <app> <name> <key>' m13d "--file with an empty path: usage, no fallback to stdin"
cp "$t/a.txt" "$t/--dry-run"
rc=0
out=$(cd "$t" && "$H" put-entered --multiline --file --dry-run canary m13e key 2>&1 </dev/null) || rc=$?
refuse M13 'FAIL usage: put-entered [--dry-run] [--multiline [--file <path>]] <app> <name> <key>' m13e "--file followed by an option-shaped word: usage"
rm -f "$t/--dry-run"
mkdir "$t/badpy"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" = -I ] && exit 1\nexec "%s" "$@"\n' "$(command -v python3)" >"$t/badpy/python3"
chmod +x "$t/badpy/python3"
rc=0
out=$(PATH="$t/badpy:$PATH" "$H" put-entered --multiline --file "$t/a.txt" canary m16 key 2>&1 </dev/null) || rc=$?
refuse M16 'FAIL pem body' m16 "a crashing PEM check fails closed"
# single-line mode: a pasted block is refused
mkpem 48 "$LBL" >"$t/p.txt"
HOMELAB_BAO_TTY=$t/p.txt hb put-entered canary p1 key
refuse P1 'FAIL use --multiline' p1 "single-line seam: a PEM-shaped first line is refused"
# shellcheck disable=SC2016
CMD='"$H" put-entered canary NAME key; '
chk() { # chk <id> <name> <transcript> <expected word> <text>
  [[ $3 == *'FAIL '* && $3 == *"$4"* && $3 == *PIECE=0* ]] && echo_on "$3" && ! wrote "$2" && leftovers && ok "$1 $5" || bad "$1 $5: $3"
}
tr=$(pty fast "$t/p.txt" "${CMD/NAME/p2}$TAIL")
chk P2 p2 "$tr" 'FAIL use --multiline' "a pasted block at a terminal: refused, rc=1, nothing echoed or left for the shell" && [[ $tr == *rc=1* && $tr == *EMPTY* ]] || bad "P2 rc/EMPTY: $tr"
tr=$(pty ctrlc "$t/p.txt" "trap : INT; ${CMD/NAME/p2b}$TAIL")
[[ $tr == *rc=130* && $tr == *PIECE=0* ]] && echo_on "$tr" && ! wrote p2b && leftovers && ok "P2b Ctrl-C while the block is drained: rc=130, nothing echoed, echo back on" || bad "P2b: $tr"
tr=$(pty split "$t/p.txt" "${CMD/NAME/p2c}$TAIL")
chk P2c p2c "$tr" 'FAIL use --multiline' "second half after 2 s: refused, nothing reaches the shell" && [[ $tr == *rc=1* && $tr == *EMPTY* ]] || bad "P2c rc/EMPTY: $tr"
{ echo; cat "$t/p.txt"; } >"$t/blank.txt"
tr=$(pty fast "$t/blank.txt" "${CMD/NAME/p3}$TAIL")
chk P3 p3 "$tr" 'FAIL empty value' "a blank first line, then a block: FAIL empty value, nothing echoed or left" && [[ $tr == *EMPTY* ]] || bad "P3 EMPTY: $tr"
{ printf '  '; cat "$t/p.txt"; } >"$t/spaces.txt"
tr=$(pty fast "$t/spaces.txt" "${CMD/NAME/p4}$TAIL")
chk P4 p4 "$tr" 'FAIL use --multiline' "leading spaces before the header: refused" && [[ $tr == *EMPTY* ]] || bad "P4 EMPTY: $tr"
cat "$t/p.txt" "$t/b.txt" >"$t/two.txt"
tr=$(pty fast "$t/two.txt" "${CMD/NAME/p5}$TAIL")
chk P5 p5 "$tr" 'FAIL use --multiline' "two blocks pasted at once: refused, nothing echoed or left for the shell" && [[ $tr == *rc=1* && $tr == *EMPTY* ]] || bad "P5 rc/EMPTY: $tr"
sed '1d;$d' "$t/a.txt" "$t/b.txt" "$t/p.txt" >"$t/bodies"
if grep -rqF -f "$t/bodies" "$t/state/argv.log" "$t/tmp" "$t/home"; then bad "M14 a body line in arguments, temp or home"; else ok "M14 no body line in any call's arguments, temp or home"; fi
leftovers && ok "M14 no temp file left after the multiline cases" || bad "M14 temp left"

# ---- an expired token, every mode that needs the store says FAIL login needed after one token lookup, nothing is read or written
python3 - "$t/state/state.json" <<'PYX'
import json, sys
s = json.load(open(sys.argv[1]))
s["ttl"] = 0
json.dump(s, open(sys.argv[1], "w"))
PYX
n_argv=$(wc -l <"$t/state/argv.log")
n_req=$(reqs | wc -l | tr -d ' ')
all=""
for m in status names "check ghcr" "run ghcr -- true" "put-generated canary late k" "put-entered --multiline canary late key"; do
  # shellcheck disable=SC2086
  hb $m
  all+=$out$'\n'
  pre=""
  [[ $m != *--multiline* ]] || pre="M15 "
  [[ $rc != 0 && $out == 'FAIL login needed' ]] && ok "${pre}expired login, '$m' prints FAIL login needed" || bad "expired $m: rc=$rc $out"
done
new_argv=$(tail -n +"$((n_argv + 1))" "$t/state/argv.log")
[[ $new_argv == *'token lookup'* && -z $(grep -vE '^(version|token lookup -format=json)$' <<<"$new_argv" || true) ]] && ok "expired login, the calls are the version and the token lookup only (no read, list, write)" || bad "expired token argv: $new_argv"
[[ $(reqs | wc -l | tr -d ' ') == "$n_req" ]] && ok "expired login, the request log is unchanged" || bad "expired login, a request was served"
[[ $all != *"$STUB_TOKEN_SUFFIX"* ]] && ok "expired login, the token (the lookup's id) is in no output" || bad "token in the output of an expired login"
hb login
hb status
[[ $rc == 0 && $out == *'ttl=3600s'* && $out != *"$STUB_TOKEN_SUFFIX"* ]] && ok "a lookup that returns the token id does not leak it into status" || bad "status after relogin: rc=$rc $out"

# ---- version pin, logout, static rules
STUB_VERSION='OpenBao v2.6.0 (x)' hb status
[[ $rc != 0 && $out == *'FAIL bao 2.7.2 is required'* ]] && ok "another bao version: FAIL (pinned)" || bad "version: rc=$rc $out"
hb logout
[[ $rc == 0 && $out == 'OK logout' && ! -e $HOMELAB_BAO_HOME/token && $(reqs) == *REVOKE* ]] && ok "logout revokes the token and removes the file" || bad "logout: rc=$rc $out"
hb status
[[ $rc != 0 && $out == *'FAIL login needed'* ]] && ok "after logout every mode needs a login again" || bad "after logout: $out"
if grep -nE 'set -x|printenv|cat[[:space:]].*\.env|source[[:space:]].*\.env|\. [^ ]*\.env' "$H" >/dev/null; then bad "tracing, printenv or a .env read in the helper"; else ok "no tracing, no printenv, no .env read"; fi
grep -qE '^umask 077' "$H" && ok "umask 077 at the top" || bad "umask"

[[ $fails -eq 0 ]] && echo "test-homelab-bao OK" || { echo "test-homelab-bao: $fails failure(s)"; exit 1; }
