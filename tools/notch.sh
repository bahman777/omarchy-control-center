#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as YOU, in a visible terminal: no part of this script runs
# as root. Only the system's own root-owned commands (snapper,
# limine-snapper-sync, tee, rm, limine-mkinitcpio / mkinitcpio) are run with
# sudo, each shown here as it runs.
#
# Only the appledrm `show_notch=` value in /etc/modprobe.d/asahi-notch.conf
# changes; every other line and option in that file is kept as it is.
#
# The option is read at boot from the boot image, so the image is rebuilt;
# before that, a snapshot is taken and added to the boot menu, so the previous
# kernel and boot image stay one menu entry away. If the rebuild fails, the
# file is put back exactly as it was, and that is checked before saying so.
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

[[ ${1:-} == 0 || ${1:-} == 1 ]] || { echo "usage: notch.sh 0|1" >&2; exit 2; }
value=$1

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

work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
had_old=0
if [[ -e $conf ]]; then
  had_old=1
  cp -- "$conf" "$work/old" || { echo "Could not read $conf" >&2; exit 1; }
else
  : > "$work/old"
fi
rewrite "$value" < "$work/old" > "$work/new" || exit 1

echo "Notch area: $([[ $value == 1 ]] && echo "full height" || echo "below the notch") (after a restart)"
echo
sudo -v || exit 1

if command -v snapper >/dev/null && sudo snapper -c root list >/dev/null 2>&1; then
  echo "Taking a snapshot first…"
  sudo snapper -c root create -t single -c important -d "Before notch change (Control Center)" || exit 1
  if command -v limine-snapper-sync >/dev/null; then sudo limine-snapper-sync || exit 1; fi
fi

# Put the file back as it was and check it, byte for byte.
restore() {
  if (( had_old )); then
    sudo tee "$conf" < "$work/old" >/dev/null && cmp -s -- "$work/old" "$conf"
  else
    sudo rm -f -- "$conf" && [[ ! -e $conf ]]
  fi
}
restore_failed() {
  echo "Could NOT put $conf back as it was." >&2
  if (( had_old )); then
    echo "Its previous contents were:" >&2
    sed 's/^/    /' "$work/old" >&2
  else
    echo "It did not exist before; remove it: sudo rm $conf" >&2
  fi
}

if ! sudo tee "$conf" < "$work/new" >/dev/null || ! cmp -s -- "$work/new" "$conf"; then
  echo "Could not write $conf" >&2
  if restore; then echo "It was left as it was." >&2; else restore_failed; fi
  exit 1
fi

echo "Rebuilding the boot image…"
if ! sudo "${rebuild[@]}"; then
  echo "Boot image rebuild failed." >&2
  if restore; then
    echo "$conf was put back as it was; the notch setting is unchanged." >&2
  else
    restore_failed
  fi
  exit 4
fi
echo
echo "Done. Restart to use the new setting."
