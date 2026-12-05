import QtQuick

// The panel as the Omarchy shell sees it. The shell lets any program of the
// person's call a function of this item by name with one argument
// (`omarchy-shell shell call dpetrariu.omafin <function> <argument>`), so the
// only functions here are the ones meant to be called that way: open, close
// and navigate, which moves around and never marks, plays, deletes or
// changes anything. Everything the window does lives in App, one level in,
// where no such call reaches.
Item {
  id: panel

  property var shell: null
  property var manifest: null
  property var service: null
  readonly property bool opened: app.opened
  // For the off-screen tests, which drive the window itself.
  readonly property alias inner: app

  function open(payloadJson) { return app.open(payloadJson) }
  function close() { return app.close() }
  function navigate(id) { return app.navigate(id) }

  App {
    id: app
    shell: panel.shell
    manifest: panel.manifest
    service: panel.service
  }
}
