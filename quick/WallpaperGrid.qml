import QtQuick
import Quickshell
import qs.Commons

import qs.Commons as Commons
// The current theme's backgrounds plus your own (the same two folders
// `omarchy theme bg next` cycles through), as thumbnails. Clicking one sets
// it with Omarchy's command; the one in use is outlined. Thumbnails come from
// Omarchy's own background picker (its list.sh), which also makes a still
// for each video (ffmpegthumbnailer, cached in ~/.cache/omarchy/image-selector);
// videos then show that frame with a play mark. Without list.sh the files
// themselves are listed and videos get the play mark alone.
// The grid re-reads while it's on screen, so a background set elsewhere
// (Choose a picture…, Omarchy's picker or shortcut) shows up and is outlined.
Column {
  id: grid
  required property var runner
  property int columns: 3
  property var items: []          // [{ path, name, video, thumb }]
  property string current: ""
  property bool loading: false
  readonly property color fg: Commons.Color.menu.text
  spacing: Style.space(8)
  width: parent ? parent.width : 300

  readonly property string listScript: "/usr/share/omarchy/shell/plugins/image-picker/list.sh"

  function refresh() {
    if (loading) return
    loading = true
    runner.run(["sh", "-c",
      "t=$(cat \"$HOME/.local/state/omarchy/current/theme.name\" 2>/dev/null); " +
      "readlink -f \"$HOME/.local/state/omarchy/current/background\" 2>/dev/null; echo @@; " +
      "d1=\"$HOME/.config/omarchy/backgrounds/$t\"; d2=\"$HOME/.local/state/omarchy/current/theme/backgrounds\"; " +
      "if [ -n \"$t\" ] && [ -x \"$1\" ]; then \"$1\" \"$d1\n$d2\"; else " +
      "find -L \"$d1/\" \"$d2/\" -maxdepth 1 -type f " +
      "\\( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.mov' \\) 2>/dev/null | sort; fi",
      "wallpapers", listScript],
      function(code, out) {
        grid.loading = false
        var s = String(out), i = s.indexOf("@@")
        if (i < 0) return
        grid.current = s.slice(0, i).trim()
        var seen = {}
        var list = s.slice(i + 2).split("\n").map(function(l) {
          var f = l.split("\t")
          return { path: (f[0] || "").trim(), thumb: (f[1] || f[0] || "").trim() }
        }).filter(function(e) {
          if (!e.path || seen[e.path]) return false
          seen[e.path] = true
          return true
        }).map(function(e) {
          var video = /\.(mp4|m4v|webm|mov|mkv|avi)$/i.test(e.path)
          return { path: e.path, name: e.path.replace(/^.*\//, "").replace(/\.[^.]+$/, ""), video: video,
                   thumb: video && e.thumb === e.path ? "" : e.thumb }
        })
        // Only a real change replaces the model: rebuilding every tile on each
        // re-read would make the thumbnails flicker.
        if (JSON.stringify(list) !== JSON.stringify(grid.items)) grid.items = list
      })
  }
  Component.onCompleted: refresh()
  Timer { interval: 2000; repeat: true; running: grid.visible; onTriggered: grid.refresh() }

  function set(path) {
    current = path
    runner.run(["omarchy-theme-bg-set", path], function() { grid.refresh() })
  }

  Grid {
    id: tiles
    width: parent.width
    columns: grid.columns
    spacing: Style.space(8)
    readonly property real cellW: (width - spacing * (columns - 1)) / columns
    Repeater {
      model: grid.items
      delegate: Rectangle {
        id: tile
        required property var modelData
        readonly property bool isCurrent: grid.current === modelData.path
        width: tiles.cellW
        height: Math.round(width * 0.62)
        radius: Style.space(8)
        color: Qt.rgba(grid.fg.r, grid.fg.g, grid.fg.b, 0.08)
        border.width: isCurrent ? 3 : (mouse.containsMouse ? 1 : 0)
        border.color: isCurrent ? Commons.Color.accent : Qt.rgba(grid.fg.r, grid.fg.g, grid.fg.b, 0.4)
        clip: true
        Image {
          anchors.fill: parent
          anchors.margins: tile.isCurrent ? 3 : 0
          visible: tile.modelData.thumb !== ""
          // Each path segment escaped: a name like "th?id=…jpg" (Bing) would
          // otherwise be cut at the "?" and load nothing.
          source: tile.modelData.thumb ? "file://" + tile.modelData.thumb.split("/").map(encodeURIComponent).join("/") : ""
          sourceSize.width: 320
          sourceSize.height: 200
          fillMode: Image.PreserveAspectCrop
          asynchronous: true
          cache: false
        }
        // Play mark: centred on a blank tile, or as a small badge on the
        // video's still.
        Rectangle {
          visible: tile.modelData.video && tile.modelData.thumb !== ""
          anchors { left: parent.left; bottom: parent.bottom; margins: Style.space(6) }
          width: Style.space(22); height: width; radius: width / 2
          color: Qt.rgba(0, 0, 0, 0.55)
          Text {
            anchors.centerIn: parent
            text: String.fromCodePoint(0xF040A)
            color: "white"
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }
        Text {
          anchors.centerIn: parent
          visible: tile.modelData.video && tile.modelData.thumb === ""
          text: String.fromCodePoint(0xF040A)
          color: grid.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.iconLarge
        }
        Rectangle {
          visible: tile.isCurrent
          anchors { right: parent.right; bottom: parent.bottom; margins: Style.space(6) }
          width: Style.space(18); height: width; radius: width / 2
          color: Commons.Color.accent
          Text {
            anchors.centerIn: parent
            text: ""
            color: Qt.rgba(Commons.Color.menu.background.r, Commons.Color.menu.background.g, Commons.Color.menu.background.b, 1)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }
        MouseArea {
          id: mouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: grid.set(tile.modelData.path)
        }
        // Keyboard cursor contract (see QuickContent.moveCursor).
        property bool ccFocusable: visible
        property bool hasCursor: false
        function ccActivate() { grid.set(modelData.path) }
        Rectangle {
          anchors.fill: parent
          radius: parent.radius
          color: "transparent"
          border.width: tile.hasCursor ? 2 : 0
          border.color: Commons.Color.accent
        }
      }
    }
  }

  Text {
    visible: grid.items.length === 0
    text: "This theme has no backgrounds yet"
    color: Qt.rgba(grid.fg.r, grid.fg.g, grid.fg.b, 0.6)
    font.family: Style.font.menuFamily
    font.pixelSize: Style.font.bodySmall
  }
}
