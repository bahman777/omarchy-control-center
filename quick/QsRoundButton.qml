import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Rectangle {
  id: b
  property string icon: ""
  property string tip: ""
  property bool active: false
  // Keyboard cursor contract (see QuickContent.moveCursor).
  property bool ccFocusable: visible
  property bool hasCursor: false
  function ccActivate() { clicked() }
  signal clicked()

  width: Style.space(38); height: width; radius: Style.cornerRadius > 0 ? width / 2 : 0
  color: active ? Commons.Color.accent : Qt.rgba(Commons.Color.menu.text.r, Commons.Color.menu.text.g, Commons.Color.menu.text.b, mouse.containsMouse || hasCursor ? 0.16 : 0.08)
  border.width: hasCursor ? 2 : 0
  border.color: Commons.Color.accent
  GlassShadow { visible: b.color.a > 0.01; depth: 1 }
  Glass { visible: b.color.a > 0.01; strong: b.active }
  Text {
    anchors.centerIn: parent
    textFormat: Text.PlainText
    text: b.icon
    color: b.active ? Qt.rgba(Commons.Color.menu.background.r, Commons.Color.menu.background.g, Commons.Color.menu.background.b, 1) : Commons.Color.menu.text
    font.family: Style.font.family
    font.pixelSize: Style.font.icon
  }
  MouseArea { id: mouse; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: b.clicked() }
  PanelToolTip { visible: b.tip !== "" && (mouse.containsMouse || b.hasCursor); text: b.tip }
}
