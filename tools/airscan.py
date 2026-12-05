"""Compute an edit to sane-airscan's manual scanner list, as the user.

    python3 -I airscan.py add "<name>" <url>
    python3 -I airscan.py remove "<name>"
    python3 -I airscan.py check "<name>" [<url>]

add/remove read /etc/sane.d/airscan.conf once and print, on the first line,
the SHA-256 of what was read, then the complete new contents. Only lines in
the [devices] section change: `add` puts `"<name>" = <url>` right after the
section header (creating the section at the end if there is none), `remove`
drops that name's lines inside [devices] and nowhere else. Nothing is written
here: the Printers & Scanners page hands the result to a fixed privileged step
that replaces the file only if it still has that hash.

check exits 0 if the file now lists <name> (with <url>, when given) in
[devices], 1 if it doesn't: used to verify the change.

Exit codes: 0 done, 1 not present (check), 2 bad input, 3 nothing to change.
"""
import hashlib
import re
import sys

PATH = "/etc/sane.d/airscan.conf"
NAME_RE = re.compile(r"^[A-Za-z0-9 _.-]{1,40}$")
URL_RE = re.compile(r"^https?://[A-Za-z0-9.:\[\]-]+(:\d{1,5})?/[A-Za-z0-9_/.-]{0,200}$")
SECTION_RE = re.compile(r"^\s*\[([^\]]*)\]\s*$")
ENTRY_RE = re.compile(r'^\s*"?([^"=]+?)"?\s*=\s*(\S+)')


def entries(lines):
    """(index, name, url) for each entry inside [devices]."""
    out, section = [], None
    for i, line in enumerate(lines):
        m = SECTION_RE.match(line)
        if m:
            section = m.group(1).strip()
            continue
        if section != "devices":
            continue
        t = line.strip()
        if not t or t[0] in "#;":
            continue
        e = ENTRY_RE.match(line)
        if e:
            out.append((i, e.group(1).strip(), e.group(2)))
    return out


def main(argv):
    if len(argv) < 3 or argv[1] not in ("add", "remove", "check"):
        return 2
    cmd, name = argv[1], argv[2].strip()
    url = argv[3] if len(argv) > 3 else ""
    if not NAME_RE.match(name) or (url and not URL_RE.match(url)) or (cmd == "add" and not url):
        return 2
    try:
        with open(PATH, "rb") as f:
            raw = f.read(1024 * 1024 + 1)
    except FileNotFoundError:
        raw = b""
    if len(raw) > 1024 * 1024:
        return 2
    text = raw.decode("utf-8", "replace")
    lines = text.split("\n")
    found = [e for e in entries(lines) if e[1] == name]

    if cmd == "check":
        return 0 if found and (not url or any(e[2] == url for e in found)) else 1

    if cmd == "remove":
        if not found:
            return 3
        drop = {e[0] for e in found}
        new = [l for i, l in enumerate(lines) if i not in drop]
    else:
        if any(e[2] == url for e in found):
            return 3
        drop = {e[0] for e in found}            # replace an older address for the same name
        lines = [l for i, l in enumerate(lines) if i not in drop]
        entry = '"%s" = %s' % (name, url)
        head = next((i for i, l in enumerate(lines)
                     if SECTION_RE.match(l) and SECTION_RE.match(l).group(1).strip() == "devices"), None)
        if head is None:
            if lines and lines[-1] == "":
                lines = lines[:-1]
            new = lines + ["", "[devices]", entry, ""]
        else:
            new = lines[:head + 1] + [entry] + lines[head + 1:]

    sys.stdout.write(hashlib.sha256(raw).hexdigest() + "\n")
    sys.stdout.write("\n".join(new))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
