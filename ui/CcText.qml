import QtQuick
import qs.Commons

import qs.Commons as Commons
// Plain-text label: nothing bound here is ever interpreted as markup.
Text {
  textFormat: Text.PlainText
  color: Commons.Color.menu.text
  font.family: Style.font.menuFamily
  font.pixelSize: Style.font.body
  elide: Text.ElideRight
  renderType: Text.NativeRendering
}
