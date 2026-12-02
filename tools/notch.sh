#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as root (pkexec). The option is read at boot from the boot
# image, so the image is rebuilt; before that, a snapshot is taken and added to
# the boot menu, so the previous kernel and boot image stay one menu entry away.
set -euo pipefail
[[ ${1:-} == 0 || ${1:-} == 1 ]] || { echo "usage: notch.sh 0|1" >&2; exit 2; }

if command -v snapper >/dev/null && snapper -c root list >/dev/null 2>&1; then
  snapper -c root create -t single -c important -d "Before notch change (Control Center)"
  if command -v limine-snapper-sync >/dev/null; then limine-snapper-sync; fi
fi

printf 'options appledrm show_notch=%s\n' "$1" > /etc/modprobe.d/asahi-notch.conf

if command -v limine-mkinitcpio >/dev/null; then
  limine-mkinitcpio
else
  mkinitcpio -P
fi
