import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "../ui"
import "../Icons.js" as Icons

// Firewall (ufw): on/off, what gets in by default, and the rules that let
// things in. State and rules are read from ufw's own files, which anyone can
// read, so opening the page asks for nothing; every change goes through
// pkexec (the system's password prompt).
CcPage {
  id: page

  property bool installed: true
  property bool enabled: false
  property string inPolicy: ""      // DROP / REJECT / ACCEPT
  property var rules: []            // [{action, proto, port, from, to, iface, comment, families}]
  property var lans: []             // ["192.168.1.0/24", ...]
  property bool busy: false

  function hex2str(h) {
    var out = ""
    for (var i = 0; i + 1 < h.length; i += 2) out += String.fromCharCode(parseInt(h.substr(i, 2), 16))
    return out
  }
  function anyAddr(a) { return a === "0.0.0.0/0" || a === "::/0" || a === "any" }

  // "### tuple ### allow tcp 22 0.0.0.0/0 any 192.168.1.0/24 in comment=6d44"
  // action proto dport dst sport src [dapp sapp] direction[_iface] [comment=hex]
  function parse(text, family) {
    var list = []
    String(text).split("\n").forEach(function(line) {
      if (line.indexOf("### tuple ### ") !== 0) return
      var t = line.slice(14).trim().split(/\s+/)
      var comment = ""
      t = t.filter(function(x) { if (x.indexOf("comment=") === 0) { comment = page.hex2str(x.slice(8)); return false } return true })
      if (t.length < 7) return
      var dir = t[t.length - 1], iface = ""
      var u = dir.indexOf("_")
      if (u > 0) { iface = dir.slice(u + 1); dir = dir.slice(0, u) }
      if (dir !== "in") return
      list.push({ action: t[0], proto: t[1], port: t[2], to: page.anyAddr(t[3]) ? "any" : t[3],
                  sport: t[4], from: page.anyAddr(t[5]) ? "any" : t[5], iface: iface, comment: comment, family: family })
    })
    return list
  }

  function refresh(cb) {
    cc.runner.run(["sh", "-c", "command -v ufw >/dev/null || exit 3; grep -E '^ENABLED=' /etc/ufw/ufw.conf; grep -E '^DEFAULT_INPUT_POLICY=' /etc/default/ufw; echo '@@4'; cat /etc/ufw/user.rules; echo '@@6'; cat /etc/ufw/user6.rules"], function(code, out) {
      if (code === 3) { page.installed = false; return }
      page.installed = true
      var s = String(out)
      page.enabled = /ENABLED=yes/.test(s)
      var m = s.match(/DEFAULT_INPUT_POLICY="?([A-Z]+)/)
      page.inPolicy = m ? m[1] : ""
      var i4 = s.indexOf("@@4"), i6 = s.indexOf("@@6")
      var all = page.parse(s.slice(i4, i6), "4").concat(page.parse(s.slice(i6), "6"))
      // One row for a rule that exists for both IPv4 and IPv6 ("any").
      var merged = [], seen = {}
      all.forEach(function(r) {
        var key = [r.action, r.proto, r.port, r.from, r.to, r.sport, r.iface].join("|")
        if (seen[key]) { if (seen[key].families.indexOf(r.family) < 0) seen[key].families.push(r.family); return }
        r.families = [r.family]; seen[key] = r; merged.push(r)
      })
      page.rules = merged
      if (cb) cb()
    })
    cc.runner.run(["ip", "-o", "-f", "inet", "addr", "show", "scope", "global"], function(code, out) {
      var nets = []
      String(out).split("\n").forEach(function(l) {
        var f = l.trim().split(/\s+/)
        if (f.length < 4 || /^(lo|docker|br-|veth|tailscale|virbr)/.test(f[1])) return
        var c = f[3].split("/"), ip = c[0].split(".").map(Number), bits = Number(c[1])
        if (ip.length !== 4 || !(bits >= 8 && bits <= 30)) return
        var n = ((ip[0] << 24) >>> 0) + (ip[1] << 16) + (ip[2] << 8) + ip[3]
        var mask = bits === 0 ? 0 : (0xFFFFFFFF << (32 - bits)) >>> 0
        var net = (n & mask) >>> 0
        var s = [net >>> 24, (net >>> 16) & 255, (net >>> 8) & 255, net & 255].join(".") + "/" + bits
        if (nets.indexOf(s) < 0) nets.push(s)
      })
      page.lans = nets
    })
  }
  Component.onCompleted: refresh()
  Timer { interval: 5000; running: true; repeat: true; onTriggered: if (!page.busy) page.refresh() }

  // One authorization for the whole change: a fixed root script gets each
  // ufw command as one argument (validated words, no shell parsing of data)
  // and runs them in order with interrupts held off. If one fails, the rules
  // this batch already added are deleted again, so a change is all or
  // nothing; one it couldn't delete is reported and the page says so.
  // Success is then judged by check() on ufw's saved state, not exit codes.
  readonly property string ufwBatch: 'set -u
trap "" HUP INT TERM
export LC_ALL=C
for g in "$@"; do case "$g" in ""|*[!A-Za-z0-9.:/_\\ -]*) exit 2;; esac; done
# A rule this page adds has one form: <action> in [proto P] from F to any port N.
# Before anything runs, every such rule is checked against the saved rules
# (IPv4 and IPv6): if one with the same protocol, port and source exists, with
# any action, nothing is run, so the batch never touches a rule you had.
spec() { # sets act proto port from, or fails
  local w=($1); act=${w[0]}; proto=any
  case "$act" in allow|deny|reject|limit) ;; *) return 1;; esac
  [ "${w[1]:-}" = in ] || return 1
  local i=2
  if [ "${w[2]:-}" = proto ]; then proto=${w[3]:-}; i=4; case "$proto" in tcp|udp) ;; *) return 1;; esac; fi
  [ "${w[i]:-}" = from ] && [ "${w[i+2]:-}" = to ] && [ "${w[i+3]:-}" = any ] && [ "${w[i+4]:-}" = port ] && [ ${#w[@]} -eq $((i+6)) ] || return 1
  from=${w[i+1]}; port=${w[i+5]}
}
# Whether a rule ufw would treat as the same one (any action) is saved,
# decided by ufw itself: its own parser builds the rule (and its IPv6 twin
# for "from any"), its backend loads user.rules/user6.rules, and its own
# UFWRule.match compares them, so addresses are normalised exactly as ufw
# does. Exit 8 = exists, 0 = not saved; anything else (an error) refuses.
pycheck=$(cat <<"PY"
import sys, gettext
gettext.install("ufw")
try:
    import ufw.frontend, ufw.common
    args = sys.argv[1:]
    # ufw checks the permissions of the program running it (argv[0]); that
    # is ufw itself here, as when the ufw command runs.
    sys.argv[0] = "/usr/bin/ufw"
    pr = ufw.frontend.parse_command(["ufw"] + args)
    rule, iptype = pr.data["rule"], pr.data["iptype"]
    saved = ufw.frontend.UFWFrontend(True).backend.get_rules()
    for v6 in {"v4": [False], "v6": [True], "both": [False, True]}[iptype]:
        c = rule.dup_rule(); c.set_v6(v6); c.normalize()
        if any(ufw.common.UFWRule.match(e, c) in (0, -1, -2) for e in saved):
            sys.exit(8)
except SystemExit:
    raise
except BaseException as e:
    print("check failed: %s" % e, file=sys.stderr)
    sys.exit(2)
sys.exit(0)
PY
)
exists() { python3 -I -c "$pycheck" "$@" >/dev/null; }
for g in "$@"; do
  read -ra a <<< "$g"
  case "${a[0]}" in
    allow|deny|reject|limit)
      spec "$g" || exit 2
      exists "${a[@]}"; rc=$?
      [ $rc = 8 ] && { echo "exists: $g" >&2; exit 8; }
      [ $rc = 0 ] || exit 2 ;;
    delete|default|disable|--force) ;;
    *) exit 2 ;;
  esac
