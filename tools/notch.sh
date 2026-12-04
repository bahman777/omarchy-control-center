#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as YOU, in a visible terminal: no part of this script runs
# as root. Only the system's own root-owned commands (snapper,
# limine-snapper-sync, tee, rm, limine-mkinitcpio / mkinitcpio) are run with
# sudo, each shown here as it runs.
#
# The option is read at boot from the boot image, so the image is rebuilt;
# before that, a snapshot is taken and added to the boot menu, so the previous
# kernel and boot image stay one menu entry away. If the rebuild fails, the
# previous setting is put back.
set -uo pipefail
[[ ${1:-} == 0 || ${1:-} == 1 ]] || { echo "usage: notch.sh 0|1" >&2; exit 2; }
value=$1
conf=/etc/modprobe.d/asahi-notch.conf

if command -v limine-mkinitcpio >/dev/null; then rebuild=(limine-mkinitcpio)
elif command -v mkinitcpio >/dev/null; then rebuild=(mkinitcpio -P)
else echo "No supported boot image tool (limine-mkinitcpio or mkinitcpio)" >&2; exit 3
fi

echo "Notch area: $([[ $value == 1 ]] && echo "full height" || echo "below the notch") (after a restart)"
echo
sudo -v || exit 1

if command -v snapper >/dev/null && sudo snapper -c root list >/dev/null 2>&1; then
  echo "Taking a snapshot first…"
  sudo snapper -c root create -t single -c important -d "Before notch change (Control Center)" || exit 1
  if command -v limine-snapper-sync >/dev/null; then sudo limine-snapper-sync || exit 1; fi
fi

had_old=0; old=""
if [[ -f $conf ]]; then had_old=1; old=$(cat "$conf"); fi
printf 'options appledrm show_notch=%s\n' "$value" | sudo tee "$conf" >/dev/null || exit 1

echo "Rebuilding the boot image…"
if ! sudo "${rebuild[@]}"; then
  if (( had_old )); then printf '%s\n' "$old" | sudo tee "$conf" >/dev/null; else sudo rm -f "$conf"; fi
  echo "Boot image rebuild failed; the notch setting was left as it was" >&2
  exit 4
fi
echo
echo "Done. Restart to use the new setting."
