#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as YOU, in a visible terminal: no part of this script runs
# as root. Only the system's own root-owned commands (snapper,
# limine-snapper-sync, install, mv, rm, limine-mkinitcpio / mkinitcpio) are
# run with sudo, each shown here as it runs.
#
# Only the appledrm `show_notch=` value in /etc/modprobe.d/asahi-notch.conf
# changes; every other line and option in that file is kept as it is.
#
# The option is read at boot from the boot image, so the image is rebuilt;
# before that, a snapshot is taken and added to the boot menu, so the previous
# kernel and boot image stay one menu entry away.
#
# The file is read only after the password and the snapshot, checked again
# just before it is replaced, and replaced atomically (whole old or whole new).
# If the rebuild fails, the change is undone only if the file still holds
# exactly what this script wrote; an edit someone made in between is kept.
#
# `notch.sh --rewrite 0|1 < file` prints what the file would become (no
# privileges, nothing written); it is what the switch itself uses.
set -uo pipefail

conf=/etc/modprobe.d/asahi-notch.conf

# Set show_notch on appledrm's options line, keeping everything else:
# replace an existing value, else add it to the first `options appledrm` line,
# else append a new line.
rewrite() {
  awk -v val="$1" '
    function setopt(line,   n, i, f, out, found) {
      n = split(line, f, /[ \t]+/)
      out = ""; found = 0
      for (i = 1; i <= n; i++) {
        if (f[i] ~ /^show_notch=/) { if (found) continue; f[i] = "show_notch=" val; found = 1 }
        out = out (out == "" ? "" : " ") f[i]
      }
      if (!found) out = out " show_notch=" val
      return out
    }
    !done && $0 ~ /^[ \t]*options[ \t]+appledrm([ \t]|$)/ { print setopt($0); done = 1; next }
    { print }
    END { if (!done) print "options appledrm show_notch=" val }
  '
}

if [[ ${1:-} == --rewrite ]]; then
  [[ ${2:-} == 0 || ${2:-} == 1 ]] || { echo "usage: notch.sh --rewrite 0|1 < file" >&2; exit 2; }
  rewrite "$2"
  exit 0
fi

[[ ${1:-} == 0 || ${1:-} == 1 ]] || { echo "usage: notch.sh 0|1 [request-id]" >&2; exit 2; }
value=$1
# Quick Settings passes an id, and waits for this script to report that
# request "done" before it saves the display's scale or offers a restart.
req=${2:-}
[[ -z $req || $req =~ ^[A-Za-z0-9]{8,40}$ ]] || { echo "bad request id" >&2; exit 2; }

# The outcome goes to the session's private runtime directory (user-owned
# tmpfs), replaced atomically: "<id> running|done|failed <value>".
status_dir=""
if [[ -n ${XDG_RUNTIME_DIR:-} && -d $XDG_RUNTIME_DIR && -O $XDG_RUNTIME_DIR ]]; then
  status_dir=$XDG_RUNTIME_DIR/control-center
  mkdir -p -m 700 -- "$status_dir" || status_dir=""
fi
outcome=failed
set_status() {
  [[ -n $req && -n $status_dir ]] || return 0
  printf '%s %s %s\n' "$req" "$1" "$value" > "$status_dir/.notch-status.$$" &&
    mv -f -- "$status_dir/.notch-status.$$" "$status_dir/notch-status"
}

# One change at a time.
if [[ -n $status_dir ]]; then
  exec 9> "$status_dir/notch.lock"
  if ! flock -n 9; then
    echo "Another notch change is already running; finish that one first." >&2
    set_status failed
    exit 7
  fi
fi

# Temporary files this run created (and only those) are removed on exit, and
# the request is reported failed unless the end was reached.
work=""
staged=()
cleanup() {
  [[ -n $work ]] && rm -rf -- "$work"
  local t
  for t in "${staged[@]}"; do sudo rm -f -- "$t" 2>/dev/null; done
  set_status "$outcome"
}
trap cleanup EXIT
set_status running

if command -v limine-mkinitcpio >/dev/null; then rebuild=(limine-mkinitcpio)
elif command -v mkinitcpio >/dev/null; then rebuild=(mkinitcpio -P)
else echo "No supported boot image tool (limine-mkinitcpio or mkinitcpio)" >&2; exit 3
fi