done
# Only what ufw itself reports as new belongs to this batch and is undone if
# a later command fails. A rule that appeared after the check is never
# touched, and is reported (exit 5).
added=(); foreign=0
for g in "$@"; do
  read -ra a <<< "$g"
  ours=0
  case "${a[0]}" in allow|deny|reject|limit)
    # Checked again right before it runs: a rule saved meanwhile is left
    # alone and reported, never added over.
    exists "${a[@]}"; rc=$?
    if [ $rc != 0 ]; then foreign=1; out=""; rc=$(( rc == 8 ? 0 : 1 )); else
      out=$(ufw "${a[@]}" 2>&1); rc=$?
      # Ours: "Rule added", or "Rules updated" (what ufw says for any change
      # while the firewall is off), and never "Skipping"/"Rule updated".
      printf "%s\\n" "$out" | grep -qE "^Rule added|^Rules updated" && ours=1
      printf "%s\\n" "$out" | grep -qE "^Skipping|^Rule updated" && { foreign=1; ours=0; }
    fi ;;
  *) out=$(ufw "${a[@]}" 2>&1); rc=$? ;;
  esac
  [ $ours = 1 ] && added+=("$g")
  if [ $rc -ne 0 ]; then
    left=0
    for d in "${added[@]}"; do read -ra r <<< "$d"; ufw delete "${r[@]}" >/dev/null 2>&1 || left=1; done
    [ $left = 1 ] || [ $foreign = 1 ] && exit 4
    exit 3
  fi
