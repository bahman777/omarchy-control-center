import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Bordered action button sized for rows and page headers.
Button {
  bordered: true
  foreground: Commons.Color.menu.text
  fontFamily: Style.font.menuFamily
  fontSize: Style.font.bodySmall
  property bool ccFocusable: visible
  function ccActivate() { clicked() }
}
