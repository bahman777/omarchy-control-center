import QtQuick
import Quickshell
import Quickshell.Io

// Hotel / airport / airplane Wi-Fi: when NetworkManager finds a sign-in page
// ("portal"), show a notification with a "Sign in" button. Only that click
// (an explicit user action, as in Omarchy's own network panel) runs
// omarchy-network-captive-portal, because the helper pauses a Tailscale exit
// node and MagicDNS while the page is open (they would otherwise tunnel the
// sign-in page past the hotel), then turns them back on once online. It holds
// a lock, so a second click only brings the window back.
//
// Listens to `nmcli monitor` (NetworkManager's own change events), so nothing
// polls. Notifies once per transition into "portal": joining a hotel network,
// or the hotel's sign-in running out later in the day.
Scope {
  id: portal

  // Omarchy's connectivity URL (default/hypr NetworkManager config); a portal
  // redirects it to the sign-in page. Plain http on purpose.
  readonly property string probeUrl: "http://ping.omacom.io/nm-check.txt"
  property string connectivity: "unknown"   // full | portal | limited | none | unknown
  property bool started: false

  function open() {
    // argv, and a fixed HTTP URL: nothing from the portal is trusted
    Quickshell.execDetached(["omarchy-network-captive-portal", probeUrl])
  }

  function set(state) {
    var was = connectivity
    connectivity = state
    if (started && state === "portal" && was !== "portal" && !ask.running) ask.running = true
  }

  // The notification; notify-send prints the chosen action's name and exits
  // when it is clicked or dismissed. Nothing runs unless "Sign in" is pressed.
  Process {
    id: ask
    command: ["notify-send", "--app-name=Wi-Fi", "--icon=network-wireless",
              "--action=signin=Sign in",
              "Wi-Fi sign-in required",
              "This network wants you to sign in. Signing in pauses a Tailscale exit node and MagicDNS until you're online."]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (String(text).trim() === "signin" && portal.connectivity === "portal") portal.open()
    }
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