done
[ $foreign = 1 ] && exit 5
exit 0'
  function ufw(argLists, okText, check, partial) {
    busy = true
    var groups = argLists.map(function(l) { return l.join(" ") })
    page.cc.runner.run(["pkexec", "/bin/bash", "-c", ufwBatch, "ufw-batch"].concat(groups), function(code) {
      page.refresh(function() {
        page.busy = false
        var msg = check() ? okText
          : partial && partial() ? "Only part of that change is active; check the rules below"
          : code === 126 || code === 127 ? "Cancelled"
          : code === 8 ? "A rule for that port and source already exists; change or remove it first"
          : code === 4 ? "The firewall failed midway and couldn't undo everything; check the rules below"
          : code === 5 ? "A matching rule appeared meanwhile and was left as it is; check the rules below"
          : "The firewall didn't accept that; nothing was changed"
        page.cc.toast(msg)
      })
    })
  }
  function hasRule(want) {
    return rules.some(function(r) {
      return r.action === want.action && r.port === want.port && r.from === want.from
          && (want.proto === "any" || r.proto === want.proto)
    })
  }
  function sameRule(a, b) {
    return a.action === b.action && a.proto === b.proto && a.port === b.port && a.from === b.from
        && a.to === b.to && a.sport === b.sport && a.iface === b.iface
  }

  // A rule back into ufw's own syntax (for deleting it).
  function spec(r) {
    var a = [r.action, "in"]
    if (r.iface) a = a.concat(["on", r.iface])
    if (r.proto !== "any") a = a.concat(["proto", r.proto])
    a = a.concat(["from", r.from])
    if (r.sport !== "any") a = a.concat(["port", r.sport])
    a = a.concat(["to", r.to])
    if (r.port !== "any") a = a.concat(["port", r.port])
    return a
  }
  function ruleTitle(r) {
    var what = r.port === "any" ? "Everything" : "Port " + r.port.replace(":", "–")
    var proto = r.proto === "any" ? "" : " " + r.proto.toUpperCase()
    var verb = r.action === "allow" ? "" : r.action === "limit" ? " (rate-limited)" : r.action === "deny" ? " blocked" : r.action === "reject" ? " refused" : " (" + r.action + ")"
    return what + proto + verb
  }
  function ruleSubtitle(r) {
    var parts = []
    parts.push(r.iface ? "on " + r.iface : r.from === "any" ? "from anywhere" : "from " + r.from)
    if (r.iface && r.from !== "any") parts.push("from " + r.from)
    if (r.to !== "any") parts.push("to " + r.to)
    if (r.families.length === 1) parts.push(r.families[0] === "4" ? "IPv4 only" : "IPv6 only")
    if (r.comment) parts.push(r.comment)
    return parts.join(" · ")
  }

  // ------------------------------------------------------------ add a rule
  property string newProto: "tcp"
  property string newFrom: "lan"
  readonly property string portText: portField.text.trim()
  // "Local network" with no local network detected must not quietly become
  // "anywhere": the rule is refused until one appears or Anywhere is chosen.
  readonly property bool fromValid: newFrom === "any" || lans.length > 0
  readonly property bool portValid: {
    var m = portText.match(/^(\d{1,5})(?:[:-](\d{1,5}))?$/)
    if (!m) return false
    var a = Number(m[1]), b = m[2] ? Number(m[2]) : a
    return a >= 1 && b <= 65535 && a <= b
  }
  function addRule() {
    if (!portValid || !fromValid) return
    var port = portText.replace("-", ":")
    var range = port.indexOf(":") > 0
    var protos = newProto === "both" ? (range ? ["tcp", "udp"] : [""]) : [newProto]
    var froms = newFrom === "any" ? ["any"] : lans.slice()
    var lists = []
    protos.forEach(function(p) {
      froms.forEach(function(f) {
        var a = ["allow", "in"]
        if (p) a = a.concat(["proto", p])
        lists.push(a.concat(["from", f, "to", "any", "port", port]))
      })
    })
    var wanted = []
    protos.forEach(function(p) { froms.forEach(function(f) { wanted.push({ action: "allow", proto: p || "any", port: port, from: f }) }) })
    ufw(lists, "Port " + portText + " is open", function() { return wanted.every(page.hasRule) },
        function() { return wanted.some(page.hasRule) })
    portField.text = ""
  }

  CcGroup {
    visible: !page.installed
    title: "Firewall"
    CcRow {
      icon: Icons.firewall
      title: "The ufw firewall isn't installed"
      subtitle: "Install it to block unwanted connections to this computer"
      CcButton { text: "Install"; onClicked: page.cc.launchTerminal("omarchy-pkg-add ufw && sudo ufw default deny incoming && sudo ufw --force enable && sudo systemctl enable --now ufw") }
    }
  }

  CcGroup {
    visible: page.installed
    title: "Firewall"
    CcSwitchRow {
      icon: Icons.firewall
      title: page.enabled ? "On" : "Off"
      subtitle: page.enabled ? "Blocking connections you haven't allowed" : "Every connection to this computer is allowed"
      checked: page.enabled
      busy: page.busy
      onToggled: { var want = !page.enabled; page.ufw([want ? ["--force", "enable"] : ["disable"]], want ? "Firewall on" : "Firewall off", function() { return page.enabled === want }) }
    }
    CcChoiceRow {
      title: "Incoming connections"
      subtitle: "What happens to a connection no rule below allows"
      options: [{ value: "DROP", label: "Block" }, { value: "REJECT", label: "Refuse" }, { value: "ACCEPT", label: "Allow" }]
      value: page.inPolicy
      onPicked: function(v) { page.ufw([["default", v === "DROP" ? "deny" : v === "REJECT" ? "reject" : "allow", "incoming"]], "Saved", function() { return page.inPolicy === v }) }
    }
  }

  // Rules that let connections in, and rules that keep them out. Removing an
  // allow rule can only narrow access; removing a deny or reject rule can widen
  // it (the default policy, or a broader allow rule, then applies), so that is
  // said plainly and needs a second, confirming click.
  readonly property var allowRules: rules.filter(function(r) { return r.action === "allow" || r.action === "limit" })
  readonly property var blockRules: rules.filter(function(r) { return r.action !== "allow" && r.action !== "limit" })
  property string confirmKey: ""     // the block rule whose removal awaits confirmation
  function ruleKey(r) { return page.spec(r).join(" ") }
  Timer { id: confirmTimer; interval: 6000; onTriggered: page.confirmKey = "" }

  CcGroup {
    visible: page.installed
    title: "Allowed in"
    subtitle: page.allowRules.length ? "" : "Nothing is allowed in beyond replies to your own connections."
    Repeater {
      model: page.allowRules
      delegate: CcRow {
        required property var modelData
        icon: modelData.iface ? Icons.vpn : modelData.from === "any" ? Icons.web : Icons.lan
        title: page.ruleTitle(modelData)
        subtitle: page.ruleSubtitle(modelData)
        CcButton {
          text: "Remove"
          tooltipText: page.inPolicy === "ACCEPT"
            ? "Remove this rule (asks for your password). Incoming connections are still allowed by default."
            : "Close this again (asks for your password)"
          onClicked: { var r = modelData; page.ufw([["delete"].concat(page.spec(r))], "Removed", function() { return !page.rules.some(function(x) { return page.sameRule(x, r) }) }) }
        }
      }
    }
  }

  CcGroup {
    visible: page.installed && page.blockRules.length > 0
    title: "Blocked"
    subtitle: "Connections these rules keep out. Removing one can let them in."
    Repeater {
      model: page.blockRules
      delegate: CcRow {
        id: blockRow
        required property var modelData
        readonly property bool confirming: page.confirmKey === page.ruleKey(modelData)
        icon: Icons.firewall
        title: page.ruleTitle(modelData)
        subtitle: confirming
          ? "Removing this " + (modelData.action === "reject" ? "refusal" : "block") + " may let these connections in"
            + (page.inPolicy === "ACCEPT" ? " (incoming connections are allowed by default)" : " if another rule allows them")
            + ". Click Remove block again to confirm."
          : page.ruleSubtitle(modelData)
        CcButton {
          text: blockRow.confirming ? "Remove block" : "Remove…"
          tooltipText: "Stop blocking these connections; this can open access (asks to confirm, then for your password)"
          onClicked: {
            if (!blockRow.confirming) { page.confirmKey = page.ruleKey(blockRow.modelData); confirmTimer.restart(); return }
            page.confirmKey = ""
            var r = blockRow.modelData
            page.ufw([["delete"].concat(page.spec(r))], "Block removed", function() { return !page.rules.some(function(x) { return page.sameRule(x, r) }) })
          }
        }
      }
    }
  }

  CcGroup {
    visible: page.installed
    title: "Open a port"
    subtitle: "For an app that other devices connect to, such as a game or a media server"
    CcRow {
      title: "Port"
      subtitle: "A number, or a range like 6000-6010"
      TextField {
        id: portField
        width: Style.space(150)
        placeholderText: "e.g. 8080"
        inputMethodHints: Qt.ImhPreferNumbers
        onAccepted: page.addRule()
      }
    }
    CcChoiceRow {
      title: "Protocol"
      options: [{ value: "tcp", label: "TCP" }, { value: "udp", label: "UDP" }, { value: "both", label: "Both" }]
      value: page.newProto
      onPicked: function(v) { page.newProto = v }
    }
    CcChoiceRow {
      title: "From"
      subtitle: page.newFrom === "lan" ? (page.lans.length ? page.lans.join(", ") : "No local network detected. Connect to one, or choose Anywhere to open it to every address") : "Any address, including the internet"
      options: [{ value: "lan", label: "Local network" }, { value: "any", label: "Anywhere" }]
      value: page.newFrom
      onPicked: function(v) { page.newFrom = v }
    }
    CcRow {
      title: !page.fromValid ? "No local network to allow it from" : page.portValid ? "Allow port " + page.portText + (page.newProto === "both" ? "" : " " + page.newProto.toUpperCase()) : "Enter a port to open"
      CcButton { text: "Open port"; enabled: page.portValid && page.fromValid && !page.busy; onClicked: page.addRule() }
    }
  }
}
