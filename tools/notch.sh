#!/bin/bash
# Switch Apple's built-in display between "below the notch" (0) and full
# height (1). Runs as YOU, in a visible terminal: no part of this script runs
# as root. Only system commands (snapper, limine-snapper-sync, install, mktemp,
# cp, tee, exch, ln, mv, rm, find, cat, limine-mkinitcpio / mkinitcpio) are run with sudo, each
# visible here as it runs; root never writes inside a directory you own.
#
# One transaction at a time, machine-wide: a lock on /etc/modprobe.d itself (a
# root-owned directory that always exists and is never replaced).
#
# Only the appledrm `show_notch=` value in /etc/modprobe.d/asahi-notch.conf
# changes; every other line and option in that file is kept as it is. The file
# is read only after the password and the snapshot, checked again just before
# it is replaced, and replaced by an atomic swap (exch) with a uniquely named
# staging copy that keeps the file's owner, mode, ACLs and xattrs; whatever
# the swap displaces is checked and swapped back if it isn't what was read.
#
# The option is read at boot from the boot image, so the image is rebuilt, and
# the rebuild is VERIFIED, not taken from the tool's exit status: every boot
# image it produced must contain exactly the config now on disk. Before that, a
# snapshot is taken and added to the boot menu, so the previous kernel and boot
# image stay one menu entry away.
#
# If the rebuild fails or can't be verified, the change is undone (only if the
# file still holds exactly what this script wrote; an edit someone made in
# between is kept) and the boot image is rebuilt and verified again, so the
# config and the next boot agree. If even that can't be verified, it says what
# to run by hand.
#
# With a request id (from Quick Settings) the outcome is reported in the
# session's runtime directory: "<id> running|done|failed <value>". "done" is
# written only after a verified rebuild.
#
# `notch.sh --rewrite 0|1 < file` prints what the file would become (no
# privileges, nothing written); it is what the switch itself uses.
set -uo pipefail

conf=/etc/modprobe.d/asahi-notch.conf
lock=/etc/modprobe.d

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
req=${2:-}
[[ -z $req || $req =~ ^[A-Za-z0-9]{8,40}$ ]] || { echo "bad request id" >&2; exit 2; }

# ------------------------------------------------------------ outcome report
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

# Staging files this run created (and only those) are removed on exit, and the
# request is reported failed unless the end was reached. A closed terminal or
# Ctrl+C ends the run the same way.
work=""
staged=()
cleanup() {
  [[ -n $work ]] && rm -rf -- "$work"
  local t
  for t in "${staged[@]}"; do sudo -n rm -f -- "$t" 2>/dev/null; done
  set_status "$outcome"
}
trap cleanup EXIT
set_status running

# Messages that matter after the terminal may be gone (an interrupted run's
# rollback) also go to a log next to the status: notch.log.
log=""
[[ -n $status_dir ]] && { log=$status_dir/notch.log; : > "$log"; }
say() {
  printf '%s\n' "$*" >&2 2>/dev/null
  [[ -n $log ]] && printf '%s %s\n' "$(date +%T)" "$*" >> "$log"
  return 0
}

# Ctrl+C or a closed terminal: if this run had already published its config,
# undo it the same way a failed rebuild is undone (put the file back, rebuild,
# verify), with further interrupts ignored (and so ignored by the rollback's
# own rebuild too), then report failed. undo_change and everything it uses are
# defined before the config is written, and a rebuild in progress is never
# interrupted (see rebuild_verified).
ignore_signals=0
on_interrupt() {
  ignore_signals=1
  trap '' HUP INT TERM
  say "Interrupted."
  if [[ -n $work && -f $work/new ]] && ! cmp -s -- "$work/old" "$work/new" && cmp -s -- "$work/new" "$conf"; then
    say "The new setting had already been written; undoing it so the setting and the boot image agree…"
    undo_change
  fi
  exit 130
}
trap on_interrupt HUP INT TERM

