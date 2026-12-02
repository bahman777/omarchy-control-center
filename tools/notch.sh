#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as root (pkexec). The option is read at boot from the boot
# image, so the image is rebuilt; before that, a snapshot is taken and added to
# the boot menu, so the previous kernel and boot image stay one menu entry away.
# If the rebuild fails, the previous setting is put back.
set -euo pipefail
[[ ${1:-} == 0 || ${1:-} == 1 ]] || { echo "usage: notch.sh 0|1" >&2; exit 2; }

conf=/etc/modprobe.d/asahi-notch.conf
if command -v limine-mkinitcpio >/dev/null; then rebuild=(limine-mkinitcpio)
elif command -v mkinitcpio >/dev/null; then rebuild=(mkinitcpio -P)
else echo "No supported boot image tool (limine-mkinitcpio or mkinitcpio)" >&2; exit 3
fi

if command -v snapper >/dev/null && snapper -c root list >/dev/null 2>&1; then
  snapper -c root create -t single -c important -d "Before notch change (Control Center)"
  if command -v limine-snapper-sync >/dev/null; then limine-snapper-sync; fi
fi

backup=""
if [[ -f $conf ]]; then backup=$(mktemp); cp -p "$conf" "$backup"; fi
printf 'options appledrm show_notch=%s\n' "$1" > "$conf"

if ! "${rebuild[@]}"; then
  if [[ -n $backup ]]; then cp -p "$backup" "$conf"; else rm -f "$conf"; fi
  echo "Boot image rebuild failed; the notch setting was left as it was" >&2
  exit 4
fi
[[ -n $backup ]] && rm -f "$backup"
exit 0