# Another file setting the same option would make the result depend on load
# order; stop rather than guess.
others=$(grep -lsE '^[[:space:]]*options[[:space:]]+appledrm([[:space:]].*)?[[:space:]]show_notch=' /etc/modprobe.d/*.conf | grep -vxF "$conf" || true)
if [[ -n $others ]]; then
  echo "show_notch is also set in: $others" >&2
  echo "Remove it there first, so only $conf decides." >&2
  exit 5
fi

echo "Notch area: $([[ $value == 1 ]] && echo "full height" || echo "below the notch") (after a restart)"
echo
sudo -v || exit 1

if command -v snapper >/dev/null && sudo snapper -c root list >/dev/null 2>&1; then
  echo "Taking a snapshot first…"
  sudo snapper -c root create -t single -c important -d "Before notch change (Control Center)" || exit 1
  if command -v limine-snapper-sync >/dev/null; then sudo limine-snapper-sync || exit 1; fi
fi

# Read the live file only now, after the password and the snapshot, right
# before changing it.
work=$(mktemp -d) || exit 1
had_old=0
if [[ -e $conf ]]; then
  had_old=1
  cp -- "$conf" "$work/old" || { echo "Could not read $conf" >&2; exit 1; }
else
  : > "$work/old"
fi
rewrite "$value" < "$work/old" > "$work/new" || exit 1

# Is the file still what was read (or still absent)?
unchanged_since_read() {
  if (( had_old )); then cmp -s -- "$work/old" "$conf"; else [[ ! -e $conf ]]; fi
}
# Copy $1 to a new, uniquely named temporary file next to the config
# (".asahi-notch.conf.XXXXXX": hidden and not *.conf, so modprobe never reads
# it); its name is left in $tmp.
stage() {
  tmp=$(sudo mktemp -- "$(dirname -- "$conf")/.$(basename -- "$conf").XXXXXX") || return 1
  staged+=("$tmp")
  sudo install -m 644 -o root -g root -- "$1" "$tmp"
}
# Replace the file atomically with $1: staged next to it, then renamed into
# place, so it only ever holds whole old or whole new contents.
put() {
  stage "$1" && sudo mv -f -- "$tmp" "$conf"
}
# Undo this script's change, and only that: if the file no longer holds
# exactly what this script wrote, someone else has changed it since, and it is
# left alone.
restore() {
  if ! cmp -s -- "$work/new" "$conf"; then
    echo "$conf was changed by someone else after this script wrote it; it was left as it is." >&2
    return 2
  fi
  if (( had_old )); then
    put "$work/old" && cmp -s -- "$work/old" "$conf"
  else
    sudo rm -f -- "$conf" && [[ ! -e $conf ]]
  fi
}
restore_report() {
  local rc=$1 what=$2
  if (( rc == 0 )); then echo "$what" >&2; return; fi
  (( rc == 2 )) || echo "Could NOT put $conf back as it was." >&2
  if (( had_old )); then
    echo "Before this script changed it, it read:" >&2
    sed 's/^/    /' "$work/old" >&2
  else
    echo "It did not exist before this script created it." >&2
  fi
}

if cmp -s -- "$work/old" "$work/new"; then
  echo "$conf already has show_notch=$value."
else
  if ! unchanged_since_read; then
    echo "$conf changed while this script was starting; nothing was written. Run it again." >&2
    exit 6
  fi
  if ! stage "$work/new"; then
    echo "Could not write $conf; nothing was changed." >&2
    exit 1
  fi
  # Last check just before the rename: still nobody else's edit to overwrite.
  if ! unchanged_since_read; then
    echo "$conf changed while this script was writing; nothing was changed. Run it again." >&2
    exit 6
  fi
  if ! sudo mv -f -- "$tmp" "$conf" || ! cmp -s -- "$work/new" "$conf"; then
    if unchanged_since_read; then echo "Could not write $conf; nothing was changed." >&2; exit 1; fi
    echo "Could not write $conf." >&2
    restore; restore_report $? "It was left as it was."
    exit 1
  fi
fi

echo "Rebuilding the boot image…"
if ! sudo "${rebuild[@]}"; then
  echo "Boot image rebuild failed." >&2
  if cmp -s -- "$work/old" "$work/new"; then exit 4; fi   # nothing was written
  restore; restore_report $? "$conf was put back as it was; the notch setting is unchanged."
  exit 4
fi
outcome=done
echo
echo "Done. Restart to use the new setting."