# ------------------------------------------------------------ boot image tool
esp=""
if command -v limine-mkinitcpio >/dev/null; then
  rebuild=(limine-mkinitcpio)
  esp=$(. /etc/default/limine 2>/dev/null; printf '%s' "${ESP_PATH:-}")
  [[ $esp == /* && -d $esp ]] || { say "Limine's ESP_PATH (/etc/default/limine) isn't set; can't verify the boot image"; exit 3; }
elif command -v mkinitcpio >/dev/null; then
  rebuild=(mkinitcpio -P)
else
  say "No supported boot image tool (limine-mkinitcpio or mkinitcpio)"; exit 3
fi
for t in lsinitcpio objcopy; do
  command -v "$t" >/dev/null || { say "$t is needed to verify the boot image"; exit 3; }
done

echo "Notch area: $([[ $value == 1 ]] && echo "full height" || echo "below the notch") (after a restart)"
echo
sudo -v || exit 1

# ------------------------------------------------------------ machine-wide lock
# flock on the /etc/modprobe.d directory, opened read-only: nothing has to be
# created (so no first-run race), and every administrator's run of this action
# takes the same lock. Quick Settings checks the same lock.
if ! exec 9< "$lock" || ! flock -n 9; then
  say "Another notch change is already running on this machine; finish that one first."
  exit 7
fi

# Another file setting the same option (by any other name) would make the
# result depend on load order; stop rather than guess. A same-named file in
# /usr/lib or /run is overridden by the one in /etc.
others=$(grep -lsE '^[[:space:]]*options[[:space:]]+appledrm([[:space:]].*)?[[:space:]]show_notch=' \
  /etc/modprobe.d/*.conf /run/modprobe.d/*.conf /usr/lib/modprobe.d/*.conf |
  grep -vE "/$(basename -- "$conf")\$" || true)
if [[ -n $others ]]; then
  say "show_notch is also set in: $others"
  say "Remove it there first, so only $conf decides."
  exit 5
fi

if command -v snapper >/dev/null && sudo snapper -c root list >/dev/null 2>&1; then
  echo "Taking a snapshot first…"
  sudo snapper -c root create -t single -c important -d "Before notch change (Control Center)" || exit 1
  if command -v limine-snapper-sync >/dev/null; then sudo limine-snapper-sync || exit 1; fi
fi

# ------------------------------------------------------------ the config
# Read the live file only now, after the password, the lock and the snapshot.
work=$(mktemp -d) || exit 1
had_old=0
# A symlinked or hard-linked config is managed elsewhere: replacing the name
# would detach it from its target, so it is left for you to edit.
if [[ -L $conf ]] || { [[ -e $conf ]] && (( $(stat -c %h -- "$conf") > 1 )); }; then
  say "$conf is a link (managed elsewhere); edit it by hand: options appledrm show_notch=$value"
  exit 5
fi
if [[ -e $conf ]]; then
  had_old=1
  cp -- "$conf" "$work/old" || { say "Could not read $conf"; exit 1; }
else
  : > "$work/old"
fi
rewrite "$value" < "$work/old" > "$work/new" || exit 1

unchanged_since_read() {
  if (( had_old )); then cmp -s -- "$work/old" "$conf"; else [[ ! -e $conf ]]; fi
}
# Whether root-readable file $2 holds exactly what file $1 holds.
same_as() { sudo cat -- "$2" 2>/dev/null | cmp -s -- "$1" -; }

# Publishing and undoing swap names atomically (exch: renameat2
# RENAME_EXCHANGE), so nothing in place is ever overwritten: a swap hands back
# exactly what was there at that instant, and if that isn't what this run
# expected (someone edited it meanwhile), it is swapped straight back.
#
# The new file is staged as a copy of the config (cp -a: owner, mode, ACLs,
# extended attributes) with only its contents replaced, in a uniquely named
# file next to it (".asahi-notch.conf.XXXXXX": hidden and not *.conf, so
# modprobe never reads it). After publishing, that staging name holds the
# original file itself, the same inode with all its metadata, and undoing
# swaps it back. With no config before, the new file (root, 644) is linked
# into place (ln fails rather than replace one created meanwhile).
pub=""
newstage() {
  tmp=$(sudo mktemp -- "$(dirname -- "$conf")/.$(basename -- "$conf").XXXXXX") || return 1
  staged+=("$tmp")
}
publish() {
  newstage || return 1
  if (( had_old )); then
    sudo cp -a --preserve=all -- "$conf" "$tmp" &&
      sudo tee -- "$tmp" < "$work/new" > /dev/null && same_as "$work/new" "$tmp" || return 1
    pub=$tmp
    sudo exch -- "$tmp" "$conf" || return 1
    if ! same_as "$work/old" "$tmp"; then
      pub=""
      sudo exch -- "$tmp" "$conf"
      return 6
    fi
  else
    sudo install -m 644 -o root -g root -- "$work/new" "$tmp" || return 1
    sudo ln -- "$tmp" "$conf" || return 6
  fi
  pub=$tmp
}
# Undo this script's change, and only that.
restore() {
  local out
  if (( had_old )); then
    sudo exch -- "$pub" "$conf" || return 1
    if ! same_as "$work/new" "$pub"; then
      sudo exch -- "$pub" "$conf"
      say "$conf was changed by someone else after this script wrote it; it was left as it is."
      return 2
    fi
    same_as "$work/old" "$conf"
  else
    newstage || return 1
    out=$tmp
    sudo mv -f -T -- "$conf" "$out" || return 1
    if ! same_as "$work/new" "$out"; then
      sudo ln -- "$out" "$conf" || say "Someone else's version of $conf is kept at $out."
      say "$conf was changed by someone else after this script wrote it; it was left as it is."
      return 2
    fi
    [[ ! -e $conf ]]
  fi
}

# Undo this run's change after a failed rebuild or an interruption: put the
# file back (only if it still holds exactly what this run wrote), then rebuild
# and verify, so the setting and the boot image agree again.
undo_change() {
  # Once undoing starts it runs to the end: interrupts are ignored from here
  # on, and so are they by the commands it runs.
  ignore_signals=1
  trap '' HUP INT TERM
  if restore; then
    say "$conf was put back as it was; rebuilding the boot image with it…"
    if rebuild_verified; then
      say "The boot image matches the previous setting again; nothing changed."
    else
      say "The boot image could NOT be verified after putting the setting back."
      say "Rebuild it by hand before restarting:  sudo ${rebuild[*]}"
    fi
  else
    if (( had_old )); then
      say "Before this script changed $conf, it read:"
      while IFS= read -r line || [[ -n $line ]]; do say "    $line"; done < "$work/old"
    else
      say "$conf did not exist before this script created it."
    fi
    say "Fix it, then rebuild the boot image before restarting:  sudo ${rebuild[*]}"
  fi
}


# ------------------------------------------------------------ the boot image
# Rebuild, then check EVERY boot image the bootloader can start from (each
# UKI in $ESP/EFI/Linux, fallback included, or each /boot/initramfs-*.img),
# whichever the default entry is: each must contain exactly the config now on
# disk (or none, if there is no config file), and at least one must have been
# written by this rebuild. Snapshot entries keep their own copies elsewhere.
#
# Root only reads the images (sudo cat); the copies are written by this shell
# as you, and objcopy / lsinitcpio run as you, so root never writes inside
# your temporary directory.
rebuild_verified() {
  : > "$work/stamp"; sleep 1
  echo "Rebuilding the boot image (this can't be interrupted)…"
  # A half-built boot image is the one state to never leave behind, so the
  # rebuild runs with interrupts ignored (inherited by the rebuild tool): a
  # Ctrl+C or a closed terminal waits until it has finished.
  trap '' HUP INT TERM
  sudo "${rebuild[@]}" || say "The rebuild reported an error; checking the images anyway…"
  (( ignore_signals )) || trap on_interrupt HUP INT TERM
  echo "Checking every boot image…"
  local images=() fresh=() img got
  if [[ -n $esp ]]; then
    mapfile -t images < <(sudo find "$esp/EFI/Linux" -maxdepth 1 -type f -name '*.efi' 2>/dev/null | sort)
    mapfile -t fresh < <(sudo find "$esp/EFI/Linux" -maxdepth 1 -type f -name '*.efi' -newer "$work/stamp" 2>/dev/null)
  else
    mapfile -t images < <(sudo find /boot -maxdepth 1 -type f -name 'initramfs-*.img' 2>/dev/null | sort)
    mapfile -t fresh < <(sudo find /boot -maxdepth 1 -type f -name 'initramfs-*.img' -newer "$work/stamp" 2>/dev/null)
  fi
  if (( ${#images[@]} == 0 )); then
    say "No boot image was found."
    return 1
  fi
  if (( ${#fresh[@]} == 0 )); then
    say "The rebuild wrote no boot image."
    return 1
  fi
  for img in "${images[@]}"; do
    rm -rf -- "$work/img"; mkdir -p -- "$work/img/x"
    sudo cat -- "$img" > "$work/img/image" || { say "Could not read $img"; return 1; }
    if [[ $img == *.efi ]]; then
      objcopy -O binary --only-section=.initrd -- "$work/img/image" "$work/img/initrd" || { say "Could not read $img"; return 1; }
    else
      mv -- "$work/img/image" "$work/img/initrd"
    fi
    (cd "$work/img/x" && lsinitcpio -x ../initrd >/dev/null 2>&1) || { say "Could not unpack $img"; return 1; }
    got="$work/img/x${conf}"
    if [[ -e $conf ]]; then
      cmp -s -- "$got" "$conf" || { say "$img does not contain the current $conf"; return 1; }
    else
      [[ ! -e $got ]] || { say "$img still contains a $conf"; return 1; }
    fi
    echo "  $img: ok"
  done
  rm -rf -- "$work/img"
}

wrote=0
if cmp -s -- "$work/old" "$work/new"; then
  echo "$conf already has show_notch=$value."
else
  if ! unchanged_since_read; then
    say "$conf changed while this script was starting; nothing was written. Run it again."
    exit 6
  fi
  # The swap and its check run as one step: an interrupt waits until after.
  trap '' HUP INT TERM
  publish; rc=$?
  trap on_interrupt HUP INT TERM
  if (( rc == 6 )); then
    say "$conf changed while this script was writing; it was left as it is. Run it again."
    exit 6
  elif (( rc != 0 )); then
    if unchanged_since_read; then say "Could not write $conf; nothing was changed."; exit 1; fi
    say "Could not write $conf, and it no longer holds what was read; check it by hand."
    exit 1
  fi
  wrote=1
fi

if ! rebuild_verified; then
  say "The boot image could not be verified."
  if (( ! wrote )); then exit 4; fi
  undo_change
  exit 4
fi

outcome=done
echo
echo "Done. The boot image was checked. Restart to use the new setting."
