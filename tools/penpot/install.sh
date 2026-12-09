#!/usr/bin/env bash
# install.sh [--dry-run]: install the Penpot workstation tools from this checkout.
#   penpot-export, pi-design, homelab-bao -> ~/.local/bin (0700);  penpot-export.ts -> <pi agent dir>/extensions (0600)
# pi-design is rendered: the one value written into the installed copy is the address prefix, from the environment.
# Inputs (any other variable is ignored):
#   PI_DESIGN_LAN_PREFIX   required, also for --dry-run: one to three decimal octets and a trailing dot (for example 198.51.100.)
#   PI_CODING_AGENT_DIR    optional, default $HOME/.pi/agent
# Run only from your own clone; the source gate catches mistakes, not tampering.
# Gates before the first write: clean tree with HEAD equal to origin/main (no fetch), no target and no scratch directory inside the
# checkout. Output: labels and 12-hex sha256 only, never a path or the prefix.
#   PLAN install <label> old=<sha12|none> new=<sha12>   what would change (all that --dry-run prints)
#   PLAN keep <label>                                   (--dry-run) content, file type and mode already as wanted
#   OK install <label> old=<sha12|none> new=<sha12>     replaced; the old file is kept as ~/.local/state/penpot-tools/<label>.<UTC>.<suffix>
#   OK same <label>                                     already as wanted (same content, a regular file, the right mode), untouched
#   FAIL <reason> [<label>]
# Each file is replaced atomically, the set is not: a failure at file k leaves files 1..k-1 replaced (their OK lines and backups
# exist) and the rest untouched. Rollback: copy each backup of this run back over its target (content only: set the old mode by hand)
# and remove targets whose line said old=none.
set -euo pipefail

# raw tool messages could carry a path: stderr goes to /dev/null, only our own lines go to fd 3
exec 3>&2 2>/dev/null
failed=0 scratch="" cur=""
fail() { failed=1; echo "FAIL $*" >&3; exit 1; }
trap 'fail "unexpected error"' ERR
# one EXIT trap: clean up, and never leave without a FAIL line when the exit code is not 0
on_exit() {
  local code=$?
  [[ $code == 0 || $failed == 1 ]] || echo "FAIL unexpected exit" >&3 || true
  [[ -z $scratch ]] || rm -rf "$scratch" || true
  [[ -z $cur ]] || rm -f "$cur" || true
}
trap on_exit EXIT
sha12() { { shasum -a 256 "$1" || sha256sum "$1"; } | cut -c1-12; }
mode() { stat -c %a "$1" || stat -f %Lp "$1"; }

dry=0
case ${1:-} in
  --dry-run) dry=1 ;;
  "") ;;
  *) fail "usage: install.sh [--dry-run]" ;;
