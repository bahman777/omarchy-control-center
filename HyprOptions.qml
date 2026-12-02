import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import "HyprSpec.js" as Spec
import "GlassSpec.js" as Glass

// Live view of the Hyprland options the Control Center exposes. Reads with
// `hyprctl getoption`, writes live with `hyprctl eval`, and persists what the
// user changed to ~/.config/hypr/control-center.lua (loaded last by
// hyprland.lua, so it wins over looknfeel.lua/input.lua).
Item {
  id: root
  visible: false

  required property var runner

  property var values: ({})
  property var overrides: ({})
  property var monitors: ({})
  // hyprglass look saved from the Glass page ({ setting: value }), or null.
  property var glass: null
  // Glass border (GlassSpec.BORDER_DEFAULTS shape), or null for the config's own.
  property var border: null
  // Per-app window opacity { "<class>": [active, inactive] } (GlassSpec.cleanApps).
  property var apps: ({})
  property bool loaded: false
  property string lastError: ""

  readonly property string home: Quickshell.env("HOME")
  readonly property string overridesPath: home + "/.config/hypr/control-center.lua"
  readonly property string statePath: home + "/.local/state/omarchy/control-center/hypr-overrides.json"

  function value(key, fallback) {
    var v = values[key]
    return v === undefined ? fallback : v
  }

  function refresh() {
    runner.sh('for o in "$@"; do hyprctl -j getoption "$o" | tr -d "\\n"; echo; done', Spec.keys(), function(code, out) {
      var next = {}
      var lines = String(out || "").split("\n")
      for (var i = 0; i < lines.length; i++) {
        var r = Spec.parseReply(lines[i])
        if (r && r.value !== undefined) next[r.key] = r.value
      }
      root.values = next
      root.loaded = true
    })
  }

  function set(key, value) {
    var v = Spec.coerce(key, value)
    if (v === undefined || Spec.OPTIONS[key].readOnly) return
    var nv = {}
    for (var k in values) nv[k] = values[k]
    nv[key] = v
    values = nv
    var no = {}
    for (var j in overrides) no[j] = overrides[j]
    no[key] = v
    overrides = no
    runner.run(["hyprctl", "eval", Spec.evalSnippet(key, v)], function(code, out) {
      root.lastError = String(out).indexOf("error") === 0 ? String(out).trim() : ""
    })
    persistTimer.restart()
  }

  // hyprland.lua only loads control-center.lua after the user agrees to it
  // (installInclude). Until then changes are live for this session only.
  property bool includeInstalled: false
  readonly property bool hasChanges: Object.keys(overrides).length > 0 || Object.keys(monitors).length > 0 || !!glass || !!border || Object.keys(apps).length > 0
  readonly property bool sessionOnly: hasChanges && !includeInstalled

  function checkInclude() {
    runner.run(["grep", "-qs", "control-center.lua", home + "/.config/hypr/hyprland.lua"], function(code) {
      root.includeInstalled = code === 0
    })
  }

  // Adds the one line that loads control-center.lua at login. The Lua line
  // goes in as an argument ($2), never spliced into the shell script, so its
  // quotes survive. Afterwards Hyprland reloads; if it reports any config
  // error, hyprland.lua is put back from the backup made just before.
  readonly property string includeLine: 'pcall(dofile, os.getenv("HOME") .. "/.config/hypr/control-center.lua")'
  function installInclude() {
    runner.sh('f="$1"; line="$2"; [ -f "$f" ] || exit 1; grep -qF "control-center.lua" "$f" && exit 0; '
      + 'cp -- "$f" "$f.bak.control-center" || exit 1; '
      + 'printf "\n-- Added by the Control Center plugin: settings changed in its window.\n%s\n" "$line" >> "$f"; '
      + 'hyprctl reload >/dev/null 2>&1; sleep 1; '
      + 'if [ -n "$(hyprctl configerrors 2>/dev/null | tr -d "[:space:]")" ]; then cp -- "$f.bak.control-center" "$f"; hyprctl reload >/dev/null 2>&1; exit 3; fi',
      [home + "/.config/hypr/hyprland.lua", includeLine], function(code) {
        if (code === 3) root.lastError = "Hyprland reported a config error, so hyprland.lua was restored from the backup"
        root.checkInclude()
      })
  }

  function isOverridden(key) { return overrides[key] !== undefined }

  // Apply a monitor layout live. `persist` false is the "try it" step; the
  // Displays page persists only once the user keeps it.
  function setMonitor(name, cfg, persist) {
    var line = Spec.monitorLua(name, cfg)
    if (!line) return false
    runner.run(["hyprctl", "eval", line], null)
    if (persist) {
      var next = {}
      for (var k in monitors) next[k] = monitors[k]
      next[name] = Spec.cleanMonitor(name, cfg)
      monitors = next
      persistTimer.restart()
    }
    return true
  }

  // Save a monitor's settings for the next start without applying them now
  // (e.g. a notch change that only takes effect after a restart).
  function saveMonitor(name, cfg) {
    var clean = Spec.cleanMonitor(name, cfg)
    if (!clean) return false
    var next = {}
    for (var k in monitors) next[k] = monitors[k]
    next[name] = clean
    monitors = next
    persistTimer.restart()
    return true
  }

  // Glass: applied live as the plugin's global settings; `persist` saves it
  // as a preset in control-center.lua (null clears it).
  function previewGlass(values) {
    runner.run(["hyprctl", "eval", Glass.liveSnippet(values)], function(code, out) {
      root.lastError = String(out).indexOf("error") === 0 ? String(out).trim() : ""
    })
  }
  function saveGlass(values) {
    var clean = null
    if (values) {
      clean = {}
      Glass.SETTINGS.forEach(function(s) { var v = Glass.clean(s.key, values[s.key]); if (v !== undefined) clean[s.key] = v })
    }
    glass = clean
    persistTimer.restart()
  }

  function previewBorder(b) {
    var lua = Glass.borderLua(b)
    if (lua) runner.run(["hyprctl", "eval", lua], null)
  }
  function saveBorder(b) {
    border = b && Glass.cleanBorder(b).style === "glass" ? Glass.cleanBorder(b) : null
    persistTimer.restart()
  }

  // A see-through level for one app: a rule for its new windows, and the
  // opacity set straight on the ones already open (a rule alone only reaches
  // new windows). null removes it; Hyprland reloads so the rule goes too.
  function setApp(cls, active, inactive) {
    var one = {}; one[cls] = [active, inactive]
    var c = Glass.cleanApps(one)[cls]
    if (!c) return
    var next = {}
    for (var k in apps) next[k] = apps[k]
    next[cls] = c
    apps = next
    runner.run(["hyprctl", "eval", Glass.appRuleLua(cls, c[0], c[1])], null)
    applyAppNow(cls, c[0])
    persistTimer.restart()
  }
  function removeApp(cls) {
    if (!apps[cls]) return
    var next = {}
    for (var k in apps) if (k !== cls) next[k] = apps[k]
    apps = next
    applyAppNow(cls, 1)
    persistTimer.restart()
    reloadSoon.restart()
  }
  function applyAppNow(cls, value) {
    runner.sh('for a in $(hyprctl clients -j | jq -r --arg c "$1" \'.[] | select(.class == $c) | .address\'); do '
      + '[[ $a =~ ^0x[0-9a-fA-F]+$ ]] && [[ $2 =~ ^[0-9.]+$ ]] && hyprctl dispatch "hl.dsp.window.set_prop({ window = \\"address:$a\\", prop = \\"opacity\\", value = \\"$2\\" })" >/dev/null; done',
      [cls, String(Number(value))], null)
  }
  Timer { id: reloadSoon; interval: 1200; onTriggered: root.runner.run(["hyprctl", "reload"], null) }

  function resetAll() {
    overrides = ({})
    monitors = ({})
    glass = null
    border = null
    apps = ({})
    stateFile.setText("{\"options\": {}, \"monitors\": {}, \"glass\": null, \"border\": null, \"apps\": {}}\n")
    luaFile.setText("-- Control Center: no window settings overridden.\n")
    runner.run(["hyprctl", "reload"], function() { refreshLater.restart() })
  }

  Timer {
    id: persistTimer
    interval: 600
    onTriggered: {
      stateFile.setText(JSON.stringify({ options: root.overrides, monitors: root.monitors, glass: root.glass, border: root.border, apps: root.apps }, null, 2) + "\n")
      luaFile.setText(Spec.overridesFile(root.overrides, root.monitors)
        + (root.glass ? "\n-- Glass look (hyprglass), from the Glass page\n" + Glass.savedLua(root.glass) : "")
        + (root.border ? "\n-- Glass border, from the Glass page (rim follows the wallpaper: " + (root.border.followWallpaper ? "yes" : "no") + ")\n" + Glass.borderLua(root.border) : "")
        + (Object.keys(root.apps).length ? "\n-- See-through apps, from the Glass page\n" + Glass.appsLua(root.apps) : ""))
    }
  }

  Timer { id: refreshLater; interval: 400; onTriggered: root.refresh() }

  FileView {
    id: stateFile
    path: root.statePath
    blockLoading: true
    // The quick panel and the settings window each hold an instance.
    watchChanges: true
    onFileChanged: reload()
    printErrors: false
    atomicWrites: true
    onLoaded: {
      try {
        var o = JSON.parse(text())
        var opts = o.options || {}
        var clean = {}
        for (var k in opts) {
          var v = Spec.coerce(k, opts[k])
          if (v !== undefined) clean[k] = v
        }
        root.overrides = clean
        var mons = {}
        for (var m in (o.monitors || {})) {
          var c = Spec.cleanMonitor(m, o.monitors[m])
          if (c) mons[m] = c
        }
        root.monitors = mons
        if (o.glass && typeof o.glass === "object") {
          var g = {}
          Glass.SETTINGS.forEach(function(s) { var v = Glass.clean(s.key, o.glass[s.key]); if (v !== undefined) g[s.key] = v })
          root.glass = g
        } else root.glass = null
        root.border = o.border && typeof o.border === "object" ? Glass.cleanBorder(o.border) : null
        root.apps = Glass.cleanApps(o.apps)
      } catch (e) { root.overrides = ({}) }
    }
  }

  FileView {
    id: luaFile
    path: root.overridesPath
    printErrors: false
    atomicWrites: true
  }

  Process {
    id: mkState
    command: ["mkdir", "-p", root.home + "/.local/state/omarchy/control-center"]
    running: true
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (event.name === "configreloaded") refreshLater.restart()
    }
  }

  Component.onCompleted: { refresh(); checkInclude() }
}
