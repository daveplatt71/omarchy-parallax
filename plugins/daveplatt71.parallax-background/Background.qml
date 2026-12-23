import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import QtQuick.Effects
import QtQuick.Shapes
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property bool suspended: false
  readonly property string home: Quickshell.env("HOME")
  readonly property string stateHome: home + "/.local/state"
  readonly property string currentBackgroundLink: stateHome + "/omarchy/current/background"
  readonly property string currentThemeBackgrounds: stateHome + "/omarchy/current/theme/backgrounds"

  property string currentBackground: ""
  property string displayedBackground: ""
  property string incomingBackground: ""
  property string oldBackground: ""
  // A theme switch names its next background before it has staged the rest of
  // the theme, so the incoming frame can decode while that work runs. A large
  // WebP takes ~130ms to decode at any sourceSize, which the reveal would
  // otherwise wait out after the transition arrives.
  property string preparedBackground: ""
  // The prepare and transition calls travel as separate IPC clients, so a
  // prepare can land after its transition. The path it names then must not be
  // decoded again.
  property string lastTransitionPath: ""
  // Native pixel size per wallpaper path, read from the file header before
  // the image loads. Decoding at screen size only saves memory for wallpapers
  // at least as large as the screen: with PreserveAspectCrop Qt scales the
  // decode up to cover sourceSize, so a smaller wallpaper would cost the
  // screen's worth of pixels instead of its own.
  property var nativeSizes: ({})
  property var seenPathSignatures: ({})
  property var sizeQueue: []
  property bool finishingTransition: false
  property int backgroundVersion: 0
  property int reloadVersion: 0
  property int revealStartedVersion: -1
  property int pendingThemeVersion: -1
  property string pendingColorsRaw: ""
  property string pendingShellRaw: ""
  property real revealProgress: 1
  readonly property bool ready: {
    if (isVideo(displayedBackground)) return true
    if (backgrounds.instances.length === 0) return false
    for (var panel of backgrounds.instances) {
      if (!panel.backgroundReady) return false
    }
    return true
  }

  function isVideo(path) {
    return Util.isVideoPath(path)
  }

  function imageUrl(path) {
    return Util.fileUrl(path)
  }

  function panelForScreen(screen) {
    if (!screen) return null
    for (var panel of backgrounds.instances) {
      if (panel.screen && (panel.screen === screen || panel.screen.name === screen.name)) return panel
    }
    return null
  }

  // Returns the desktop background's QQuickPixmapCache descriptor for a still
  // wallpaper on screen once that panel's decoded image is ready, or null when
  // another renderer (video), layered parallax mode, an in-flight transition
  // or decode, an unsized or missing panel, or a newer on-disk file signature
  // means the desktop cache cannot satisfy the request yet.
  function stillCacheEntry(screen, path, signature) {
    if (!screen || !path || !signature || suspended || isVideo(path)) return null
    if (layeredModeActive) return null
    if (displayedBackground !== path) return null
    var meta = nativeSizes[path]
    if (!meta || !meta.signature || meta.signature !== signature) return null
    var panel = panelForScreen(screen)
    if (!panel || !panel.backgroundReady) return null
    var size = panel.decodeSize(path)
    if (size.width <= 0 || size.height <= 0) return null
    return {
      version: reloadVersion,
      width: size.width,
      height: size.height,
      ready: true
    }
  }

  // True while this screen's desktop panel is actively resolving, probing, or
  // decoding path on its own base image (not during an animated reveal of a
  // different wallpaper). Lets the unlocked lock-service preload wait for the
  // desktop's in-flight decode instead of firing a duplicate startup decode.
  function stillPending(screen, path, signature) {
    if (!screen || !path || suspended || isVideo(path)) return false
    if (layeredModeActive) return false
    if (displayedBackground !== "" && displayedBackground !== path) return false
    var panel = panelForScreen(screen)
    if (!panel) return false
    if (displayedBackground === "") return readlinkProc.running
    if (panel.backgroundReady || panel.backgroundFailed) return false
    var meta = nativeSizes[path]
    if (meta === undefined) return sizeProbe.running || sizeQueue.indexOf(path) !== -1
    if (signature && (!meta.signature || meta.signature !== signature)) return false
    var size = panel.decodeSize(path)
    return size.width > 0 && size.height > 0
  }

  function refreshBackground() {
    if (!readlinkProc.running) readlinkProc.running = true
  }

  // The desktop must never be left without a wallpaper. A path that stops
  // loading, say one that ran through a theme since replaced, is resolved
  // again from the background link, which a theme switch always repoints.
  // Only a different path is taken, so a file that is there but unreadable
  // cannot loop. Resolving runs out of process, so a background chosen in the
  // meantime wins over what it finds; if that one fails too, it is resolved
  // in turn once the running lookup is done.
  property string failedBackground: ""
  property int recoverVersion: -1

  function recoverBackground(failedPath) {
    if (!failedPath || failedPath !== displayedBackground) return
    failedBackground = failedPath
    if (recoverProc.running) return
    recoverVersion = backgroundVersion
    recoverProc.running = true
  }

  function finishRecovery(path) {
    path = String(path || "").trim()
    var failedPath = failedBackground
    failedBackground = ""
    if (recoverVersion !== backgroundVersion) {
      recoverBackground(failedPath)
      return
    }
    if (!path || path === failedPath) return
    setBackground(path, true)
  }

  function setBackground(path, instant) {
    if (instant) reloadVersion += 1
    transitionBackground("", path, path, instant, instant)
  }

  function transitionBackground(fromPath, path, finalPath, instant, force) {
    path = String(path || "").trim()
    finalPath = String(finalPath || path).trim()
    fromPath = String(fromPath || "").trim()
    if (!path || (!force && finalPath === currentBackground)) return
    // Layered scenes render without a reveal: the mask stack stays hidden
    // while the sidecar stack is up, so the switch is instant instead.
    if (root.layeredModeActive) instant = true
    if (path !== preparedBackground) preparedBackground = ""
    preparedBackgroundTimer.stop()
    lastTransitionPath = path
    // The incoming frame gates the reveal, so its size is read first.
    requestNativeSize(path)
    requestNativeSize(fromPath || displayedBackground)
    requestNativeSize(finalPath)
    currentBackground = finalPath
    backgroundVersion += 1
    failedBackground = ""
    revealStartedVersion = -1

    // OWE draws a video background and fades the last still into it. That
    // still stays on screen until OWE has the first frame and suspends this
    // layer, so the desktop does not show an empty background meanwhile. A
    // running reveal finishes on its incoming still, which OWE fades from.
    if (!instant && !root.suspended && displayedBackground && isVideo(path) && !isVideo(displayedBackground)) return

    revealAnimation.stop()
    revealGraceTimer.stop()
    finishingTransition = false

    // Video frames are not fed through the image-only reveal stack. Switching
    // instantly also avoids decoding two full videos during a transition.
    if (instant || !displayedBackground || isVideo(path) || isVideo(displayedBackground)) {
      oldBackground = ""
      incomingBackground = ""
      preparedBackground = ""
      displayedBackground = finalPath
      revealProgress = 1
      return
    }

    oldBackground = fromPath || displayedBackground
    incomingBackground = path
    revealProgress = 0
  }

  function setPendingTheme(colorsB64, shellB64) {
    pendingColorsRaw = Util.decodeBase64(colorsB64)
    pendingShellRaw = Util.decodeBase64(shellB64)
    pendingThemeVersion = backgroundVersion
    pendingThemeFallbackTimer.restart()
  }

  function applyPendingTheme() {
    // Background polling can advance backgroundVersion while a theme switch is
    // pending; the latest theme payload should still apply.
    if (pendingThemeVersion < 0) return
    pendingThemeFallbackTimer.stop()
    Commons.Color.loadColors(pendingColorsRaw)
    // Commons.Color.loadShell also refreshes Style so the type scale flips with the
    // background reveal instead of waiting for a separate reload path.
    Commons.Color.loadShell(pendingShellRaw)
    Style.scheduleRefresh()
    pendingThemeVersion = -1
    pendingColorsRaw = ""
    pendingShellRaw = ""
  }

  function transitionBackgroundWithTheme(fromPath, path, finalPath, colorsB64, shellB64) {
    transitionBackground(fromPath, path, finalPath, false, true)
    setPendingTheme(colorsB64, shellB64)
    if (!incomingBackground || revealProgress >= 1) applyPendingTheme()
  }

  // Every screen slides together, so the reveal waits until each one has
  // decoded its incoming frame. A screen that cannot decode in time, or at
  // all, does not hold the others past a short grace; it joins the running
  // reveal once its frame is ready.
  function startReveal(panel) {
    if (!incomingBackground) return
    if (revealStartedVersion === backgroundVersion) {
      panel.maskReady = true
      return
    }
    for (var other of backgrounds.instances) {
      if (!other.incomingReady()) {
        revealGraceTimer.start()
        return
      }
    }
    beginReveal()
  }

  function beginReveal() {
    if (!incomingBackground || revealStartedVersion === backgroundVersion) return
    revealGraceTimer.stop()
    revealStartedVersion = backgroundVersion
    for (var panel of backgrounds.instances) {
      if (panel.incomingReady()) panel.maskReady = true
    }
    applyPendingTheme()
    revealAnimation.restart()
  }

  // The incoming frame stays over the base until the base has drawn the new
  // background on every screen. Ending it when the first screen is ready
  // left a larger screen, still decoding, black for a moment.
  function maybeFinishTransition() {
    if (!finishingTransition || !ready) return
    incomingBackground = ""
    oldBackground = ""
    preparedBackground = ""
    finishingTransition = false
    pruneNativeSizes()
  }

  onReadyChanged: maybeFinishTransition()

  function prepareBackground(path) {
    path = String(path || "").trim()
    // Only a still that is not already on screen is worth decoding ahead.
    if (!path || isVideo(path) || path === lastTransitionPath || path === displayedBackground) return
    requestNativeSize(path)
    preparedBackground = path
    preparedBackgroundTimer.restart()
  }

  function requestNativeSize(path) {
    if (!path || String(path).charAt(0) !== "/" || isVideo(path) || nativeSizes[path] !== undefined || sizeQueue.indexOf(path) !== -1) return
    sizeQueue = sizeQueue.concat([path])
    probeNextSize()
  }

  function probeNextSize() {
    if (sizeProbe.running || sizeQueue.length === 0) return
    sizeProbe.path = sizeQueue[0]
    sizeProbe.command = [
      "bash", "-c",
      "dims=$(magick identify -ping -format '%w %h' -- \"$1\" 2>/dev/null) || dims=''; sig=$(stat -Lc '%y:%s:%i' -- \"$1\" 2>/dev/null) || sig=''; printf '%s\\n%s\\n' \"$dims\" \"$sig\"",
      "_", sizeProbe.path
    ]
    sizeProbe.running = true
  }

  // Each theme switch names fresh snapshot paths, so keep only the sizes of
  // the wallpapers still in play.
  function pruneNativeSizes() {
    var kept = {}
    var paths = [displayedBackground, incomingBackground, oldBackground, preparedBackground]
    for (var i = 0; i < paths.length; i++) {
      if (paths[i] && nativeSizes[paths[i]] !== undefined) kept[paths[i]] = nativeSizes[paths[i]]
    }
    nativeSizes = kept
  }

  function openSelector() {
    var payload = JSON.stringify({ source: "backgrounds" })

    // A cloned background may not summon the picker in-process, so it takes
    // the IPC route instead.
    if (!root.shell || !root.shell.summon("omarchy.image-picker", payload))
      Util.execArgv(["omarchy-shell", "shell", "summon", "omarchy.image-picker", payload])
  }

  function openThemeSwitcher() {
    var payload = JSON.stringify({ source: "themes" })

    // A cloned background may not summon the picker in-process, so it takes
    // the IPC route instead.
    if (!root.shell || !root.shell.summon("omarchy.image-picker", payload))
      Util.execArgv(["omarchy-shell", "shell", "summon", "omarchy.image-picker", payload])
  }

  Process {
    id: sizeProbe
    property string path: ""
    stdout: StdioCollector { id: sizeProbeOut }
    onExited: function(exitCode) {
      var lines = String(sizeProbeOut.text || "").split("\n")
      var parts = String(lines[0] || "").trim().split(/\s+/)
      var signature = String(lines[1] || "").trim()
      var width = exitCode === 0 ? parseInt(parts[0], 10) : 0
      var height = exitCode === 0 ? parseInt(parts[1], 10) : 0
      var known = Object.assign({}, root.nativeSizes)
      // An unreadable header records 0x0, which decodes at screen size.
      var probedSig = exitCode === 0 ? signature : ""
      if (probedSig && path.indexOf("/background-transitions/") === -1) {
        var prevSig = root.seenPathSignatures[path]
        if (prevSig !== undefined && prevSig !== probedSig) root.reloadVersion += 1
        root.seenPathSignatures[path] = probedSig
      }
      known[path] = {
        width: width > 0 ? width : 0,
        height: height > 0 ? height : 0,
        signature: probedSig
      }
      root.nativeSizes = known
      root.sizeQueue = root.sizeQueue.filter(function(queued) { return queued !== sizeProbe.path })
      root.probeNextSize()
    }
  }

  Process {
    id: readlinkProc
    command: ["readlink", "-f", root.currentBackgroundLink]
    stdout: StdioCollector {
      onStreamFinished: root.setBackground(String(text || "").trim(), false)
    }
  }

  // The link's target when it exists, or else the theme's first background,
  // so a link left dangling still finds a wallpaper.
  Process {
    id: recoverProc
    command: [
      "bash", "-c",
      'target=$(readlink -f "$1"); if [[ -e $target ]]; then echo "$target"; else ' +
      'find "$2" -maxdepth 1 -type f \\( -iname "*.jpg" -o -iname "*.jpeg" -o -iname "*.png" -o -iname "*.webp" \\) | sort | head -n 1; fi',
      "resolve", root.currentBackgroundLink, root.currentThemeBackgrounds
    ]
    stdout: StdioCollector {
      onStreamFinished: root.finishRecovery(text)
    }
  }

  ShellIpc {
    target: "background"

    function refresh(): void {
      root.refreshBackground()
      if (root.displayedBackground !== "") root.loadParallaxSidecar(root.displayedBackground)
    }

    function set(path: string): void {
      root.setBackground(path, false)
    }

    function setInstant(path: string): void {
      root.setBackground(path, true)
    }

    function setSuspended(value: string): void {
      root.suspended = value === "true"
    }

    function transition(fromPath: string, path: string): void {
      root.transitionBackground(fromPath, path, path, false, false)
    }

    function themeTransition(fromPath: string, path: string, finalPath: string, colorsB64: string, shellB64: string): void {
      root.transitionBackgroundWithTheme(fromPath, path, finalPath, colorsB64, shellB64)
    }

    function prepare(path: string): void {
      root.prepareBackground(path)
    }

    function setParallax(value: string): void {
      var v = String(value || "").trim().toLowerCase()
      if (v === "toggle") root.parallax = !root.parallax
      else if (v === "true" || v === "1" || v === "on") root.parallax = true
      else if (v === "false" || v === "0" || v === "off") root.parallax = false
    }

    function getParallax(): string {
      return root.parallax ? "true" : "false"
    }
  }

  // A prepared frame that no transition claims, say from a theme switch that
  // failed after naming it, must not hold its decoded texture indefinitely.
  Timer {
    id: preparedBackgroundTimer
    interval: 5000
    repeat: false
    onTriggered: root.preparedBackground = ""
  }

  Timer {
    id: revealGraceTimer
    interval: 250
    repeat: false
    onTriggered: root.beginReveal()
  }

  Timer {
    id: pendingThemeFallbackTimer
    interval: 300
    repeat: false
    onTriggered: root.applyPendingTheme()
  }

  NumberAnimation {
    id: revealAnimation
    target: root
    property: "revealProgress"
    from: 0
    to: 1
    duration: Style.duration(840)
    easing.type: Easing.OutCubic
    onFinished: {
      if (root.incomingBackground) {
        // After a video was chosen during the reveal, the incoming still
        // stays until OWE takes the background.
        root.displayedBackground = root.currentBackground && !root.isVideo(root.currentBackground)
          ? root.currentBackground : root.incomingBackground
        root.finishingTransition = true
      }
      root.revealProgress = 1
      // A base already holding the new background stays ready, so no
      // change of ready would end the transition.
      Qt.callLater(root.maybeFinishTransition)
    }
  }

  // ---- Parallax (opt-in; toggle via ShellIpc or `parallax: false`) ----
  property bool parallax: true
  property bool parallaxSingleImage: true
  property real parallaxMaxX: 34
  property real parallaxMaxY: 18
  property real parallaxX: 0
  property real parallaxY: 0
  property var parallaxLayers: []
  property string sidecarTargetBackground: ""
  property string sidecarInFlightBackground: ""
  property bool sidecarReloadQueued: false
  readonly property string stageBaseDir: {
    var runtime = Quickshell.env("XDG_RUNTIME_DIR")
    if (runtime && runtime.charAt(0) === "/") return runtime
    return root.home + "/.cache/omarchy-parallax"
  }
  readonly property string stageRootName: "omarchy-parallax-stage-" + Date.now().toString(36) + Math.floor(Math.random() * 1e9).toString(36)
  readonly property string stageRootDir: stageBaseDir + "/" + stageRootName
  property string activeStageGenDir: ""
  readonly property int maxSidecarBytes: 65536
  readonly property int maxLayerFileBytes: 20971520
  readonly property int maxSceneFileBytes: 33554432
  readonly property int maxLayerCount: 8
  readonly property int maxLayerDecodeDim: 8192
  readonly property int maxLayerNativeDim: 8192
  readonly property real maxLayerNativePixels: 16000000
  readonly property real maxTotalNativePixels: 32000000
  readonly property real maxTotalLayerPixels: 32000000
  readonly property real minLayerAspectRatio: 0.1
  readonly property real maxLayerAspectRatio: 10.0

  // Reactive multi-screen native pixel guard so hot-plugged monitors cannot
  // push combined worst-case Qt decoder working memory past maxTotalNativePixels.
  readonly property var budgetedParallaxLayers: {
    var layers = root.parallaxLayers
    if (!layers || layers.length === 0) return []
    var screenCount = Math.max(1, Quickshell.screens ? Quickshell.screens.length : 1)
    var perScreenBudget = Math.floor(root.maxTotalNativePixels / screenCount)
    var kept = []
    var used = 0
    for (var i = 0; i < layers.length; i++) {
      var l = layers[i]
      if (!l || !(l.naturalW > 0) || !(l.naturalH > 0)) continue
      var px = l.naturalW * l.naturalH
      if (l.naturalW > root.maxLayerNativeDim || l.naturalH > root.maxLayerNativeDim) continue
      if (px > root.maxLayerNativePixels || used + px > perScreenBudget) continue
      used += px
      kept.push(l)
    }
    return kept
  }

  readonly property bool parallaxActive: parallax && !suspended && !Style.reduceMotion
    && !isVideo(displayedBackground) && (budgetedParallaxLayers.length > 0 || parallaxSingleImage)
  readonly property bool layeredModeActive: parallaxActive && budgetedParallaxLayers.length > 0

  onParallaxActiveChanged: {
    if (!parallaxActive) {
      cursorPollerRestart.stop()
      cursorPollerBackoff = false
      parallaxX = 0
      parallaxY = 0
      lastCursorX = NaN
      lastCursorY = NaN
      idleCursorTicks = 0
    }
  }

  Behavior on parallaxX { NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }
  Behavior on parallaxY { NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }

  readonly property var monitorBounds: {
    var mons = Hyprland.monitors ? Hyprland.monitors.values : []
    var minX = Number.MAX_VALUE
    var minY = Number.MAX_VALUE
    var maxX = -Number.MAX_VALUE
    var maxY = -Number.MAX_VALUE
    for (var i = 0; i < mons.length; i++) {
      var m = mons[i]
      if (!m) continue
      var ipc = m.lastIpcObject
      var scale = (m.scale && m.scale > 0) ? m.scale : 1
      var rawW = m.width > 0 ? m.width : (ipc && ipc.width > 0 ? ipc.width : 0)
      var rawH = m.height > 0 ? m.height : (ipc && ipc.height > 0 ? ipc.height : 0)
      if (rawW <= 0 || rawH <= 0) continue
      var transform = (ipc && ipc.transform !== undefined) ? Number(ipc.transform) : 0
      var rotated = (transform % 2) === 1
      var logicalW = (rotated ? rawH : rawW) / scale
      var logicalH = (rotated ? rawW : rawH) / scale
      var mx = (ipc && ipc.x !== undefined) ? ipc.x : (m.x || 0)
      var my = (ipc && ipc.y !== undefined) ? ipc.y : (m.y || 0)
      if (mx < minX) minX = mx
      if (my < minY) minY = my
      if (mx + logicalW > maxX) maxX = mx + logicalW
      if (my + logicalH > maxY) maxY = my + logicalH
    }
    if (maxX > minX && maxY > minY) {
      return { minX: minX, minY: minY, width: maxX - minX, height: maxY - minY }
    }
    return { minX: 0, minY: 0, width: 1920, height: 1080 }
  }

  readonly property string hyprRuntimeDir: Quickshell.env("XDG_RUNTIME_DIR")
  readonly property string hyprSignature: Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE")
  readonly property string hyprSocketPath: hyprRuntimeDir && hyprSignature
    ? (hyprRuntimeDir + "/hypr/" + hyprSignature + "/.socket.sock") : ""
  property bool destroying: false
  property bool useCursorPoller: hyprSocketPath !== ""
  property bool cursorPollerBackoff: false
  property int cursorPollerFailures: 0
  property real lastCursorX: NaN
  property real lastCursorY: NaN
  property int idleCursorTicks: 0

  readonly property string cursorPollerScript: [
    "import os, signal, socket, sys, time",
    "def stop(_sig, _frame): sys.exit(0)",
    "signal.signal(signal.SIGTERM, stop)",
    "signal.signal(signal.SIGINT, stop)",
    "path = sys.argv[1]",
    "ppid = os.getppid()",
    "last = ''",
    "idle = 0",
    "errs = 0",
    "try:",
    "  while True:",
    "    if os.getppid() != ppid: sys.exit(0)",
    "    try:",
    "      with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:",
    "        s.settimeout(0.5)",
    "        s.connect(path)",
    "        s.sendall(b'cursorpos')",
    "        chunks = []",
    "        while True:",
    "          buf = s.recv(256)",
    "          if not buf: break",
    "          chunks.append(buf)",
    "      val = b''.join(chunks).decode('utf-8', 'replace').strip()",
    "      errs = 0",
    "      if val and val != last:",
    "        last = val",
    "        idle = 0",
    "        sys.stdout.write(val + '\\n')",
    "        sys.stdout.flush()",
    "      else:",
    "        idle = min(idle + 1, 100)",
    "    except BrokenPipeError:",
    "      sys.exit(0)",
    "    except OSError:",
    "      errs += 1",
    "      if errs >= 5: sys.exit(1)",
    "      time.sleep(0.5)",
    "      continue",
    "    time.sleep(0.40 if idle >= 40 else (0.25 if idle >= 15 else 0.09))",
    "except SystemExit:",
    "  raise",
    "except KeyboardInterrupt:",
    "  sys.exit(0)"
  ].join("\n")

  function applyCursorPos(raw) {
    if (!root.parallaxActive) {
      root.parallaxX = 0
      root.parallaxY = 0
      return
    }
    var parts = String(raw || "").trim().split(",")
    if (parts.length < 2) return
    var cx = parseFloat(parts[0])
    var cy = parseFloat(parts[1])
    if (isNaN(cx) || isNaN(cy)) return
    root.cursorPollerFailures = 0
    if (cx === root.lastCursorX && cy === root.lastCursorY) {
      root.idleCursorTicks = Math.min(root.idleCursorTicks + 1, 100)
      return
    }
    root.lastCursorX = cx
    root.lastCursorY = cy
    root.idleCursorTicks = 0
    var bounds = root.monitorBounds
    var relX = (cx - bounds.minX) / Math.max(1, bounds.width)
    var relY = (cy - bounds.minY) / Math.max(1, bounds.height)
    relX = Math.max(0, Math.min(1, relX))
    relY = Math.max(0, Math.min(1, relY))
    root.parallaxX = (0.5 - relX) * 2 * root.parallaxMaxX
    root.parallaxY = (0.5 - relY) * 2 * root.parallaxMaxY
  }

  Process {
    id: cursorPoller
    running: !root.destroying && root.parallaxActive && root.useCursorPoller && root.hyprSocketPath !== "" && !root.cursorPollerBackoff
    command: ["python3", "-u", "-c", root.cursorPollerScript, root.hyprSocketPath]
    stdout: SplitParser {
      onRead: function(data) {
        root.applyCursorPos(data)
      }
    }
    onExited: function(exitCode) {
      if (!root.destroying && root.parallaxActive && exitCode !== 0) {
        root.cursorPollerFailures += 1
        if (root.cursorPollerFailures >= 3) {
          root.cursorPollerBackoff = false
          root.useCursorPoller = false
        } else {
          root.cursorPollerBackoff = true
          cursorPollerRestart.restart()
        }
      }
    }
  }

  Timer {
    id: cursorPollerRestart
    interval: 500
    repeat: false
    onTriggered: root.cursorPollerBackoff = false
  }

  Process {
    id: cursorProbe
    command: ["hyprctl", "cursorpos"]
    stdout: StdioCollector { id: cursorProbeOut }
    onExited: function(exitCode) {
      if (exitCode === 0) root.applyCursorPos(cursorProbeOut.text)
    }
  }

  Timer {
    id: cursorTimer
    interval: root.idleCursorTicks >= 40 ? 400 : (root.idleCursorTicks >= 15 ? 250 : 90)
    running: root.parallaxActive && (!root.useCursorPoller || root.hyprSocketPath === "")
    repeat: true
    onTriggered: {
      if (!cursorProbe.running) cursorProbe.running = true
    }
  }

  // --- Layered parallax: an image with a sibling `layers/<stem>.layers.json`
  // sidecar renders each layer on its own depth. Schema:
  //   { "layers": [ { "file": "<relative-image>", "geometry": "fill"|"bottom",
  //                   "factor": 0.45, "naturalW": 3834, "naturalH": 1078 }, ... ] }
  // Layers are placed in file order (back to front). Sidecars and layer files
  // are traversed strictly via kernel dir_fd + O_NOFOLLOW, fstat-checked before
  // reading, read ONCE into memory, header-parsed for true image dimensions
  // (ignoring untrusted sidecar naturalW/naturalH), and staged into a private
  // 0700 runtime directory so Qt Image never reopens any path inside the scene
  // directory. A missing or malformed sidecar falls back to single-image mode.
  readonly property string sidecarCleanupScript: [
    "import os, re, shutil, stat, sys",
    "base, name = sys.argv[1], sys.argv[2]",
    "if not base or not os.path.isabs(base) or not re.fullmatch(r'omarchy-parallax-stage-[a-z0-9]+', name):",
    "  sys.exit(0)",
    "if os.path.islink(base) or not os.path.isdir(base):",
    "  sys.exit(0)",
    "target = os.path.join(base, name)",
    "try:",
    "  st = os.lstat(target)",
    "  if stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid():",
    "    shutil.rmtree(target, ignore_errors=True)",
    "except OSError:",
    "  pass"
  ].join("\n")

  readonly property string sidecarLoaderScript: [
    "import json, math, os, re, shutil, stat, struct, sys, tempfile",
    "MAX_SIDECAR = 65536",
    "MAX_LAYER_BYTES = 20971520",
    "MAX_SCENE_BYTES = 33554432",
    "MAX_LAYERS = 8",
    "MAX_DIM = 8192",
    "MAX_LAYER_NATIVE_PIXELS = 16000000",
    "MAX_TOTAL_NATIVE_PIXELS = 32000000",
    "MIN_ASPECT = 0.1",
    "MAX_ASPECT = 10.0",
    "SAFE_REL = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._/-]*\\.(png|jpe?g|webp)$', re.IGNORECASE)",
    "SAFE_STAGE = re.compile(r'^omarchy-parallax-stage-[a-z0-9]+$')",
    "O_NONBLOCK = getattr(os, 'O_NONBLOCK', 0)",
    "O_NOFOLLOW = getattr(os, 'O_NOFOLLOW', 0)",
    "O_DIRECTORY = getattr(os, 'O_DIRECTORY', 0)",
    "def read_regular_under_dirfd(base_fd, rel_path, max_bytes):",
    "  parts = rel_path.split('/')",
    "  if not parts or any(not p or p in ('.', '..') or '\\x00' in p for p in parts):",
    "    return None",
    "  cur_fd = base_fd",
    "  owned_fds = []",
    "  try:",
    "    for part in parts[:-1]:",
    "      nxt = os.open(part, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=cur_fd)",
    "      owned_fds.append(nxt)",
    "      cur_fd = nxt",
    "    fd = os.open(parts[-1], os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK, dir_fd=cur_fd)",
    "    try:",
    "      st = os.fstat(fd)",
    "      if not stat.S_ISREG(st.st_mode) or st.st_size <= 0 or st.st_size > max_bytes:",
    "        os.close(fd)",
    "        return None",
    "      with os.fdopen(fd, 'rb') as fh:",
    "        data = fh.read(max_bytes + 1)",
    "    except OSError:",
    "      try: os.close(fd)",
    "      except OSError: pass",
    "      return None",
    "    if not data or len(data) > max_bytes:",
    "      return None",
    "    return data",
    "  except OSError:",
    "    return None",
    "  finally:",
    "    for dfd in reversed(owned_fds):",
    "      try: os.close(dfd)",
    "      except OSError: pass",
    "def parse_png_dims(data):",
    "  if len(data) >= 24 and data[:8] == b'\\x89PNG\\r\\n\\x1a\\n' and data[12:16] == b'IHDR':",
    "    w, h = struct.unpack('>II', data[16:24])",
    "    return w, h",
    "  return 0, 0",
    "def parse_webp_dims(data):",
    "  if len(data) < 20 or data[:4] != b'RIFF' or data[8:12] != b'WEBP':",
    "    return 0, 0",
    "  pos = 12",
    "  n = len(data)",
    "  max_w, max_h = 0, 0",
    "  chunks = 0",
    "  while pos + 8 <= n and chunks < 64:",
    "    chunks += 1",
    "    ctype = data[pos:pos+4]",
    "    clen = struct.unpack('<I', data[pos+4:pos+8])[0]",
    "    pstart = pos + 8",
    "    pend = pstart + clen",
    "    if pend > n:",
    "      break",
    "    if ctype == b'VP8X' and clen >= 10:",
    "      if data[pstart] & 0x02:",
    "        return 0, 0",
    "      w = 1 + int.from_bytes(data[pstart+4:pstart+7], 'little')",
    "      h = 1 + int.from_bytes(data[pstart+7:pstart+10], 'little')",
    "      max_w = max(max_w, w)",
    "      max_h = max(max_h, h)",
    "    elif ctype == b'VP8L' and clen >= 5 and data[pstart] == 0x2F:",
    "      b = struct.unpack('<I', data[pstart+1:pstart+5])[0]",
    "      max_w = max(max_w, (b & 0x3FFF) + 1)",
    "      max_h = max(max_h, ((b >> 14) & 0x3FFF) + 1)",
    "    elif ctype == b'VP8 ' and clen >= 10 and data[pstart+3:pstart+6] == b'\\x9d\\x01\\x2a':",
    "      w = struct.unpack('<H', data[pstart+6:pstart+8])[0] & 0x3FFF",
    "      h = struct.unpack('<H', data[pstart+8:pstart+10])[0] & 0x3FFF",
    "      max_w = max(max_w, w)",
    "      max_h = max(max_h, h)",
    "    pos = pend + (clen & 1)",
    "  return max_w, max_h",
    "def parse_jpeg_dims(data):",
    "  if len(data) < 4 or data[:2] != b'\\xff\\xd8':",
    "    return 0, 0",
    "  pos = 2",
    "  n = len(data)",
    "  max_w, max_h = 0, 0",
    "  sof = {0xC0,0xC1,0xC2,0xC3,0xC5,0xC6,0xC7,0xC9,0xCA,0xCB,0xCD,0xCE,0xCF,0xDE}",
    "  while pos < n:",
    "    while pos < n and data[pos] != 0xFF:",
    "      pos += 1",
    "    while pos < n and data[pos] == 0xFF:",
    "      pos += 1",
    "    if pos >= n:",
    "      break",
    "    marker = data[pos]",
    "    pos += 1",
    "    if marker == 0xDA:",
    "      break",
    "    if marker in (0xD8, 0xD9) or (0xD0 <= marker <= 0xD7) or marker in (0x00, 0x01):",
    "      continue",
    "    if pos + 2 > n:",
    "      break",
    "    seg_len = struct.unpack('>H', data[pos:pos+2])[0]",
    "    if seg_len < 2 or pos + seg_len > n:",
    "      break",
    "    if marker in sof and seg_len >= 7:",
    "      h, w = struct.unpack('>HH', data[pos+3:pos+7])",
    "      max_w = max(max_w, w)",
    "      max_h = max(max_h, h)",
    "    pos += seg_len",
    "  return max_w, max_h",
    "def parse_image_info(data):",
    "  if data[:8] == b'\\x89PNG\\r\\n\\x1a\\n':",
    "    w, h = parse_png_dims(data); ext = 'png'",
    "  elif len(data) >= 12 and data[:4] == b'RIFF' and data[8:12] == b'WEBP':",
    "    w, h = parse_webp_dims(data); ext = 'webp'",
    "  elif data[:2] == b'\\xff\\xd8':",
    "    w, h = parse_jpeg_dims(data); ext = 'jpg'",
    "  else:",
    "    return 0, 0, ''",
    "  if w <= 0 or h <= 0 or w > MAX_DIM or h > MAX_DIM or (w * h) > MAX_LAYER_NATIVE_PIXELS:",
    "    return 0, 0, ''",
    "  aspect = w / float(h)",
    "  if aspect < MIN_ASPECT or aspect > MAX_ASPECT:",
    "    return 0, 0, ''",
    "  return w, h, ext",
    "def clamp_num(val, lo, hi, default):",
    "  if isinstance(val, bool) or val is None:",
    "    return default",
    "  try:",
    "    num = float(val)",
    "  except (TypeError, ValueError):",
    "    return default",
    "  if not math.isfinite(num):",
    "    return default",
    "  return max(lo, min(hi, num))",
    "def ensure_stage_root(stage_base, stage_name):",
    "  uid = os.getuid()",
    "  if not stage_base or not os.path.isabs(stage_base) or not SAFE_STAGE.match(stage_name):",
    "    return ''",
    "  if not os.path.exists(stage_base):",
    "    os.makedirs(stage_base, mode=0o700, exist_ok=True)",
    "  bst = os.lstat(stage_base)",
    "  if not stat.S_ISDIR(bst.st_mode) or bst.st_uid != uid:",
    "    return ''",
    "  # Reap orphaned stage roots belonging to dead shell processes.",
    "  try:",
    "    for entry in os.listdir(stage_base):",
    "      if entry == stage_name or not SAFE_STAGE.match(entry):",
    "        continue",
    "      epath = os.path.join(stage_base, entry)",
    "      est = os.lstat(epath)",
    "      if not stat.S_ISDIR(est.st_mode) or est.st_uid != uid:",
    "        continue",
    "      pid_path = os.path.join(epath, '.pid')",
    "      try:",
    "        pfd = os.open(pid_path, os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK)",
    "        with os.fdopen(pfd, 'rb') as pf:",
    "          pid = int(pf.read(32).decode('ascii', 'ignore').strip())",
    "        if pid > 0:",
    "          try:",
    "            os.kill(pid, 0)",
    "          except ProcessLookupError:",
    "            shutil.rmtree(epath, ignore_errors=True)",
    "          except PermissionError:",
    "            pass",
    "      except (OSError, ValueError):",
    "        pass",
    "  except OSError:",
    "    pass",
    "  root_dir = os.path.join(stage_base, stage_name)",
    "  if not os.path.exists(root_dir):",
    "    os.makedirs(root_dir, mode=0o700, exist_ok=True)",
    "  rst = os.lstat(root_dir)",
    "  if not stat.S_ISDIR(rst.st_mode) or rst.st_uid != uid or (rst.st_mode & 0o077):",
    "    return ''",
    "  pid_file = os.path.join(root_dir, '.pid')",
    "  if not os.path.exists(pid_file):",
    "    try:",
    "      pfd = os.open(pid_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW, 0o600)",
    "      with os.fdopen(pfd, 'wb') as pf:",
    "        pf.write(str(os.getppid()).encode('ascii'))",
    "    except OSError:",
    "      pass",
    "  return root_dir",
    "def main():",
    "  if len(sys.argv) < 4 or not sys.argv[1]:",
    "    print('[]')",
    "    return",
    "  bg_path, stage_base, stage_name = sys.argv[1], sys.argv[2], sys.argv[3]",
    "  prev_gen = sys.argv[4] if len(sys.argv) >= 5 else ''",
    "  try:",
    "    screen_count = max(1, int(sys.argv[5])) if len(sys.argv) >= 6 else 1",
    "  except ValueError:",
    "    screen_count = 1",
    "  scene_native_budget = max(1, MAX_TOTAL_NATIVE_PIXELS // screen_count)",
    "  bg_parent = os.path.dirname(bg_path)",
    "  if not bg_parent:",
    "    print('[]')",
    "    return",
    "  bg_dir = os.path.realpath(bg_parent)",
    "  try:",
    "    bg_fd = os.open(bg_dir, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)",
    "  except OSError:",
    "    print('[]')",
    "    return",
    "  layers_fd = -1",
    "  gen_dir = ''",
    "  try:",
    "    stem = os.path.splitext(os.path.basename(bg_path))[0]",
    "    if not stem or stem in ('.', '..') or '/' in stem or '\\\\' in stem or '\\x00' in stem:",
    "      print('[]')",
    "      return",
    "    sidecar_name = stem + '.layers.json'",
    "    raw = None",
    "    scene_fd = -1",
    "    try:",
    "      layers_fd = os.open('layers', os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=bg_fd)",
    "      cand = read_regular_under_dirfd(layers_fd, sidecar_name, MAX_SIDECAR)",
    "      if cand is not None:",
    "        raw = cand",
    "        scene_fd = layers_fd",
    "    except OSError:",
    "      layers_fd = -1",
    "    if raw is None:",
    "      cand = read_regular_under_dirfd(bg_fd, sidecar_name, MAX_SIDECAR)",
    "      if cand is not None:",
    "        raw = cand",
    "        scene_fd = bg_fd",
    "    if raw is None or scene_fd < 0:",
    "      print('[]')",
    "      return",
    "    try:",
    "      obj = json.loads(raw.decode('utf-8'))",
    "    except Exception:",
    "      print('[]')",
    "      return",
    "    if not isinstance(obj, dict) or not isinstance(obj.get('layers'), list):",
    "      print('[]')",
    "      return",
    "    stage_root = ensure_stage_root(stage_base, stage_name)",
    "    if not stage_root:",
    "      print('[]')",
    "      return",
    "    staged = []",
    "    total_bytes = 0",
    "    total_native_pixels = 0",
    "    for idx, entry in enumerate(obj['layers'][:MAX_LAYERS]):",
    "      if not isinstance(entry, dict):",
    "        continue",
    "      f = entry.get('file')",
    "      if not isinstance(f, str):",
    "        continue",
    "      f = f.strip()",
    "      if (not f or len(f) > 256 or f[0] in ('/', '~') or '..' in f or '//' in f",
    "          or '\\\\' in f or '://' in f or '?' in f or '#' in f or not SAFE_REL.match(f)):",
    "        continue",
    "      rem = MAX_SCENE_BYTES - total_bytes",
    "      if rem <= 0:",
    "        break",
    "      ldata = read_regular_under_dirfd(scene_fd, f, min(MAX_LAYER_BYTES, rem))",
    "      if ldata is None:",
    "        continue",
    "      actual_w, actual_h, ext = parse_image_info(ldata)",
    "      if not ext:",
    "        continue",
    "      layer_native_pixels = actual_w * actual_h",
    "      if total_native_pixels + layer_native_pixels > scene_native_budget:",
    "        continue",
    "      total_bytes += len(ldata)",
    "      total_native_pixels += layer_native_pixels",
    "      geom = 'bottom' if entry.get('geometry') == 'bottom' else 'fill'",
    "      factor = clamp_num(entry.get('factor', 1.0), -2.0, 2.0, 1.0)",
    "      staged.append((idx, ext, ldata, geom, factor, actual_w, actual_h))",
    "    if not staged:",
    "      print('[]')",
    "      return",
    "    gen_dir = tempfile.mkdtemp(prefix='gen-', dir=stage_root)",
    "    out = []",
    "    for idx, ext, ldata, geom, factor, actual_w, actual_h in staged:",
    "      out_name = f'layer-{idx}.{ext}'",
    "      out_path = os.path.join(gen_dir, out_name)",
    "      ofd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW, 0o600)",
    "      with os.fdopen(ofd, 'wb') as outf:",
    "        outf.write(ldata)",
    "      out.append({'path': out_path, 'geometry': geom, 'factor': factor, 'naturalW': actual_w, 'naturalH': actual_h})",
    "    # Keep the newly staged gen dir (and optional prev_gen while transitioning); prune older ones.",
    "    for entry in os.listdir(stage_root):",
    "      if not entry.startswith('gen-'):",
    "        continue",
    "      epath = os.path.join(stage_root, entry)",
    "      if epath == gen_dir or (prev_gen and epath == prev_gen):",
    "        continue",
    "      shutil.rmtree(epath, ignore_errors=True)",
    "    print(json.dumps(out, separators=(',', ':')))",
    "  except Exception:",
    "    if gen_dir:",
    "      shutil.rmtree(gen_dir, ignore_errors=True)",
    "    print('[]')",
    "  finally:",
    "    if layers_fd >= 0:",
    "      try: os.close(layers_fd)",
    "      except OSError: pass",
    "    try: os.close(bg_fd)",
    "    except OSError: pass",
    "main()"
  ].join("\n")

  function startSidecarLoader(backgroundPath) {
    sidecarInFlightBackground = backgroundPath
    var screenCount = String(Math.max(1, Quickshell.screens ? Quickshell.screens.length : 1))
    sidecarLoader.command = ["python3", "-c", root.sidecarLoaderScript, backgroundPath, root.stageBaseDir, root.stageRootName, root.activeStageGenDir, screenCount]
    sidecarLoader.running = true
  }

  function loadParallaxSidecar(backgroundPath) {
    if (!backgroundPath || isVideo(backgroundPath)) {
      sidecarTargetBackground = ""
      sidecarReloadQueued = false
      parallaxLayers = []
      return
    }
    if (backgroundPath.lastIndexOf("/") < 0) {
      sidecarTargetBackground = ""
      sidecarReloadQueued = false
      parallaxLayers = []
      return
    }
    sidecarTargetBackground = backgroundPath
    if (sidecarLoader.running) {
      sidecarReloadQueued = true
    } else {
      startSidecarLoader(backgroundPath)
    }
  }

  onDisplayedBackgroundChanged: loadParallaxSidecar(displayedBackground)

  Process {
    id: sidecarLoader
    stdout: StdioCollector { id: sidecarLoaderOut }
    onExited: function(exitCode) {
      if (root.destroying) return
      if (root.sidecarReloadQueued) {
        root.sidecarReloadQueued = false
        if (root.sidecarTargetBackground && !root.isVideo(root.sidecarTargetBackground)) {
          root.startSidecarLoader(root.sidecarTargetBackground)
        } else {
          root.parallaxLayers = []
        }
        return
      }
      if (root.sidecarInFlightBackground !== root.displayedBackground) return
      if (exitCode !== 0) {
        root.parallaxLayers = []
        return
      }
      root.handleSidecarJson(sidecarLoaderOut.text)
    }
  }

  function handleSidecarJson(raw) {
    if (!raw || String(raw).length > root.maxSidecarBytes * 4) {
      root.parallaxLayers = []
      return
    }
    var arr
    try { arr = JSON.parse(raw) } catch (e) { root.parallaxLayers = []; return }
    if (!Array.isArray(arr)) {
      root.parallaxLayers = []
      return
    }
    var expectedPrefix = root.stageRootDir + "/gen-"
    var nextGenDir = ""
    var layers = []
    var count = Math.min(arr.length, root.maxLayerCount)
    for (var i = 0; i < count; i++) {
      var l = arr[i]
      if (!l || typeof l.path !== "string") continue
      var p = String(l.path)
      if (!p || p.indexOf(expectedPrefix) !== 0 || p.indexOf("..") !== -1 || /[\x00-\x1f]/.test(p)) continue
      var slash = p.lastIndexOf("/")
      var gdir = slash > 0 ? p.substring(0, slash) : ""
      if (!gdir) continue
      if (nextGenDir === "") nextGenDir = gdir
      else if (gdir !== nextGenDir) continue
      var rawW = Number(l.naturalW || 0)
      var rawH = Number(l.naturalH || 0)
      var natW = isFinite(rawW) && rawW > 0 ? Math.floor(rawW) : 0
      var natH = isFinite(rawH) && rawH > 0 ? Math.floor(rawH) : 0
      if (natW <= 0 || natH <= 0 || natW > root.maxLayerNativeDim || natH > root.maxLayerNativeDim) continue
      if (natW * natH > root.maxLayerNativePixels) continue
      var aspect = natW / natH
      if (!isFinite(aspect) || aspect < root.minLayerAspectRatio || aspect > root.maxLayerAspectRatio) continue
      var geom = l.geometry === "bottom" ? "bottom" : "fill"
      var rawFactor = (l.factor === undefined || l.factor === null) ? 1.0 : Number(l.factor)
      var factor = isFinite(rawFactor) ? Math.max(-2.0, Math.min(2.0, rawFactor)) : 1.0
      layers.push({
        path: p,
        geometry: geom,
        factor: factor,
        naturalW: natW,
        naturalH: natH
      })
    }
    root.activeStageGenDir = nextGenDir
    root.parallaxLayers = layers
  }

  function clampedLayerAspect(layer, panelW, panelH) {
    var fallback = panelH > 0 ? (panelW / panelH) : (16 / 9)
    var aspect = (layer && layer.naturalW > 0 && layer.naturalH > 0)
      ? (layer.naturalW / layer.naturalH) : fallback
    if (!isFinite(aspect) || aspect <= 0) aspect = 16 / 9
    return Math.max(root.minLayerAspectRatio, Math.min(root.maxLayerAspectRatio, aspect))
  }

  function layerRawDecodeSize(layer, panelW, panelH, dpr) {
    if (!layer || panelW <= 0 || panelH <= 0 || !(layer.naturalW > 0) || !(layer.naturalH > 0)) {
      return { width: 0, height: 0 }
    }
    var scale = (dpr && dpr > 0) ? dpr : 1
    var overscan = 1.10
    var aspect = layer.naturalW / layer.naturalH
    var minCoverW = panelW * overscan
    var minCoverH = panelH * overscan
    var coverW = Math.max(minCoverW, minCoverH * aspect)
    var itemW = layer.geometry === "bottom" ? minCoverW : coverW
    var itemH = itemW / aspect
    var s = Math.min(
      1.0,
      root.maxLayerDecodeDim / Math.max(layer.naturalW, layer.naturalH),
      (itemW * scale) / layer.naturalW,
      (itemH * scale) / layer.naturalH
    )
    return {
      width: Math.max(1, Math.ceil(layer.naturalW * s)),
      height: Math.max(1, Math.ceil(layer.naturalH * s))
    }
  }

  // Keep combined decoded RGBA pixels across all layers and all screens within
  // maxTotalLayerPixels so multi-layer scenes cannot exhaust shell memory.
  readonly property real layerDecodeBudgetScale: {
    var layers = root.budgetedParallaxLayers
    var screens = Quickshell.screens
    if (!layers || layers.length === 0 || !screens || screens.length === 0) return 1.0
    var totalPixels = 0
    for (var s = 0; s < screens.length; s++) {
      var scr = screens[s]
      if (!scr || !(scr.width > 0) || !(scr.height > 0)) continue
      var dpr = (scr.devicePixelRatio && scr.devicePixelRatio > 0) ? scr.devicePixelRatio : 1
      for (var i = 0; i < layers.length; i++) {
        var sz = layerRawDecodeSize(layers[i], scr.width, scr.height, dpr)
        totalPixels += sz.width * sz.height
      }
    }
    if (totalPixels <= root.maxTotalLayerPixels) return 1.0
    return Math.sqrt(root.maxTotalLayerPixels / totalPixels)
  }

  Component.onCompleted: refreshBackground()
  Component.onDestruction: {
    root.destroying = true
    cursorPollerRestart.stop()
    cursorPoller.running = false
    sidecarLoader.running = false
    Util.execArgv(["python3", "-c", root.sidecarCleanupScript, root.stageBaseDir, root.stageRootName])
  }

  Variants {
    id: backgrounds
    model: Quickshell.screens

    PanelWindow {
      id: panel
      required property var modelData

      screen: modelData
      visible: !root.suspended
      anchors { top: true; bottom: true; left: true; right: true }

      color: "transparent"
      // Keep render updates enabled. The background layer has been observed to
      // lose its committed buffer while parked with updatesEnabled=false,
      // leaving a black desktop until omarchy-shell is restarted. A still
      // wallpaper costs nothing to keep enabled. OWE manages video layers.
      updatesEnabled: true

      property bool maskReady: false
      // A function, not a binding: onStatusChanged can run before a binding
      // on the same status has caught up.
      function incomingReady() {
        return root.incomingBackground !== "" && incomingFrame.status === Image.Ready
      }
      readonly property bool layeredActive: root.layeredModeActive
      readonly property bool singleParallax: root.parallaxActive && !layeredActive
      readonly property bool layersReady: {
        if (!layeredActive || layeredStack.count === 0) return false
        for (var i = 0; i < layeredStack.count; i++) {
          var item = layeredStack.itemAt(i)
          if (!item || !item.layerReady) return false
        }
        return true
      }
      readonly property bool activeReady: layeredActive ? layersReady : base.ready
      property int readyFrames: 0
      readonly property bool backgroundReady: activeReady && readyFrames >= 2
      readonly property bool backgroundFailed: !layeredActive && base.failed

      onLayeredActiveChanged: readyFrames = 0
      onActiveReadyChanged: if (!activeReady) readyFrames = 0

      FrameAnimation {
        running: panel.activeReady && panel.readyFrames < 2
        onTriggered: panel.readyFrames += 1
      }

      // Decode the wallpaper at the size this screen can show, not the size
      // it was shipped at. With PreserveAspectCrop Qt takes sourceSize as the
      // area to cover, so this is the smallest decode that still fills the
      // screen. Stock wallpapers go up to 10456x3455 (144 MB as RGBA); a
      // 1080p laptop paid all of that for the 8 MB it can display, and paid
      // it up to three times over during a transition. The images wait for
      // the window's size and the wallpaper's native size so nothing is ever
      // decoded at native size first, and a wallpaper smaller than the screen
      // is decoded at its own size rather than scaled up to cover the screen.
      readonly property bool sized: width > 0 && height > 0
      readonly property int decodeWidth: sized ? Math.ceil(width * screen.devicePixelRatio) : 0
      readonly property int decodeHeight: sized ? Math.ceil(height * screen.devicePixelRatio) : 0

      function decodeSize(path) {
        if (!sized || !path) return Qt.size(0, 0)
        var native = root.nativeSizes[path]
        if (native === undefined) return Qt.size(0, 0)
        if (native.width > 0 && (native.width < decodeWidth || native.height < decodeHeight)) return Qt.size(native.width, native.height)
        return Qt.size(decodeWidth, decodeHeight)
      }

      function maybeStartReveal() {
        if (!incomingReady() || root.revealProgress >= 1 || maskReady) return
        Qt.callLater(function() {
          if (!incomingReady() || root.revealProgress >= 1 || maskReady) return
          root.startReveal(panel)
        })
      }

      WlrLayershell.namespace: "omarchy-background"
      WlrLayershell.layer: WlrLayer.Background
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
      exclusionMode: ExclusionMode.Ignore

      // OWE owns video backgrounds. This layer draws stills, and stays empty
      // behind a video or active multi-layer stack so nothing decodes unseen.
      Item {
        id: parallaxWrap
        visible: !(panel.layeredActive && panel.layersReady)
        width: panel.singleParallax ? panel.width * 1.08 : panel.width
        height: panel.singleParallax ? panel.height * 1.08 : panel.height
        x: panel.singleParallax ? (panel.width * -0.04 + root.parallaxX) : 0
        y: panel.singleParallax ? (panel.height * -0.04 + root.parallaxY) : 0

        BackgroundMedia {
          id: base
          anchors.fill: parent
          path: !(panel.layeredActive && panel.layersReady) ? root.displayedBackground : ""
          version: root.reloadVersion
          cached: true
          constrainDecode: true
          decodeSize: panel.decodeSize(root.displayedBackground)
          onFailedChanged: if (failed) root.recoverBackground(path)
          onReadyChanged: panel.readyFrames = 0
        }

        Image {
          id: oldFrame
          anchors.fill: parent
          readonly property size decode: panel.decodeSize(root.oldBackground)
          source: decode.width > 0 ? root.imageUrl(root.oldBackground) : ""
          sourceSize.width: decode.width
          sourceSize.height: decode.height
          fillMode: Image.PreserveAspectCrop
          asynchronous: true
          cache: false
          smooth: true
          mipmap: true
          visible: root.oldBackground !== "" && root.revealProgress < 1
          onStatusChanged: panel.maybeStartReveal()
        }

        Item {
          id: incomingLayer
          anchors.fill: parent
          visible: root.incomingBackground !== "" && incomingFrame.status === Image.Ready && (root.revealProgress >= 1 || panel.maskReady)
          // The mask stays on until the base takes over: turning the layer off
          // as the reveal ends redraws the frame unmasked mid-transition.
          layer.enabled: root.incomingBackground !== "" && panel.maskReady
          layer.smooth: true
          layer.effect: MultiEffect {
            maskEnabled: true
            maskSource: revealMask
            maskThresholdMin: 0.5
            maskSpreadAtMin: 0.02
          }

          Image {
            id: incomingFrame
            anchors.fill: parent
            // The same URL and size as a prepared frame keeps its decoded
            // image, so a transition to it can reveal at once.
            readonly property string framePath: root.incomingBackground || root.preparedBackground
            readonly property size decode: panel.decodeSize(framePath)
            source: decode.width > 0 ? root.imageUrl(framePath) : ""
            sourceSize.width: decode.width
            sourceSize.height: decode.height
            fillMode: Image.PreserveAspectCrop
            asynchronous: true
            cache: false
            smooth: true
            mipmap: true
            onStatusChanged: panel.maybeStartReveal()
          }
        }
      }

      // --- Layered parallax stack (opt-in via the sidecar) ---
      Item {
        id: layeredStackWrap
        anchors.fill: parent
        visible: panel.layeredActive && panel.layersReady

        Repeater {
          id: layeredStack
          model: panel.layeredActive ? root.budgetedParallaxLayers : []
          delegate: Item {
            id: layerItem
            required property var modelData
            readonly property bool layerReady: layerImage.status === Image.Ready
            readonly property real overscan: 1.10
            readonly property real aspect: root.clampedLayerAspect(modelData, panel.width, panel.height)
            readonly property real minCoverW: panel.width * overscan
            readonly property real minCoverH: panel.height * overscan
            readonly property real coverW: Math.max(minCoverW, minCoverH * aspect)
            width: modelData.geometry === "bottom" ? minCoverW : coverW
            height: aspect > 0 ? width / aspect : minCoverH
            readonly property real bottomBleed: Math.ceil(root.parallaxMaxY * Math.abs(modelData.factor)) + 2
            x: (panel.width - width) * 0.5 + root.parallaxX * modelData.factor
            y: modelData.geometry === "bottom"
              ? (panel.height - height + bottomBleed + root.parallaxY * modelData.factor)
              : ((panel.height - height) * 0.5 + root.parallaxY * modelData.factor)

            Image {
              id: layerImage
              anchors.fill: parent
              readonly property real dpr: (panel.screen && panel.screen.devicePixelRatio > 0) ? panel.screen.devicePixelRatio : 1
              readonly property var rawDecode: panel.sized ? root.layerRawDecodeSize(modelData, panel.width, panel.height, dpr) : ({ width: 0, height: 0 })
              readonly property int decodeW: rawDecode.width > 0 ? Math.max(1, Math.floor(rawDecode.width * root.layerDecodeBudgetScale)) : 0
              readonly property int decodeH: rawDecode.height > 0 ? Math.max(1, Math.floor(rawDecode.height * root.layerDecodeBudgetScale)) : 0
              source: decodeW > 0 ? root.imageUrl(modelData.path) : ""
              sourceSize.width: decodeW
              sourceSize.height: decodeH
              fillMode: Image.PreserveAspectFit
              asynchronous: true
              cache: false
              smooth: true
              mipmap: true
            }
          }
        }
      }

      Item {
        id: revealMask
        anchors.fill: parent
        visible: false
        // Only allocate the full-screen mask layer while a transition is active.
        layer.enabled: root.incomingBackground !== ""

        readonly property real slant: -0.18
        readonly property real centerTop: width / 2 - slant * height / 2
        readonly property real centerBottom: width / 2 + slant * height / 2
        readonly property real reach: width / 2 + Math.abs(slant) * height / 2 + 4
        readonly property real spread: reach * root.revealProgress

        Shape {
          anchors.fill: parent
          antialiasing: true
          preferredRendererType: Shape.CurveRenderer
          ShapePath {
            fillColor: "white"
            strokeColor: "transparent"
            startX: revealMask.centerTop - revealMask.spread; startY: 0
            PathLine { x: revealMask.centerTop + revealMask.spread; y: 0 }
            PathLine { x: revealMask.centerBottom + revealMask.spread; y: revealMask.height }
            PathLine { x: revealMask.centerBottom - revealMask.spread; y: revealMask.height }
            PathLine { x: revealMask.centerTop - revealMask.spread; y: 0 }
          }
        }
      }

      Connections {
        target: root
        function onIncomingBackgroundChanged() {
          panel.maskReady = false
          panel.maybeStartReveal()
        }
      }

      DesktopClicks { service: root }
    }
  }

  // OWE's video layer takes no clicks, and this service's own layer is hidden
  // under it while a video plays. A clear layer above the video and below
  // every window keeps the desktop's double-clicks working meanwhile.
  Variants {
    model: Quickshell.screens

    PanelWindow {
      required property var modelData

      screen: modelData
      visible: root.suspended
      color: "transparent"
      anchors { top: true; bottom: true; left: true; right: true }
      exclusionMode: ExclusionMode.Ignore
      WlrLayershell.namespace: "omarchy-background"
      WlrLayershell.layer: WlrLayer.Bottom
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

      DesktopClicks { service: root }
    }
  }

  // Inline components do not see this file's ids, so each one is handed the service.
  component DesktopClicks: MouseArea {
    required property var service
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    onDoubleClicked: function(mouse) {
      if (mouse.button === Qt.RightButton) service.openThemeSwitcher()
      else service.openSelector()
      mouse.accepted = true
    }
  }
}
