import QtQuick
import Quickshell
import Quickshell.Io

// Hotel / airport / airplane Wi-Fi: when NetworkManager finds a sign-in page
// ("portal"), open it automatically, the way macOS does. Omarchy's own
// omarchy-network-captive-portal does the work: it pauses a Tailscale exit
// node (which would otherwise tunnel the sign-in page past the hotel and
// never show it), opens the page in a small window, closes it once online and
// turns the exit node back on. It holds a lock, so a second call only brings
// the window back.
//
// Listens to `nmcli monitor` (NetworkManager's own change events), so nothing
// polls. Opens once per transition into "portal": joining a hotel network, or
// the hotel's sign-in running out later in the day.
Scope {
  id: portal

  // Omarchy's connectivity URL (default/hypr NetworkManager config); a portal
  // redirects it to the sign-in page. Plain http on purpose.
  readonly property string probeUrl: "http://ping.omacom.io/nm-check.txt"
  property string connectivity: "unknown"   // full | portal | limited | none | unknown
  property bool started: false

  function open() {
    Quickshell.execDetached(["omarchy-network-captive-portal", probeUrl])
  }

  function set(state) {
    var was = connectivity
    connectivity = state
    if (started && state === "portal" && was !== "portal") open()
  }

  // Current state once at start-up (no auto-open for a portal that was
  // already there before the shell started).
  Process {
    running: true
    environment: ({ LC_ALL: "C" })
    command: ["nmcli", "-t", "-f", "CONNECTIVITY", "general"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: { portal.connectivity = String(text).trim() || "unknown"; portal.started = true }
    }
  }

  Process {
    id: monitor
    running: true
    environment: ({ LC_ALL: "C" })              // nmcli translates its messages
    command: ["nmcli", "monitor"]
    stdout: SplitParser {
      onRead: function(line) {
        var m = /Connectivity is now '([a-z]+)'/.exec(line)
        if (m) portal.set(m[1])
        // A network just came up ("wlan0: connected"): NetworkManager's own
        // re-check can take a minute (seen at the Hyatt, Dec 2026), so ask
        // it to probe now and a few more times while the portal settles.
        else if (/^[^ :]+: connected$/.test(String(line).trim())) { portal.probes = 0; probe.restart() }
      }
    }
    onRunningChanged: if (!running) restart.start()
  }
  // Probes 2, 6, 12, 20 and 30 s after a network comes up; the answer arrives
  // through the monitor above ("Connectivity is now ...").
  property int probes: 0
  readonly property var probeDelays: [2000, 4000, 6000, 8000, 10000]
  Timer {
    id: probe
    interval: portal.probeDelays[Math.min(portal.probes, portal.probeDelays.length - 1)]
    onTriggered: {
      Quickshell.execDetached(["timeout", "8", "nmcli", "networking", "connectivity", "check"])
      portal.probes++
      if (portal.probes < portal.probeDelays.length) probe.restart()
    }
  }

  // NetworkManager restarted (or nmcli died): listen again.
  Timer { id: restart; interval: 5000; onTriggered: monitor.running = true }
}
