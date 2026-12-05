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

  // One authorization for the whole change: a fixed root program gets each
  // ufw command as one argument (validated words, never shell-parsed) and
  // runs them through ufw's own library, inside the lock every ufw command
  // takes (/run/ufw.lock), with interrupts held off. Holding that lock from
  // the first check to the last write means no other ufw command can save a
  // matching rule in between. A rule that already exists (as ufw matches
  // rules, any action) refuses the batch before anything changes. If a
  // command fails, the rules this batch added are deleted again; one it
  // couldn't delete is reported. Success is then judged by check() on ufw's
  // saved state, not exit codes.
  readonly property string ufwBatch: 'import sys, os, re, signal, gettext
for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(s, signal.SIG_IGN)
os.environ["LC_ALL"] = "C"
gettext.install("ufw")
WORD = re.compile("^[A-Za-z0-9.:/_-]+$")
ACTIONS = ("allow", "deny", "reject", "limit")

def add_form(w):
    # The one form this page adds: <action> in [proto tcp|udp] from F to any port N
    if len(w) < 2 or w[0] not in ACTIONS or w[1] != "in":
        return False
    i = 2
    if len(w) > 3 and w[2] == "proto":
        if w[3] not in ("tcp", "udp"):
            return False
        i = 4
    return len(w) == i + 6 and w[i] == "from" and w[i + 2] == "to" and w[i + 3] == "any" and w[i + 4] == "port"

cmds = []
for g in sys.argv[1:]:
    w = g.split(" ")
    if not all(WORD.match(x) for x in w):
        sys.exit(2)
    if w[0] in ACTIONS:
        if not add_form(w):
            sys.exit(2)
        cmds.append(("add", w))
    elif w[0] == "delete" and len(w) > 1 and w[1] in ACTIONS:
        cmds.append(("delete", w))
    elif w == ["--force", "enable"] or w == ["disable"] or (
            len(w) == 3 and w[0] == "default" and w[1] in ("allow", "deny", "reject") and w[2] == "incoming"):
        cmds.append(("other", w))
    else:
        sys.exit(2)

try:
    import ufw.frontend, ufw.common, ufw.util
    # ufw checks the permissions of the program running it (argv[0]); that
    # is ufw itself here, as when the ufw command runs.
    sys.argv[0] = "/usr/bin/ufw"
    # The lock every ufw command holds while it reads and writes its rules.
    # Held from the first check to the last write (and any undo), so no
    # other ufw command can change the rules in between.
    lock = ufw.util.create_lock("/run/ufw.lock")
    parsed = [(k, w, ufw.frontend.parse_command(["ufw"] + w)) for k, w in cmds]
except BaseException as e:
    print("refused: %s" % e, file=sys.stderr)
    sys.exit(2)

def copies(pr):
    # The rule as ufw stores it: normalised, IPv4 and/or IPv6 by its iptype.
    out = []
    for v6 in {"v4": [False], "v6": [True], "both": [False, True]}[pr.data["iptype"]]:
        c = pr.data["rule"].dup_rule(); c.set_v6(v6); c.normalize(); out.append(c)
    return out

def saved():
    # Read back from the rule files, not from what a command reported.
    return ufw.frontend.UFWFrontend(True).backend.get_rules()

def run(pr):
    ui = ufw.frontend.UFWFrontend(False)
    if "rule" in pr.data:
        res = ui.do_action(pr.action, pr.data["rule"], pr.data["iptype"], pr.force)
    else:
        res = ui.do_action(pr.action, "", "", pr.force)
    if res:
        print(res, file=sys.stderr)

def present(pr, exact):
    # exact: this very rule; otherwise any rule ufw would treat as the same
    # one (another action or comment), which an add would replace.
    rules = saved()
    ok = (0,) if exact else (0, -1, -2)
    return [any(ufw.common.UFWRule.match(e, c) in ok for e in rules) for c in copies(pr)]

try:
    # A rule ufw already has (any action) is never added over.
    for k, w, pr in parsed:
        if k == "add" and any(present(pr, False)):
            print("exists: %s" % " ".join(w), file=sys.stderr)
            sys.exit(8)
except SystemExit:
    raise
except BaseException as e:
    print("check failed: %s" % e, file=sys.stderr)
    sys.exit(2)

added = []
for k, w, pr in parsed:
    try:
        run(pr)
        if k == "add":
            # Absent before (checked under the lock), present now: a rule
            # this batch added, the only kind it ever deletes again.
            if not all(present(pr, True)):
                raise RuntimeError("not saved: %s" % " ".join(w))
            added.append(w)
    except BaseException as e:
        print("failed: %s: %s" % (" ".join(w), e), file=sys.stderr)
        left = 0
        # An add that failed halfway (IPv4 saved, IPv6 not) was still made
        # by this batch: nothing matching it was saved before it ran.
        try:
            if k == "add" and any(present(pr, True)):
                added.append(w)
        except BaseException:
            left = 1
        for a in reversed(added):
            try:
                d = ufw.frontend.parse_command(["ufw", "delete"] + a)
                run(d)
                if any(present(d, True)):
                    left = 1
            except BaseException as e2:
                print("undo failed: %s: %s" % (" ".join(a), e2), file=sys.stderr)
                left = 1
        sys.exit(4 if left else 3)
sys.exit(0)'
  function ufw(argLists, okText, check, partial) {
    busy = true
    var groups = argLists.map(function(l) { return l.join(" ") })
    page.cc.runner.run(["pkexec", "/usr/bin/python3", "-I", "-c", ufwBatch].concat(groups), function(code) {
      page.refresh(function() {
        page.busy = false
        var msg = check() ? okText
          : partial && partial() ? "Only part of that change is active; check the rules below"
          : code === 126 || code === 127 ? "Cancelled"
          : code === 8 ? "A rule for that port and source already exists; change or remove it first"
          : code === 4 ? "The firewall failed midway and couldn't undo everything; check the rules below"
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
