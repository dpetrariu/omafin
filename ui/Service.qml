import QtQuick
import Quickshell
import Quickshell.Io
import "backend"
import "lib/Format.js" as Format

// Lives as long as the shell does. Owns the backend process, the settings,
// the account and the libraries, so the window opens onto data it already
// has. Playback state is reported by the backend, which keeps a session
// going while mpv plays even with the window shut.
Item {
  id: root

  visible: false
  width: 0
  height: 0

  // Injected by the shell. Settings arrive later from the bar widget.
  property var shell: null
  property var manifest: null
  property var pluginRegistry: null
  property var barWidgetRegistry: null

  readonly property string pluginDir: decodeURIComponent(String(Qt.resolvedUrl("..")).replace(/^file:\/\//, "")).replace(/\/$/, "")
  // Set only by the tests' own shell (tests/ui/shell.qml, from OMAFIN_BIN):
  // a backend to run as it is. The installed plugin reads no such setting
  // from anywhere, so nothing outside can switch the check below off.
  property string developmentExecutable: ""
  readonly property string executable: developmentExecutable || (pluginDir + "/bin/omafin")
  readonly property string version: manifest && manifest.version ? String(manifest.version) : "0.1.0"

  // ---------------------------------------------------------------- backend

  // The plugin runs only a backend it can account for, and finds out without
  // running it: scripts/fetch-backend.sh --check compares bin/omafin with the
  // checksum committed in backend.sha256 for this version. A missing file, an
  // older version or anything else is never executed; the pinned build is
  // downloaded in its place. The one exception is a build made on this
  // computer, which `make install` marks with its own checksum: that is the
  // person's own, is asked for its version and never replaced. OMAFIN_BIN
  // (tests, development) names a backend to run as it is.
  //
  // The check answers on two channels, a line of text and the exit status,
  // and is believed only when both say the same thing; a check that failed
  // to find out is a failure here, never a yes.
  //
  // And the answer is not what starts the backend. It only decides what this
  // file shows and whether to download. The backend is always started
  // through scripts/fetch-backend.sh --run, which makes the comparison itself
  // and runs bin/omafin only when it holds: on the first start, on every
  // restart after a crash, and for the version question to a build made here.
  readonly property bool developmentBinary: developmentExecutable !== ""
  readonly property string checkScript: pluginDir + "/scripts/fetch-backend.sh"
  // How bin/omafin is run: checked first, by the script, in one step.
  function checkedCommand(args) {
    return developmentBinary ? [executable].concat(args) : ["bash", checkScript, "--run"].concat(args)
  }
  property string backendState: "checking"   // checking | downloading | ready | failed | outdated
  property string backendMessage: ""
  property string binaryVersion: ""
  // bin/omafin is a build made on this computer (make install).
  property bool devCheckout: false
  // Set once a download has finished, so a backend that still does not match
  // afterwards is reported instead of downloaded again and again.
  property bool justFetched: false
  // The backend stopped and is due to start again once it has been checked.
  property bool restartPending: false
  readonly property bool binaryChecked: backendState !== "checking"
  readonly property bool binaryPresent: backendState === "ready"

  function checkBinary() {
    backendState = "checking"
    binaryVersion = ""
    // A Process whose program does not exist never reports an exit, so the
    // override is looked for before it is run; the check script is run by
    // bash, which is always there.
    if (developmentBinary) existsProbe.running = true
    else pinProbe.running = true
  }

  function fetchBinary() {
    backendState = "downloading"
    backendMessage = ""
    fetcher.running = true
  }

  // The backend may run: start it again if it was waiting for the check.
  function backendChecked() {
    if (!restartPending) return
    restartPending = false
    rustBackend.launch()
  }

  // scripts/fetch-backend.sh limits its own download to this many seconds
  // (and to a size). The watchdog below is the outer guard: if the script is
  // still running a little after that, it is stopped and the download fails.
  readonly property int fetchMaxSeconds: {
    var n = parseInt(Quickshell.env("OMAFIN_FETCH_MAX_SECONDS") || "", 10)
    return n > 0 ? n : 300
  }

  Timer {
    id: fetchWatchdog
    interval: (root.fetchMaxSeconds + 15) * 1000
    running: fetcher.running
    onTriggered: {
      root.backendMessage = "Downloading the backend took longer than " + root.fetchMaxSeconds + " seconds; giving up"
      root.backendState = "failed"
      fetcher.running = false
    }
  }

  // Is bin/omafin the build pinned for this version, or one made here? The
  // script reads the file and compares checksums; it runs nothing. Each
  // answer is a line and a status that must agree (see the script).
  Process {
    id: pinProbe
    property string answer: ""
    command: ["bash", root.checkScript, "--check", root.version]
    onStarted: answer = ""
    stdout: SplitParser {
      onRead: data => pinProbe.answer = String(data).trim()
    }
    stderr: SplitParser {
      onRead: data => root.backendMessage = String(data)
    }
    onExited: function(code) {
      var fetched = root.justFetched
      root.justFetched = false
      var said = pinProbe.answer
      pinProbe.answer = ""
      var pinned = code === 0 && said === "omafin-backend: pinned " + root.version
      var builtHere = code === 10 && said === "omafin-backend: built-here"
      var absent = code === 1 && said === "omafin-backend: absent"
      root.devCheckout = builtHere
      if (pinned) {
        root.binaryVersion = root.version
        root.backendMessage = ""
        root.backendState = "ready"
        root.backendChecked()
      } else if (builtHere) {
        versionProbe.running = true
      } else if (!absent) {
        // No checksum for this version, no build for this machine, or the
        // check itself failed. Nothing is run and nothing is downloaded.
        root.backendState = "failed"
        if (!root.backendMessage) root.backendMessage = "The backend could not be checked (" + code + ")"
      } else if (fetched) {
        root.backendState = "failed"
        root.backendMessage = "The downloaded backend does not match the checksum in backend.sha256"
      } else {
        root.fetchBinary()
      }
    }
  }

  // OMAFIN_BIN: is the file there at all?
  Process {
    id: existsProbe
    command: ["test", "-x", root.executable]
    onExited: function(code) {
      if (code === 0) {
        versionProbe.running = true
      } else {
        root.backendState = "failed"
        root.backendMessage = "OMAFIN_BIN does not exist: " + root.executable
      }
    }
  }

  // A build made here, or OMAFIN_BIN: ask it for its version. The build made
  // here is compared with its note once more by the script that runs it.
  Process {
    id: versionProbe
    command: root.checkedCommand(["version"])
    stdout: SplitParser {
      onRead: data => {
        var m = /^omafin (\S+) /.exec(String(data))
        if (m) root.binaryVersion = m[1]
      }
    }
    onExited: function(code) {
      if (root.developmentBinary) {
        root.backendState = code === 0 ? "ready" : "failed"
        root.backendMessage = code === 0 ? "" : "OMAFIN_BIN does not run: " + root.executable
      } else if (code === 0 && root.binaryVersion === root.version) {
        root.backendMessage = ""
        root.backendState = "ready"
      } else {
        // Say so, never replace it.
        root.backendState = code === 0 ? "outdated" : "failed"
        root.backendMessage = code === 0
          ? "The backend built here is " + root.binaryVersion + " but the plugin is " + root.version + "; run make install"
          : "The backend built here does not run; build it again: make install"
      }
      if (root.backendState !== "failed") root.backendChecked()
    }
  }

  Process {
    id: fetcher
    command: ["bash", root.checkScript, root.version]
    stderr: SplitParser {
      onRead: data => root.backendMessage = String(data)
    }
    onExited: function(code) {
      if (code === 0) {
        root.justFetched = true
        root.checkBinary()
        return
      }
      root.backendState = "failed"
      if (!root.backendMessage) root.backendMessage = "Downloading the backend failed (" + code + ")"
    }
  }

  // The launcher entry and its icon. The installer adds them, but a plugin
  // added with `omarchy plugin add` never ran it, so every start makes sure
  // they are there. The script writes what is missing and brings up to date
  // what Omafin itself wrote; a file of the person's own under one of those
  // names, or one they edited, is left exactly as it is.
  Process {
    id: launcherInstaller
    command: ["bash", root.pluginDir + "/scripts/install-launcher.sh"]
  }

  readonly property alias backend: rustBackend
  Backend {
    id: rustBackend
    executable: root.backendState === "ready" || root.backendState === "outdated" ? root.executable : ""
    command: root.checkedCommand(["serve"])
    checkedRestarts: true
    // The backend stopped. Check the file again before it is run again.
    onRestartDue: {
      root.restartPending = true
      root.checkBinary()
    }
    onNotification: function(method, params) {
      if (method === "server.changed") root.refreshServer()
      else if (method === "playback.changed") root.playbackChanged(params)
      else if (method === "downloads.changed") root.downloadChanged(params)
    }
  }
  readonly property bool ready: rustBackend.ready
  readonly property string mediaBase: rustBackend.info ? String(rustBackend.info.mediaBase) : ""
  readonly property bool mpvAvailable: !!rustBackend.info && rustBackend.info.mpv === true

  function call(method, params, callback) {
    rustBackend.call(method, params || {}, callback)
  }

  onReadyChanged: if (ready) {
    refreshServer()
    loadDownloads()
  }

  // ---------------------------------------------------------------- settings

  property var settings: ({})
  property bool signedIn: false
  property string tokenStorage: ""
  property bool settingsLoaded: false
  readonly property bool configured: signedIn && !!settings && (!!settings.serverUrl || !!settings.externalUrl)
  readonly property var uiPrefs: settings && settings.ui ? settings.ui : ({})
  readonly property var playbackPrefs: settings && settings.playback ? settings.playback : ({})

  function applySettingsResponse(result) {
    if (!result) return
    settings = result.settings || ({})
    signedIn = result.signedIn === true
    tokenStorage = String(result.tokenStorage || "")
    settingsLoaded = true
  }

  function loadSettings(callback) {
    call("settings.get", {}, function(result, error) {
      if (!error) root.applySettingsResponse(result)
      if (typeof callback === "function") callback(result, error)
    })
  }

  function updateSettings(patch, callback) {
    call("settings.update", { patch: patch }, function(result, error) {
      if (!error) root.applySettingsResponse(result)
      if (typeof callback === "function") callback(result, error)
    })
  }

  // Window preferences are saved a moment after the last change.
  property var pendingPrefs: ({})
  function setPref(key, value) {
    var next = Object.assign({}, pendingPrefs)
    next[key] = value
    pendingPrefs = next
    var merged = Object.assign({}, settings)
    merged.ui = Object.assign({}, uiPrefs)
    merged.ui[key] = value
    settings = merged
    prefTimer.restart()
  }
  function pref(key, fallback) {
    var value = uiPrefs[key]
    return value === undefined || value === null ? fallback : value
  }
  Timer {
    id: prefTimer
    interval: 600
    onTriggered: {
      var patch = root.pendingPrefs
      root.pendingPrefs = ({})
      root.call("settings.update", { patch: { ui: patch } }, function() {})
    }
  }

  // Bar widget settings travel through here, since the shell hands them to
  // the widget and not to the service.
  property var barSettings: ({})
  readonly property bool showBarIcon: barSettings.showBarIcon !== false
  function applySettings(values) {
    barSettings = values || ({})
  }

  // ---------------------------------------------------------------- server

  property var overview: null
  property string serverError: ""
  property bool serverLoading: false
  readonly property var user: overview ? overview.user : null
  readonly property var views: overview && overview.views ? overview.views : []
  readonly property string serverName: overview && overview.server ? String(overview.server.name || "") : String(settings.serverName || "")
  readonly property string serverVersion: overview && overview.server ? String(overview.server.version || "") : ""
  readonly property string route: overview && overview.route ? String(overview.route.route || "") : ""
  readonly property bool online: overview !== null && serverError === ""

  // The overview is asked for once at start, so a server that was out of
  // reach then has to be asked again: on a timer while the window is open,
  // and as soon as any view gets an answer from it (serverReached).
  Timer {
    interval: 15000
    repeat: true
    running: root.windowOpen && root.ready && root.configured && !root.online
    onTriggered: if (!root.serverLoading) root.refreshServer()
  }
  function serverReached() {
    if (ready && configured && !online && !serverLoading) refreshServer()
  }

  function refreshServer() {
    loadSettings(function() {
      if (!root.configured) {
        root.overview = null
        return
      }
      root.serverLoading = true
      root.call("server.overview", {}, function(result, error) {
        root.serverLoading = false
        if (error) {
          root.serverError = error.message
          return
        }
        root.serverError = ""
        root.overview = result
        root.libraryRevision++
      })
    })
  }

  // Bumped whenever watched marks, favourites or progress changed underneath
  // the views, so they reload what they show.
  property int libraryRevision: 0
  function libraryChanged() {
    libraryRevision++
  }

  // ---------------------------------------------------------------- playback

  // mpv plays outside the window; when it stops, the window's rows change.
  property var externalPlayback: null
  signal playbackFinished(var params)
  function playbackChanged(params) {
    if (!params) return
    if (params.state === "playing") {
      externalPlayback = params
    } else {
      externalPlayback = null
      libraryChanged()
      playbackFinished(params)
    }
  }

  // ---------------------------------------------------------------- downloads

  // Every download by item id, kept current by the backend's events.
  property var downloads: ({})
  property string downloadsRootFull: ""
  // The folder as people write it: ~ for the home folder.
  readonly property string downloadsRoot: {
    var home = String(Quickshell.env("HOME") || "")
    return home && downloadsRootFull.indexOf(home + "/") === 0 ? "~" + downloadsRootFull.slice(home.length) : downloadsRootFull
  }
  property real downloadsFree: 0
  readonly property var downloadList: Object.keys(downloads).map(function(k) { return downloads[k] })
  readonly property var activeDownload: downloadList.filter(function(d) { return d.state === "downloading" })[0] || null
  readonly property int downloadsWaiting: downloadList.filter(function(d) { return d.state === "queued" || d.state === "downloading" }).length
  readonly property int downloadsDone: downloadList.filter(function(d) { return d.state === "done" }).length

  function loadDownloads() {
    call("downloads.list", {}, function(result, error) {
      if (error) return
      var map = {}
      for (var i = 0; i < result.entries.length; i++) map[result.entries[i].id] = result.entries[i]
      root.downloads = map
      root.downloadsRootFull = String(result.root || "")
      root.downloadsFree = Number(result.free || 0)
    })
  }

  function downloadChanged(params) {
    if (!params) return
    var next = Object.assign({}, downloads)
    if (params.removed) delete next[params.removed]
    else if (params.entry && params.entry.id) {
      var before = downloads[params.entry.id]
      next[params.entry.id] = params.entry
      if (params.entry.state === "done" && before && before.state !== "done")
        notify("Downloaded " + Format.cardTitle(params.entry.card), "Ready to watch, even offline")
    }
    downloads = next
  }

  function notify(title, body) {
    Quickshell.execDetached(["notify-send", "--app-name=Omafin", "--icon=multimedia-video-player", "--", title, body])
  }

  function downloadOf(id) {
    return id && downloads[id] ? downloads[id] : null
  }

  // ---------------------------------------------------------------- media

  // An image the backend described as { id, tag }, at about this many
  // pixels wide. Jellyfin images are served by tag, so a new picture gets a
  // new address and the cache never shows a stale one.
  function imageUrl(image, kind, width) {
    if (!mediaBase || !image || !image.id || !image.tag) return ""
    return mediaBase + "/img/" + image.id + "/" + kind + "?tag=" + image.tag + "&w=" + Math.round(width || 400)
  }
  function mediaUrl(path) {
    return mediaBase && path ? mediaBase + path : ""
  }

  // ---------------------------------------------------------------- window

  property bool windowOpen: false
  function openWindow(payload) {
    if (shell && typeof shell.summon === "function") shell.summon("dpetrariu.omafin", JSON.stringify(payload || {}))
  }

  // After the shell has handed over the manifest, which carries the version.
  Component.onCompleted: Qt.callLater(function() {
    root.checkBinary()
    launcherInstaller.running = true
  })
  Component.onDestruction: rustBackend.shutdown()
}