esac
[[ $# -le 1 ]] || fail "usage: install.sh [--dry-run]"

# I1 inputs
oct='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
prefix=${PI_DESIGN_LAN_PREFIX:-}
[[ $prefix =~ ^${oct}(\.${oct}){0,2}\.$ ]] || fail "PI_DESIGN_LAN_PREFIX missing or not like 198.51.100."
[[ ${HOME:-} == /* && -d $HOME ]] || fail "HOME is not an absolute directory"
agent=${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}
[[ $agent == /* ]] || fail "PI_CODING_AGENT_DIR is not absolute"

# I2 source gate
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null) || fail "source not clean main"
root=$(cd "$root" && pwd -P)
[[ -z $(git -C "$root" -c core.fsmonitor=false status --porcelain 2>/dev/null || echo x) ]] || fail "source not clean main"
head=$(git -C "$root" rev-parse HEAD 2>/dev/null) || fail "source not clean main"
[[ $head == "$(git -C "$root" rev-parse refs/remotes/origin/main 2>/dev/null)" ]] || fail "source not clean main"

# I3 targets: label|source|target|mode
state="$HOME/.local/state/penpot-tools"
labels=(penpot-export pi-design homelab-bao extension)
srcs=("$here/penpot-export" "$here/pi-design" "$root/tools/bao/homelab-bao" "$here/penpot-export.ts")
dsts=("$HOME/.local/bin/penpot-export" "$HOME/.local/bin/pi-design" "$HOME/.local/bin/homelab-bao" "$agent/extensions/penpot-export.ts")
modes=(700 700 700 600)

# realpath of a path whose tail may not exist yet (nearest existing parent, symlinks followed)
rp() {
  local p=$1 rest=""
  while [[ ! -e $p ]]; do
    [[ ! -L $p && ${p##*/} != .. ]] || return 1
    rest="/${p##*/}$rest"
    p=${p%/*}
    [[ -n $p ]] || p=/
  done
  p=$(cd -P "$p" && pwd -P) || return 1
  echo "${p%/}$rest"
}
inside() { [[ $1 == "$root" || $1 == "$root"/* ]]; }

# I4 path gate
for i in "${!labels[@]}"; do
  [[ -f ${srcs[$i]} && ! -L ${srcs[$i]} ]] || fail "source missing" "${labels[$i]}"
  d=$(rp "$(dirname "${dsts[$i]}")") || fail "target unresolvable" "${labels[$i]}"
  ! inside "$d" || fail "target ${labels[$i]} inside checkout"
  [[ ! -e ${dsts[$i]} || ( -f ${dsts[$i]} || -L ${dsts[$i]} ) ]] || fail "target not a file" "${labels[$i]}"
done
d=$(rp "$state") || fail "backup dir unresolvable"
! inside "$d" || fail "target backup dir inside checkout"

# I5 scratch gate, then render under umask 077
tmpbase=$(rp "${TMPDIR:-/tmp}") || fail "scratch unresolvable"
! inside "$tmpbase" || fail "scratch inside checkout"
umask 077
scratch=$(mktemp -d "$tmpbase/penpot-install.XXXXXX")
sed "s/@LAN_PREFIX@/$prefix/" "$here/pi-design" > "$scratch/pi-design"
[[ $(grep -c '@[A-Z_]*@' "$scratch/pi-design" || true) == 0 ]] || fail "render left a placeholder"
srcs[1]=$scratch/pi-design

# plan lines
todo=()
for i in "${!labels[@]}"; do
  new=$(sha12 "${srcs[$i]}")
  old=none
  [[ ! -e ${dsts[$i]} ]] || old=$(sha12 "${dsts[$i]}")
  if [[ $old == "$new" && -f ${dsts[$i]} && ! -L ${dsts[$i]} && $(mode "${dsts[$i]}") == "${modes[$i]}" ]]; then
    if [[ $dry == 1 ]]; then echo "PLAN keep ${labels[$i]}"; else echo "OK same ${labels[$i]}"; fi
  else
    echo "PLAN install ${labels[$i]} old=$old new=$new"
    todo+=("$i")
  fi
done
[[ $dry == 0 ]] || exit 0

# I7 file by file: backup (when differing) -> temp file in the target dir -> chmod -> mv -f
stamp=$(date -u +%Y%m%dT%H%M%SZ)
for i in ${todo[@]+"${todo[@]}"}; do
  l=${labels[$i]} dst=${dsts[$i]}
  old=none
  if [[ -e $dst ]]; then
    old=$(sha12 "$dst")
    mkdir -p "$state"
    chmod 700 "$state"
    # a new exclusive file: never an existing name, never written through a link
    bk=$(mktemp "$state/$l.$stamp.XXXXXX")
    cat "$dst" > "$bk"
  fi
  mkdir -p "$(dirname "$dst")"
  cur=$(mktemp "$(dirname "$dst")/.penpot-install.XXXXXX")
  cat "${srcs[$i]}" > "$cur"
  chmod "${modes[$i]}" "$cur"
  mv -f "$cur" "$dst"
  cur=""
  echo "OK install $l old=$old new=$(sha12 "$dst")"
done
