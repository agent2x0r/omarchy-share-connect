import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property var manifest: null

  property bool opened: false
  property bool opaqueBackdrop: false
  property string step: "servers"          // "servers" | "auth" | "shares" | "settings"
  property string authNextAction: "list"   // "list" | "mount" | "mount-server"

  property string resultFile: ""
  property string doneFile: ""
  property bool doneSignaled: false

  // Discovery / saved state
  property bool discovering: false
  property var discoveredServers: []
  property var recentServers: []
  property var savedShares: []
  property var savedServers: []
  property var expandedServers: ({})

  // Current connection target state
  property string addressInput: ""
  property string currentScheme: "smb"
  property string currentHost: ""
  property string currentPath: ""
  property string currentUser: ""
  property string currentPassword: ""
  property bool rememberPassword: true
  property bool passwordRevealed: false

  // Share list state
  property var serverShares: []
  property var selectedShareNames: []
  property string manualShareName: ""

  // Direct mount targets (for non-SMB or smb://host/share)
  property var pendingMountTargets: []

  // Busy & error feedback
  property bool busy: false
  property string busyText: ""
  property string errorText: ""
  property string settingsNotice: ""

  // Settings state
  property string currentShortcut: ""
  property string bindingsPath: ""
  property bool folioAvailable: false
  property bool folioInstalled: false
  property int settingsSavedCount: 0
  property int settingsRecentCount: 0
  property int settingsKeyringCount: 0
  property var settingsKeyringEntries: []

  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    return u.replace(/^(?:file|qs):\/\//, "").replace(/\/+$/, "")
  }
  readonly property string helperPath: pluginDir + "/helper.py"

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  function resetState() {
    step = "servers"
    authNextAction = "list"
    addressInput = ""
    currentScheme = "smb"
    currentHost = ""
    currentPath = ""
    currentUser = ""
    currentPassword = ""
    rememberPassword = true
    passwordRevealed = false
    serverShares = []
    selectedShareNames = []
    manualShareName = ""
    pendingMountTargets = []
    busy = false
    busyText = ""
    errorText = ""
    settingsNotice = ""
    if (addressField) addressField.text = ""
    if (userField) userField.text = ""
    if (passField) passField.text = ""
    if (manualShareField) manualShareField.text = ""
  }

  function loadDemo(demoMode) {
    discovering = false
    currentShortcut = "SUPER + SHIFT + K"
    bindingsPath = "~/.config/hypr/bindings.lua"
    folioAvailable = true
    folioInstalled = true
    settingsSavedCount = 3
    settingsRecentCount = 2
    settingsKeyringCount = 1
    settingsKeyringEntries = [{ protocol: "smb", server: "nas.local", user: "alex" }]
    discoveredServers = [
      { host: "nas.local", name: "HomeNAS", ip: "192.168.1.50", scheme: "smb" },
      { host: "studio.local", name: "StudioBox", ip: "192.168.1.42", scheme: "smb" },
      { host: "devbox.local", name: "DevBox", ip: "192.168.1.30", scheme: "sftp" }
    ]
    recentServers = []
    savedServers = [
      {
        host: "nas.local",
        name: "HomeNAS",
        scheme: "smb",
        mountedCount: 3,
        savedCount: 3,
        folderPath: "/run/user/1000/network/HomeNAS",
        shares: [
          { uri: "smb://nas.local/Media", mountUri: "smb://nas.local/Media", host: "nas.local", share: "Media", scheme: "smb", label: "Media", mounted: true, path: "", ephemeral: false },
          { uri: "smb://nas.local/Projects", mountUri: "smb://nas.local/Projects", host: "nas.local", share: "Projects", scheme: "smb", label: "Projects", mounted: true, path: "", ephemeral: false },
          { uri: "smb://nas.local/Backups", mountUri: "smb://nas.local/Backups", host: "nas.local", share: "Backups", scheme: "smb", label: "Backups", mounted: true, path: "", ephemeral: false }
        ]
      }
    ]
    if (demoMode === "shares") {
      currentScheme = "smb"
      currentHost = "nas.local"
      serverShares = [
        { name: "Backups", comment: "Time Machine & snapshots", saved: true, mounted: true },
        { name: "Media", comment: "Movies, music, and photos", saved: true, mounted: true },
        { name: "Projects", comment: "Active studio files", saved: true, mounted: true },
        { name: "Scratch", comment: "Temporary transfer drive", saved: false, mounted: false }
      ]
      selectedShareNames = ["Backups", "Media", "Projects"]
      step = "shares"
    } else if (demoMode === "settings") {
      if (shortcutField) shortcutField.text = currentShortcut
      step = "settings"
    }
  }

  function open(payloadJson) {
    resultFile = ""
    doneFile = ""
    doneSignaled = false
    opaqueBackdrop = false
    var initialServer = ""
    var demoMode = false
    if (payloadJson) {
      try {
        var payload = typeof payloadJson === "string" ? JSON.parse(payloadJson) : payloadJson
        if (payload && typeof payload === "object") {
          resultFile = String(payload.resultFile || "")
          doneFile = String(payload.doneFile || "")
          initialServer = String(payload.server || "")
          if (payload.demo) demoMode = payload.demo
          if (payload.opaqueBackdrop) opaqueBackdrop = true
        }
      } catch (e) {}
    }
    resetState()
    opened = true
    if (demoMode) {
      loadDemo(demoMode)
      return
    }
    runDiscover()
    if (initialServer !== "") {
      connectServerSaved(initialServer)
    } else {
      Qt.callLater(function() {
        if (root.opened && root.step === "servers") addressField.forceActiveFocus()
      })
    }
  }

  function close() {
    opened = false
    busy = false
    discovering = false
    currentPassword = ""
    if (passField) passField.text = ""
    if (discoverProc.running) discoverProc.running = false
    if (actionProc.running) actionProc.running = false
    signalDone(null, false)
  }

  function dismiss() {
    if (shell && typeof shell.hide === "function")
      shell.hide((manifest && manifest.id) || "share-connect")
    else
      close()
  }

  function signalDone(resultObj, hideAfter) {
    if (doneSignaled) {
      if (hideAfter) dismiss()
      return
    }
    doneSignaled = true
    if (!doneFile && !resultFile) {
      if (resultObj && resultObj.path) {
        var openPath = String(resultObj.path)
        if (openPath.indexOf("/") === 0) {
          openFolderProc.command = ["xdg-open", openPath]
          openFolderProc.running = true
        }
      }
      if (hideAfter) dismiss()
      return
    }
    var payload = JSON.stringify({
      resultFile: resultFile,
      doneFile: doneFile,
      result: resultObj
    })
    doneProc.hideAfter = !!hideAfter
    doneProc.payloadText = payload
    doneProc.stdinEnabled = true
    doneProc.running = true
  }

  function finishWithResult(resultObj) {
    signalDone(resultObj, true)
  }

  function cancelAndDismiss() {
    signalDone(null, true)
  }

  // ---- Backend calls ----

  function runDiscover() {
    discovering = true
    if (discoverProc.running) discoverProc.running = false
    discoverProc.stdoutBuf = ""
    discoverProc.streamDone = false
    discoverProc.exited = false
    discoverProc.exitCode = -1
    discoverProc.running = true
  }

  function runHelper(cmdName, reqObj, label, onSuccess) {
    if (actionProc.running) return
    errorText = ""
    busy = true
    busyText = label
    actionProc.pendingCmd = cmdName
    actionProc.pendingCallback = onSuccess
    actionProc.payloadText = JSON.stringify(reqObj || {})
    actionProc.stdoutBuf = ""
    actionProc.stderrBuf = ""
    actionProc.streamDone = false
    actionProc.exited = false
    actionProc.exitCode = -1
    actionProc.command = ["/usr/bin/python3", helperPath, cmdName]
    actionProc.stdinEnabled = true
    actionProc.running = true
  }

  function parseAddress(raw) {
    var s = String(raw || "").trim()
    if (!s) return null
    if (s.indexOf("\\\\") === 0) s = "smb://" + s.slice(2).replace(/\\/g, "/")
    else if (s.indexOf("//") === 0) s = "smb:" + s
    if (s.indexOf("://") === -1) s = "smb://" + s
    s = s.replace(/\/+$/, "")

    var schemeIdx = s.indexOf("://")
    var scheme = s.slice(0, schemeIdx).toLowerCase()
    var rest = s.slice(schemeIdx + 3)
    var slashIdx = rest.indexOf("/")
    var authority = slashIdx === -1 ? rest : rest.slice(0, slashIdx)
    var pathPart = slashIdx === -1 ? "" : rest.slice(slashIdx + 1)

    var user = ""
    var host = authority
    var atIdx = authority.lastIndexOf("@")
    if (atIdx !== -1) {
      user = authority.slice(0, atIdx)
      host = authority.slice(atIdx + 1)
    }
    if (!host) return null
    return { scheme: scheme, host: host, user: user, path: pathPart }
  }

  function encodePathSegments(pathStr) {
    var parts = String(pathStr || "").split("/")
    var out = []
    for (var i = 0; i < parts.length; i++) {
      if (parts[i].length > 0) out.push(encodeURIComponent(parts[i]))
    }
    return out.join("/")
  }

  function buildUri(scheme, host, user, pathPart) {
    // For SMB, keep clean smb://host/share URIs unless user has no domain separator;
    // Gio.MountOperation passes username + domain + password cleanly to GVfs & keyring.
    var includeUser = user && !(scheme === "smb" && user.indexOf("\\") !== -1)
    var auth = includeUser ? (encodeURIComponent(user) + "@" + host) : host
    var encPath = encodePathSegments(pathPart)
    return encPath ? (scheme + "://" + auth + "/" + encPath) : (scheme + "://" + auth + "/")
  }

  function connectToAddress(raw) {
    var parsed = parseAddress(raw)
    if (!parsed) {
      errorText = "Enter a server address like nas.local or smb://host/share."
      return
    }
    var supported = ["smb", "sftp", "nfs", "dav", "davs", "ftp", "ftps"]
    if (supported.indexOf(parsed.scheme) === -1) {
      errorText = "Unsupported protocol: " + parsed.scheme + "://"
      return
    }

    currentScheme = parsed.scheme
    currentHost = parsed.host
    currentPath = parsed.path
    currentUser = parsed.user
    currentPassword = ""
    errorText = ""

    if (parsed.scheme === "smb" && parsed.path === "") {
      queryShares(false)
    } else {
      var shareLabel = parsed.path ? parsed.path.split("/")[0] : parsed.host
      if (parsed.scheme !== "smb" && parsed.path) {
        var segs = parsed.path.split("/")
        var tail = segs[segs.length - 1]
        shareLabel = tail ? (tail + " (" + parsed.host + ")") : parsed.host
      }
      var uri = buildUri(parsed.scheme, parsed.host, parsed.user, parsed.path)
      pendingMountTargets = [{
        uri: uri,
        scheme: parsed.scheme,
        host: parsed.host,
        share: parsed.path,
        label: shareLabel
      }]
      mountTargets(pendingMountTargets, false)
    }
  }

  function queryShares(useGuest) {
    var req = {
      host: currentHost,
      user: useGuest ? "" : currentUser,
      password: useGuest ? "" : currentPassword,
      guest: useGuest
    }
    runHelper("list-shares", req, strings.t("connecting"), function(res) {
      if (res.status === "ok") {
        serverShares = Array.isArray(res.shares) ? res.shares : []
        var pre = []
        for (var i = 0; i < serverShares.length; i++) {
          if (serverShares[i].saved || serverShares[i].mounted) pre.push(serverShares[i].name)
        }
        selectedShareNames = pre
        manualShareName = ""
        if (manualShareField) manualShareField.text = ""
        step = "shares"
        Qt.callLater(function() {
          if (root.serverShares.length === 0 && manualShareField) manualShareField.forceActiveFocus()
          else overlayKeyScope.forceActiveFocus()
        })
      } else if (res.status === "auth_required") {
        authNextAction = "list"
        errorText = String(res.error || "")
        if (userField.text !== currentUser) userField.text = currentUser
        step = "auth"
        Qt.callLater(function() {
          if (userField.text.trim() === "") userField.forceActiveFocus()
          else {
            passField.forceActiveFocus()
            passField.selectAll()
          }
        })
      } else {
        errorText = String(res.error || "Could not connect to " + currentHost + ".")
      }
    })
  }

  function isShareSelected(name) {
    return selectedShareNames.indexOf(name) !== -1
  }

  function allSharesSelected() {
    if (serverShares.length === 0) return false
    return selectedShareNames.length >= serverShares.length
  }

  function toggleSelectAllShares() {
    if (allSharesSelected()) {
      selectedShareNames = []
    } else {
      var all = []
      for (var i = 0; i < serverShares.length; i++) {
        var n = String(serverShares[i].name || "")
        if (n) all.push(n)
      }
      selectedShareNames = all
    }
  }

  function toggleShareSelection(name) {
    var next = selectedShareNames.slice()
    var idx = next.indexOf(name)
    if (idx === -1) next.push(name)
    else next.splice(idx, 1)
    selectedShareNames = next
  }

  function isServerExpanded(host, shareCount) {
    var key = String(host || "").toLowerCase()
    if (key in expandedServers) return !!expandedServers[key]
    return shareCount <= 3
  }

  function toggleServerExpanded(host, shareCount) {
    var key = String(host || "").toLowerCase()
    var next = Object.assign({}, expandedServers)
    next[key] = !isServerExpanded(host, shareCount)
    expandedServers = next
  }

  function connectServerSaved(host) {
    currentScheme = "smb"
    currentHost = host
    currentUser = ""
    currentPassword = ""
    errorText = ""
    runHelper("mount-server", { host: host, remember: rememberPassword }, strings.t("connecting"), function(res) {
      if (res.status === "ok") {
        finishWithResult({
          path: String(res.path || ""),
          notice: String(res.notice || "")
        })
      } else if (res.status === "auth_required") {
        authNextAction = "mount-server"
        errorText = String(res.error || "")
        if (userField.text !== currentUser) userField.text = currentUser
        step = "auth"
        Qt.callLater(function() {
          if (userField.text.trim() === "") userField.forceActiveFocus()
          else {
            passField.forceActiveFocus()
            passField.selectAll()
          }
        })
      } else {
        errorText = String(res.error || "Could not connect to " + host + ".")
      }
    })
  }

  function connectSelectedShares(overrideNames) {
    var names = overrideNames && overrideNames.length > 0 ? overrideNames : selectedShareNames
    if (names.length === 0 && manualShareName.trim() !== "") {
      names = [manualShareName.trim().replace(/^\/+|\/+$/g, "")]
    }
    if (names.length === 0) {
      errorText = "Select at least one share to connect."
      return
    }
    var targets = []
    for (var i = 0; i < names.length; i++) {
      var shareName = names[i]
      targets.push({
        uri: buildUri("smb", currentHost, currentUser, shareName),
        scheme: "smb",
        host: currentHost,
        share: shareName,
        label: shareName
      })
    }
    pendingMountTargets = targets
    mountTargets(targets, false)
  }

  function mountTargets(targets, useGuest) {
    var req = {
      targets: targets,
      user: useGuest ? "" : currentUser,
      password: useGuest ? "" : currentPassword,
      remember: rememberPassword,
      guest: useGuest
    }
    runHelper("mount", req, strings.t("connecting"), function(res) {
      if (res.status === "ok") {
        finishWithResult({
          path: String(res.path || ""),
          notice: String(res.notice || "")
        })
      } else if (res.status === "auth_required") {
        authNextAction = "mount"
        errorText = String(res.error || "")
        if (userField.text !== currentUser) userField.text = currentUser
        step = "auth"
        Qt.callLater(function() {
          if (userField.text.trim() === "") userField.forceActiveFocus()
          else {
            passField.forceActiveFocus()
            passField.selectAll()
          }
        })
      } else {
        errorText = String(res.error || "Could not mount share.")
      }
    })
  }

  function submitAuth(useGuest) {
    if (busy) return
    currentUser = userField.text.trim()
    currentPassword = passField.text
    errorText = ""
    if (authNextAction === "list") {
      queryShares(useGuest)
    } else if (authNextAction === "mount-server") {
      var req = {
        host: currentHost,
        user: useGuest ? "" : currentUser,
        password: useGuest ? "" : currentPassword,
        remember: rememberPassword,
        guest: useGuest
      }
      runHelper("mount-server", req, strings.t("connecting"), function(res) {
        if (res.status === "ok") {
          finishWithResult({
            path: String(res.path || ""),
            notice: String(res.notice || "")
          })
        } else if (res.status === "auth_required") {
          errorText = String(res.error || "")
          Qt.callLater(function() {
            passField.forceActiveFocus()
            passField.selectAll()
          })
        } else {
          errorText = String(res.error || "Could not connect to " + currentHost + ".")
        }
      })
    } else {
      // Rebuild target URIs with username when non-SMB protocols (especially SFTP) need user@ in URI
      var targets = []
      for (var i = 0; i < pendingMountTargets.length; i++) {
        var t = pendingMountTargets[i]
        var nextUri = t.uri
        if (!useGuest && currentUser !== "" && t.host) {
          nextUri = buildUri(t.scheme || "smb", t.host, currentUser, t.share || "")
        }
        targets.push({
          uri: nextUri,
          scheme: t.scheme,
          host: t.host,
          share: t.share,
          label: t.label
        })
      }
      pendingMountTargets = targets
      mountTargets(targets, useGuest)
    }
  }

  function unmountSaved(uri) {
    runHelper("unmount", { uri: uri }, "Unmounting…", function(res) {
      if (res.status !== "ok") errorText = String(res.error || "Could not unmount.")
      runDiscover()
    })
  }

  function unmountServer(host) {
    runHelper("unmount-server", { host: host }, "Unmounting…", function(res) {
      if (res.status !== "ok") errorText = String(res.error || "Could not unmount.")
      runDiscover()
    })
  }

  function removeSaved(uri) {
    runHelper("remove", { uri: uri }, "Removing…", function(res) {
      if (res.status !== "ok") errorText = String(res.error || "Could not remove.")
      runDiscover()
    })
  }

  function removeServer(host) {
    runHelper("remove-server", { host: host }, "Removing…", function(res) {
      if (res.status !== "ok") errorText = String(res.error || "Could not remove.")
      runDiscover()
    })
  }

  function removeRecent(host) {
    runHelper("remove-recent", { host: host }, "Removing…", function(res) {
      if (res.status !== "ok") errorText = String(res.error || "Could not remove.")
      runDiscover()
    })
  }

  function activePluginId() {
    return (manifest && manifest.id) ? String(manifest.id) : ""
  }

  function openSettings() {
    errorText = ""
    settingsNotice = ""
    step = "settings"
    refreshSettings()
  }

  function refreshSettings() {
    runHelper("settings-info", { pluginId: activePluginId() }, "Loading…", function(res) {
      if (res.status === "ok") {
        currentShortcut = String(res.shortcut || "")
        bindingsPath = String(res.bindingsPath || "")
        folioAvailable = !!res.folioAvailable
        folioInstalled = !!res.folioInstalled
        settingsSavedCount = Number(res.savedCount || 0)
        settingsRecentCount = Number(res.recentCount || 0)
        settingsKeyringCount = Number(res.keyringCount || 0)
        settingsKeyringEntries = (res.keyringEntries && res.keyringEntries.length !== undefined) ? res.keyringEntries : []
        if (shortcutField) shortcutField.text = currentShortcut
      } else {
        errorText = String(res.error || "Could not load settings.")
      }
    })
  }

  function saveShortcut(keyText) {
    settingsNotice = ""
    errorText = ""
    runHelper("set-shortcut", { pluginId: activePluginId(), shortcut: String(keyText || "").trim() }, "Saving…", function(res) {
      if (res.status === "ok") {
        currentShortcut = String(res.shortcut || "")
        if (shortcutField) shortcutField.text = currentShortcut
        settingsNotice = currentShortcut ? ("Saved shortcut: " + currentShortcut) : "Shortcut removed."
      } else {
        errorText = String(res.error || "Could not save shortcut.")
      }
    })
  }

  function openBindingsFile() {
    if (!bindingsPath || bindingsPath.indexOf("/") !== 0) return
    openFolderProc.command = ["xdg-open", bindingsPath]
    openFolderProc.running = true
    cancelAndDismiss()
  }

  function toggleFolioSidebar() {
    settingsNotice = ""
    errorText = ""
    var want = !folioInstalled
    runHelper("toggle-folio", { enable: want }, want ? "Enabling…" : "Removing…", function(res) {
      if (res.status === "ok") {
        folioInstalled = !!res.folioInstalled
        settingsNotice = folioInstalled
          ? "Folio sidebar enabled — press F5 in Folio."
          : "Folio sidebar plugin removed."
      } else {
        errorText = String(res.error || "Could not update Folio plugin.")
      }
    })
  }

  function clearRecentServers() {
    settingsNotice = ""
    runHelper("clear-recent", {}, "Clearing…", function(res) {
      if (res.status === "ok") {
        settingsRecentCount = 0
        recentServers = []
        settingsNotice = "Cleared recent servers."
      } else {
        errorText = String(res.error || "Could not clear recent servers.")
      }
    })
  }

  function clearSavedShares() {
    settingsNotice = ""
    runHelper("clear-saved", {}, "Clearing…", function(res) {
      if (res.status === "ok") {
        settingsSavedCount = 0
        settingsNotice = "Cleared saved shares."
        runDiscover()
      } else {
        errorText = String(res.error || "Could not clear saved shares.")
      }
    })
  }

  function clearSavedPasswords() {
    settingsNotice = ""
    runHelper("clear-keyring", {}, "Clearing…", function(res) {
      if (res.status === "ok") {
        settingsKeyringCount = 0
        settingsKeyringEntries = []
        settingsNotice = "Cleared saved SMB passwords from keyring."
      } else {
        errorText = String(res.error || "Could not clear saved passwords.")
      }
    })
  }

  function keyringSummary() {
    if (settingsKeyringCount === 0) return strings.t("noneSaved")
    var names = []
    for (var i = 0; i < settingsKeyringEntries.length && i < 3; i++) {
      var e = settingsKeyringEntries[i]
      if (e && e.server) names.push(e.user ? (e.user + "@" + e.server) : e.server)
    }
    var out = names.join(", ")
    if (settingsKeyringEntries.length > 3) out += " (+" + (settingsKeyringEntries.length - 3) + ")"
    return out || Commons.I18n.formatNumber(settingsKeyringCount)
  }

  function filteredRecent() {
    var seen = {}
    for (var i = 0; i < discoveredServers.length; i++) {
      var dh = String(discoveredServers[i].host || "").toLowerCase()
      var dip = String(discoveredServers[i].ip || "").toLowerCase()
      if (dh) seen[dh] = true
      if (dip) seen[dip] = true
    }
    var out = []
    for (var j = 0; j < recentServers.length; j++) {
      var h = String(recentServers[j] || "")
      if (h && !seen[h.toLowerCase()]) out.push(h)
    }
    return out
  }

  // ---- Processes ----

  Process {
    id: discoverProc
    property string stdoutBuf: ""
    property string stderrBuf: ""
    property bool streamDone: false
    property bool exited: false
    property int exitCode: -1

    function maybeFinish() {
      if (!streamDone || !exited) return
      root.discovering = false
      if (exitCode !== 0 || !stdoutBuf.trim()) {
        console.warn("connect-server: discover failed", exitCode, root.helperPath, stderrBuf)
        return
      }
      try {
        var parsed = JSON.parse(stdoutBuf)
        if (parsed.status === "ok") {
          root.discoveredServers = Array.isArray(parsed.discovered) ? parsed.discovered : []
          root.recentServers = Array.isArray(parsed.recent) ? parsed.recent : []
          root.savedShares = Array.isArray(parsed.saved) ? parsed.saved : []
          root.savedServers = Array.isArray(parsed.savedServers) ? parsed.savedServers : []
          if (parsed.shortcut !== undefined) root.currentShortcut = String(parsed.shortcut || "")
          console.debug("connect-server: discovered", root.discoveredServers.length, "servers,", root.savedServers.length, "saved servers")
        }
      } catch (e) {
        console.warn("connect-server: discover parse error", e)
      }
    }

    command: ["/usr/bin/python3", root.helperPath, "discover"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        discoverProc.stdoutBuf = String(text || "")
        discoverProc.streamDone = true
        discoverProc.maybeFinish()
      }
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: discoverProc.stderrBuf = String(text || "").trim()
    }
    onExited: function(code) {
      discoverProc.exitCode = code
      discoverProc.exited = true
      discoverProc.maybeFinish()
    }
  }

  Process {
    id: actionProc
    property string pendingCmd: ""
    property var pendingCallback: null
    property string payloadText: ""
    property string stdoutBuf: ""
    property string stderrBuf: ""
    property bool streamDone: false
    property bool exited: false
    property int exitCode: -1

    function maybeFinish() {
      if (!streamDone || !exited) return
      root.busy = false
      root.busyText = ""
      var cb = pendingCallback
      pendingCallback = null
      if (!root.opened) return
      var res = { status: "error", error: stderrBuf || "Operation failed." }
      if (stdoutBuf.trim()) {
        try { res = JSON.parse(stdoutBuf) } catch (e) {}
      }
      console.debug("connect-server:", pendingCmd, "exit=" + exitCode, "status=" + (res.status || ""), "error=" + (res.error || ""), stderrBuf ? ("stderr=" + stderrBuf) : "")
      if (cb) cb(res)
    }

    stdinEnabled: true
    onStarted: {
      if (stdinEnabled) {
        write(payloadText + "\n")
        stdinEnabled = false
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        actionProc.stdoutBuf = String(text || "")
        actionProc.streamDone = true
        actionProc.maybeFinish()
      }
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: actionProc.stderrBuf = String(text || "").trim()
    }
    onExited: function(code) {
      actionProc.exitCode = code
      actionProc.exited = true
      actionProc.maybeFinish()
    }
  }

  Process {
    id: doneProc
    property string payloadText: ""
    property bool hideAfter: false
    command: ["/usr/bin/python3", root.helperPath, "write-ipc"]
    stdinEnabled: true
    onStarted: {
      if (stdinEnabled) {
        write(payloadText + "\n")
        stdinEnabled = false
      }
    }
    onExited: {
      if (hideAfter) {
        hideAfter = false
        root.dismiss()
      }
    }
  }

  Process {
    id: openFolderProc
  }

  // ---- UI ----

  OverlayWindow {
    id: overlay
    shown: root.opened
    WlrLayershell.namespace: "omarchy-share-connect"

    FocusScope {
      id: overlayKeyScope
      anchors.fill: parent
      focus: true

      Keys.onEscapePressed: {
        if (root.step !== "servers" && !root.busy) {
          root.errorText = ""
          root.settingsNotice = ""
          root.step = "servers"
          Qt.callLater(function() { addressField.forceActiveFocus() })
        } else {
          root.cancelAndDismiss()
        }
      }

      Keys.onReturnPressed: {
        if (root.step === "shares" && !root.busy && (root.selectedShareNames.length > 0 || root.manualShareName.trim().length > 0)) {
          root.connectSelectedShares([])
        }
      }

      Rectangle {
        anchors.fill: parent
        color: root.opaqueBackdrop ? Commons.Color.background : Util.alpha(Commons.Color.background, 0.68)

        MouseArea {
          anchors.fill: parent
          onClicked: root.cancelAndDismiss()
        }

      BorderSurface {
        id: card
        anchors.centerIn: parent
        width: Math.min(parent.width - Style.space(32), Style.space(480))
        height: Math.min(
          parent.height - Style.space(64),
          card.contentTopInset + card.contentBottomInset + cardBody.implicitHeight
        )
        color: Commons.Color.background
        borderSpec: Border.flat(Commons.Color.accent, Style.normalBorderWidth)
        padding: Style.space(20)
        radius: Style.cornerRadius

        opacity: root.opened ? 1 : 0
        scale: root.opened ? 1 : 0.97
        Behavior on opacity { NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }
        Behavior on scale {
          NumberAnimation { duration: Style.duration(180); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut }
        }
        Behavior on height { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }

        // Swallow clicks inside the card so they don't dismiss the scrim
        MouseArea { anchors.fill: parent; onClicked: {} }

        ColumnLayout {
          id: cardBody
          anchors.fill: parent
          anchors.topMargin: card.contentTopInset
          anchors.rightMargin: card.contentRightInset
          anchors.bottomMargin: card.contentBottomInset
          anchors.leftMargin: card.contentLeftInset
          spacing: Style.space(14)

          // ---- Header ----
          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(10)

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(2)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: root.step === "auth"
                  ? strings.t("signInTo").arg(root.currentHost)
                  : (root.step === "shares"
                    ? strings.t("sharesOn").arg(root.currentHost)
                    : (root.step === "settings" ? strings.t("settingsTitle") : strings.t("title")))
                color: Commons.Color.foreground
                font.family: Style.font.family
                font.pixelSize: Style.font.title
                font.bold: true
              }

              Text {
                visible: root.step === "auth" || root.step === "shares"
                textFormat: Text.PlainText
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: root.currentScheme.toUpperCase() + "://" + root.currentHost
                color: Util.alpha(Commons.Color.foreground, 0.62)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            Button {
              visible: root.step === "servers"
              iconText: "󰒓"
              tooltipText: strings.t("settings")
              enabled: !root.busy
              onClicked: root.openSettings()
            }

            Button {
              iconText: "󰅖"
              tooltipText: "Close"
              onClicked: root.cancelAndDismiss()
            }
          }

          PanelSeparator { Layout.fillWidth: true }

          // ---- STEP 1: SERVERS ----
          ColumnLayout {
            visible: root.step === "servers"
            Layout.fillWidth: true
            spacing: Style.space(12)

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              TextField {
                id: addressField
                Layout.fillWidth: true
                placeholderText: strings.t("addressPlaceholder")
                enabled: !root.busy
                onTextChanged: root.addressInput = text
                onAccepted: root.connectToAddress(addressField.text)
              }

              Button {
                text: root.busy ? strings.t("connecting") : strings.t("go")
                iconText: root.busy ? "󰑓" : ""
                iconSpinning: root.busy
                bordered: true
                selected: true
                enabled: !root.busy && root.addressInput.trim().length > 0
                onClicked: root.connectToAddress(root.addressInput)
              }
            }

            // Visible inline status banner while connecting from server list
            RowLayout {
              visible: root.busy
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: "󰑓"
                color: Commons.Color.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.icon
                RotationAnimator on rotation {
                  running: root.busy && root.step === "servers" && Style.duration(900) > 0
                  from: 0
                  to: 360
                  duration: Math.max(1, Style.duration(900))
                  loops: Animation.Infinite
                }
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: root.currentHost ? (root.busyText + " " + root.currentHost) : root.busyText
                color: Util.alpha(Commons.Color.foreground, 0.78)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            // Scrollable server & saved-share sections
            Flickable {
              Layout.fillWidth: true
              Layout.preferredHeight: Math.min(serversListCol.implicitHeight, Style.space(420))
              contentWidth: width
              contentHeight: serversListCol.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              ColumnLayout {
                id: serversListCol
                width: parent.width
                spacing: Style.space(10)

                // Discovered section
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)
                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("discovered").toUpperCase()
                    color: Util.alpha(Commons.Color.foreground, 0.55)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: 1
                  }
                  Item { Layout.fillWidth: true }
                  Text {
                    visible: root.discovering
                    textFormat: Text.PlainText
                    text: strings.t("scanning")
                    color: Util.alpha(Commons.Color.foreground, 0.55)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                }

                Text {
                  visible: !root.discovering && root.discoveredServers.length === 0
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  wrapMode: Text.WordWrap
                  text: strings.t("noServers")
                  color: Util.alpha(Commons.Color.foreground, 0.55)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }

                Repeater {
                  model: root.discoveredServers

                  BorderSurface {
                    required property var modelData
                    Layout.fillWidth: true
                    height: Style.space(42)
                    color: srvMouse.containsMouse ? Util.alpha(Commons.Color.foreground, 0.08) : "transparent"
                    borderSpec: Border.flat(
                      srvMouse.containsMouse ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.14),
                      Style.normalBorderWidth
                    )
                    radius: Style.cornerRadius

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(12)
                      anchors.rightMargin: Style.space(12)
                      spacing: Style.space(10)

                      Text {
                        textFormat: Text.PlainText
                        text: modelData.scheme === "smb" ? "󰒍" : "󰣀"
                        color: Commons.Color.accent
                        font.family: Style.font.family
                        font.pixelSize: Style.font.icon
                      }

                      ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        Text {
                          textFormat: Text.PlainText
                          Layout.fillWidth: true
                          elide: Text.ElideRight
                          text: String(modelData.name || modelData.host || "")
                          color: Commons.Color.foreground
                          font.family: Style.font.family
                          font.pixelSize: Style.font.body
                        }

                        Text {
                          textFormat: Text.PlainText
                          Layout.fillWidth: true
                          elide: Text.ElideRight
                          text: String(modelData.host || "") + (modelData.ip ? (" · " + String(modelData.ip)) : "")
                          color: Util.alpha(Commons.Color.foreground, 0.58)
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                        }
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: String(modelData.scheme || "smb").toUpperCase()
                        color: Util.alpha(Commons.Color.foreground, 0.62)
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                      }
                    }

                    MouseArea {
                      id: srvMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      enabled: !root.busy
                      onClicked: root.connectToAddress(String(modelData.scheme || "smb") + "://" + String(modelData.host || ""))
                    }
                  }
                }

                // Recent servers (only those not already in Discovered)
                Text {
                  visible: root.filteredRecent().length > 0
                  textFormat: Text.PlainText
                  Layout.topMargin: Style.space(4)
                  text: strings.t("recent").toUpperCase()
                  color: Util.alpha(Commons.Color.foreground, 0.55)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.letterSpacing: 1
                }

                Repeater {
                  model: root.filteredRecent()

                  BorderSurface {
                    required property string modelData
                    Layout.fillWidth: true
                    height: Style.space(36)
                    color: recMouse.containsMouse ? Util.alpha(Commons.Color.foreground, 0.08) : "transparent"
                    borderSpec: Border.flat(
                      recMouse.containsMouse ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.14),
                      Style.normalBorderWidth
                    )
                    radius: Style.cornerRadius

                    MouseArea {
                      id: recMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      enabled: !root.busy
                      onClicked: root.connectToAddress(modelData)
                    }

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(12)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(10)

                      Text {
                        textFormat: Text.PlainText
                        text: "󰋚"
                        color: Util.alpha(Commons.Color.foreground, 0.68)
                        font.family: Style.font.family
                        font.pixelSize: Style.font.icon
                      }

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: modelData
                        color: Commons.Color.foreground
                        font.family: Style.font.family
                        font.pixelSize: Style.font.body
                      }

                      Button {
                        iconText: "󰅖"
                        tooltipText: strings.t("forgetRecent")
                        enabled: !root.busy
                        onClicked: root.removeRecent(modelData)
                      }
                    }
                  }
                }

                // Saved & Mounted shares (grouped under each server)
                Text {
                  visible: root.savedServers.length > 0
                  textFormat: Text.PlainText
                  Layout.topMargin: Style.space(4)
                  text: strings.t("saved").toUpperCase()
                  color: Util.alpha(Commons.Color.foreground, 0.55)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.letterSpacing: 1
                }

                Repeater {
                  model: root.savedServers

                  BorderSurface {
                    id: savedServerCard
                    required property var modelData
                    readonly property var serverShareList: (modelData && modelData.shares && modelData.shares.length !== undefined) ? modelData.shares : []
                    readonly property bool expanded: root.isServerExpanded(modelData.host, serverShareList.length)

                    Layout.fillWidth: true
                    implicitHeight: serverGroupCol.implicitHeight + Style.space(8)
                    color: "transparent"
                    borderSpec: Border.flat(
                      modelData.mountedCount > 0
                        ? Util.alpha(Commons.Color.accent, 0.45)
                        : Util.alpha(Commons.Color.foreground, 0.16),
                      Style.normalBorderWidth
                    )
                    radius: Style.cornerRadius

                    ColumnLayout {
                      id: serverGroupCol
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.top: parent.top
                      anchors.margins: Style.space(4)
                      spacing: Style.space(2)

                      // Server header row
                      Rectangle {
                        Layout.fillWidth: true
                        height: Style.space(38)
                        radius: Style.cornerRadius
                        color: srvHdrMouse.containsMouse ? Util.alpha(Commons.Color.foreground, 0.08) : "transparent"

                        MouseArea {
                          id: srvHdrMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          cursorShape: Qt.PointingHandCursor
                          enabled: !root.busy
                          onClicked: {
                            if (savedServerCard.modelData.mountedCount > 0 && savedServerCard.modelData.folderPath) {
                              root.finishWithResult({ path: String(savedServerCard.modelData.folderPath), notice: "" })
                            } else if (savedServerCard.modelData.savedCount > 0) {
                              root.connectServerSaved(String(savedServerCard.modelData.host || ""))
                            } else {
                              root.connectToAddress(String(savedServerCard.modelData.scheme || "smb") + "://" + String(savedServerCard.modelData.host || ""))
                            }
                          }
                        }

                        RowLayout {
                          anchors.fill: parent
                          anchors.leftMargin: Style.space(6)
                          anchors.rightMargin: Style.space(4)
                          spacing: Style.space(6)

                          Button {
                            iconText: savedServerCard.expanded ? "󰅀" : "󰅂"
                            tooltipText: savedServerCard.expanded ? "Collapse" : "Expand"
                            onClicked: root.toggleServerExpanded(savedServerCard.modelData.host, savedServerCard.serverShareList.length)
                          }

                          Text {
                            textFormat: Text.PlainText
                            text: "󰒍"
                            color: savedServerCard.modelData.mountedCount > 0 ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.72)
                            font.family: Style.font.family
                            font.pixelSize: Style.font.icon
                          }

                          ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 0

                            Text {
                              textFormat: Text.PlainText
                              Layout.fillWidth: true
                              elide: Text.ElideRight
                              text: String(savedServerCard.modelData.name || savedServerCard.modelData.host || "")
                              color: Commons.Color.foreground
                              font.family: Style.font.family
                              font.pixelSize: Style.font.body
                              font.bold: true
                            }

                            Text {
                              textFormat: Text.PlainText
                              Layout.fillWidth: true
                              elide: Text.ElideRight
                              text: savedServerCard.modelData.mountedCount > 0
                                ? (Commons.I18n.formatNumber(savedServerCard.modelData.mountedCount) + "/" + Commons.I18n.formatNumber(savedServerCard.serverShareList.length) + " " + strings.t("mounted").toLowerCase())
                                : strings.tn("shareCount", savedServerCard.serverShareList.length).arg(Commons.I18n.formatNumber(savedServerCard.serverShareList.length))
                              color: savedServerCard.modelData.mountedCount > 0 ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.58)
                              font.family: Style.font.family
                              font.pixelSize: Style.font.caption
                            }
                          }

                          Button {
                            visible: String(savedServerCard.modelData.scheme || "smb") === "smb"
                            iconText: "󰐕"
                            tooltipText: strings.t("browseShares")
                            enabled: !root.busy
                            onClicked: root.connectToAddress("smb://" + String(savedServerCard.modelData.host || ""))
                          }

                          Button {
                            visible: savedServerCard.modelData.mountedCount > 0
                            iconText: "󰇪"
                            tooltipText: strings.t("unmountAll")
                            enabled: !root.busy
                            onClicked: root.unmountServer(String(savedServerCard.modelData.host || ""))
                          }

                          Button {
                            visible: savedServerCard.modelData.savedCount > 0
                            iconText: "󰆴"
                            tooltipText: strings.t("removeServer")
                            enabled: !root.busy
                            onClicked: root.removeServer(String(savedServerCard.modelData.host || ""))
                          }
                        }
                      }

                      // Nested shares under this server
                      Repeater {
                        model: savedServerCard.expanded ? savedServerCard.serverShareList : []

                        Rectangle {
                          required property var modelData
                          Layout.fillWidth: true
                          height: Style.space(32)
                          radius: Style.cornerRadius
                          color: nestMouse.containsMouse ? Util.alpha(Commons.Color.foreground, 0.06) : "transparent"

                          MouseArea {
                            id: nestMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            enabled: !root.busy
                            onClicked: {
                              if (modelData.mounted && modelData.path) {
                                root.finishWithResult({ path: String(modelData.path), notice: "" })
                              } else {
                                root.connectToAddress(String(modelData.uri || ""))
                              }
                            }
                          }

                          RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: Style.space(32)
                            anchors.rightMargin: Style.space(4)
                            spacing: Style.space(8)

                            Text {
                              textFormat: Text.PlainText
                              text: "󰉋"
                              color: modelData.mounted ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.6)
                              font.family: Style.font.family
                              font.pixelSize: Style.font.caption
                            }

                            Text {
                              textFormat: Text.PlainText
                              Layout.fillWidth: true
                              elide: Text.ElideRight
                              text: String(modelData.label || modelData.share || modelData.uri || "")
                              color: Commons.Color.foreground
                              font.family: Style.font.family
                              font.pixelSize: Style.font.caption
                            }

                            Text {
                              visible: !!modelData.mounted
                              textFormat: Text.PlainText
                              text: strings.t("mounted")
                              color: Commons.Color.accent
                              font.family: Style.font.family
                              font.pixelSize: Style.font.caption
                            }

                            Button {
                              visible: !!modelData.mounted
                              iconText: "󰇪"
                              tooltipText: strings.t("unmount")
                              enabled: !root.busy
                              onClicked: root.unmountSaved(String(modelData.mountUri || modelData.uri || ""))
                            }

                            Button {
                              visible: !modelData.ephemeral
                              iconText: "󰆴"
                              tooltipText: strings.t("remove")
                              enabled: !root.busy
                              onClicked: root.removeSaved(String(modelData.uri || ""))
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }

            // Subtle shortcut footer on main Servers view
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: root.currentShortcut
                  ? strings.t("shortcutSetFooter").arg(root.currentShortcut)
                  : strings.t("shortcutUnsetFooter")
                color: Util.alpha(Commons.Color.foreground, 0.5)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption

                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  enabled: !root.busy
                  onClicked: root.openSettings()
                }
              }
            }
          }

          // ---- STEP 4: SETTINGS ----
          ColumnLayout {
            visible: root.step === "settings"
            Layout.fillWidth: true
            spacing: Style.space(12)

            // Keyboard Shortcut
            Text {
              textFormat: Text.PlainText
              text: strings.t("shortcutSection").toUpperCase()
              color: Util.alpha(Commons.Color.foreground, 0.55)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.letterSpacing: 1
            }

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              TextField {
                id: shortcutField
                Layout.fillWidth: true
                placeholderText: strings.t("shortcutPlaceholder")
                enabled: !root.busy
                onAccepted: root.saveShortcut(shortcutField.text)
              }

              Button {
                text: strings.t("save")
                bordered: true
                selected: true
                enabled: !root.busy && shortcutField.text.trim().length > 0
                onClicked: root.saveShortcut(shortcutField.text)
              }

              Button {
                visible: root.currentShortcut !== ""
                text: strings.t("clear")
                bordered: true
                enabled: !root.busy
                onClicked: root.saveShortcut("")
              }
            }

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: strings.t("shortcutHint")
                color: Util.alpha(Commons.Color.foreground, 0.58)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }

              Button {
                text: strings.t("editBindings")
                bordered: true
                enabled: !root.busy
                onClicked: root.openBindingsFile()
              }
            }

            // Folio Sidebar Integration
            PanelSeparator { visible: root.folioAvailable; Layout.fillWidth: true }

            Text {
              visible: root.folioAvailable
              textFormat: Text.PlainText
              text: strings.t("folioSection").toUpperCase()
              color: Util.alpha(Commons.Color.foreground, 0.55)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.letterSpacing: 1
            }

            RowLayout {
              visible: root.folioAvailable
              Layout.fillWidth: true
              spacing: Style.space(10)

              ColumnLayout {
                Layout.fillWidth: true
                spacing: 0

                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: strings.t("folioSidebarLabel")
                  color: Commons.Color.foreground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                }

                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: root.folioInstalled ? strings.t("folioInstalledHint") : strings.t("folioNotInstalledHint")
                  color: root.folioInstalled ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.58)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              ToggleSwitch {
                checked: root.folioInstalled
                busy: root.busy
                interactive: !root.busy
                onToggled: root.toggleFolioSidebar()
              }
            }

            // Saved Data & Credentials
            PanelSeparator { Layout.fillWidth: true }

            Text {
              textFormat: Text.PlainText
              text: strings.t("dataSection").toUpperCase()
              color: Util.alpha(Commons.Color.foreground, 0.55)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.letterSpacing: 1
            }

            // Recent servers row
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: strings.t("recentServersLabel")
                  color: Commons.Color.foreground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                }
                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: root.settingsRecentCount > 0 ? Commons.I18n.formatNumber(root.settingsRecentCount) : strings.t("noneSaved")
                  color: Util.alpha(Commons.Color.foreground, 0.58)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              Button {
                text: strings.t("clear")
                bordered: true
                enabled: !root.busy && root.settingsRecentCount > 0
                onClicked: root.clearRecentServers()
              }
            }

            // Saved shares row
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: strings.t("savedSharesLabel")
                  color: Commons.Color.foreground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                }
                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: root.settingsSavedCount > 0 ? Commons.I18n.formatNumber(root.settingsSavedCount) : strings.t("noneSaved")
                  color: Util.alpha(Commons.Color.foreground, 0.58)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              Button {
                text: strings.t("clear")
                bordered: true
                enabled: !root.busy && root.settingsSavedCount > 0
                onClicked: root.clearSavedShares()
              }
            }

            // Saved SMB passwords row
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                Text {
                  textFormat: Text.PlainText
                  text: strings.t("savedPasswordsLabel")
                  color: Commons.Color.foreground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                }
                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: root.keyringSummary()
                  color: Util.alpha(Commons.Color.foreground, 0.58)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              Button {
                text: strings.t("clear")
                bordered: true
                enabled: !root.busy && root.settingsKeyringCount > 0
                onClicked: root.clearSavedPasswords()
              }
            }

            Text {
              visible: root.settingsNotice !== ""
              textFormat: Text.PlainText
              Layout.fillWidth: true
              wrapMode: Text.WordWrap
              text: root.settingsNotice
              color: Commons.Color.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
          }

          // ---- STEP 2: SIGN IN ----
          ColumnLayout {
            visible: root.step === "auth"
            Layout.fillWidth: true
            spacing: Style.space(10)

            Text {
              textFormat: Text.PlainText
              text: strings.t("username")
              color: Util.alpha(Commons.Color.foreground, 0.72)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            TextField {
              id: userField
              Layout.fillWidth: true
              placeholderText: "name or DOMAIN\\name"
              enabled: !root.busy
              onTextChanged: root.currentUser = text
              onAccepted: passField.forceActiveFocus()
              KeyNavigation.tab: passField
            }

            Text {
              textFormat: Text.PlainText
              text: strings.t("password")
              color: Util.alpha(Commons.Color.foreground, 0.72)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            Item {
              Layout.fillWidth: true
              implicitHeight: passField.implicitHeight

              TextField {
                id: passField
                anchors.fill: parent
                password: true
                revealed: root.passwordRevealed
                trailingPadding: Style.space(36)
                placeholderText: strings.t("password")
                enabled: !root.busy
                onTextChanged: root.currentPassword = text
                onAccepted: root.submitAuth(false)
                KeyNavigation.backtab: userField
              }

              Button {
                anchors.right: parent.right
                anchors.rightMargin: Style.space(4)
                anchors.verticalCenter: parent.verticalCenter
                iconText: root.passwordRevealed ? "󰈉" : "󰈈"
                tooltipText: root.passwordRevealed ? "Hide password" : "Show password"
                onClicked: root.passwordRevealed = !root.passwordRevealed
              }
            }

            RowLayout {
              Layout.fillWidth: true
              Layout.topMargin: Style.space(2)
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: strings.t("rememberPassword")
                color: Commons.Color.foreground
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }

              ToggleSwitch {
                checked: root.rememberPassword
                interactive: !root.busy
                onToggled: root.rememberPassword = !root.rememberPassword
              }
            }
          }

          // ---- STEP 3: SHARES PICKER ----
          ColumnLayout {
            visible: root.step === "shares"
            Layout.fillWidth: true
            spacing: Style.space(10)

            RowLayout {
              visible: root.serverShares.length > 0
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: strings.tn("shareCount", root.serverShares.length)
                  .arg(Commons.I18n.formatNumber(root.serverShares.length))
                color: Util.alpha(Commons.Color.foreground, 0.62)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }

              Button {
                text: root.allSharesSelected() ? strings.t("clearSelection") : strings.t("selectAll")
                iconText: root.allSharesSelected() ? "󰄱" : "󰄲"
                bordered: true
                enabled: !root.busy
                onClicked: root.toggleSelectAllShares()
              }
            }

            Flickable {
              visible: root.serverShares.length > 0
              Layout.fillWidth: true
              Layout.preferredHeight: Math.min(sharesCol.implicitHeight, Style.space(300))
              contentWidth: width
              contentHeight: sharesCol.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              ColumnLayout {
                id: sharesCol
                width: parent.width
                spacing: Style.space(6)

                Repeater {
                  model: root.serverShares

                  BorderSurface {
                    required property var modelData
                    readonly property bool checked: root.isShareSelected(String(modelData.name || ""))

                    Layout.fillWidth: true
                    height: Style.space(40)
                    color: checked
                      ? Util.alpha(Commons.Color.accent, 0.14)
                      : (shMouse.containsMouse ? Util.alpha(Commons.Color.foreground, 0.08) : "transparent")
                    borderSpec: Border.flat(
                      checked
                        ? Commons.Color.accent
                        : (shMouse.containsMouse ? Util.alpha(Commons.Color.accent, 0.65) : Util.alpha(Commons.Color.foreground, 0.14)),
                      Style.normalBorderWidth
                    )
                    radius: Style.cornerRadius

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(12)
                      anchors.rightMargin: Style.space(12)
                      spacing: Style.space(10)

                      Text {
                        textFormat: Text.PlainText
                        text: checked ? "󰄲" : "󰄱"
                        color: checked ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.55)
                        font.family: Style.font.family
                        font.pixelSize: Style.font.icon
                      }

                      ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        Text {
                          textFormat: Text.PlainText
                          Layout.fillWidth: true
                          elide: Text.ElideRight
                          text: String(modelData.name || "")
                          color: Commons.Color.foreground
                          font.family: Style.font.family
                          font.pixelSize: Style.font.body
                        }

                        Text {
                          visible: String(modelData.comment || "") !== ""
                          textFormat: Text.PlainText
                          Layout.fillWidth: true
                          elide: Text.ElideRight
                          text: String(modelData.comment || "")
                          color: Util.alpha(Commons.Color.foreground, 0.58)
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                        }
                      }

                      Text {
                        visible: !!modelData.mounted
                        textFormat: Text.PlainText
                        text: strings.t("mounted")
                        color: Commons.Color.accent
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                      }
                    }

                    MouseArea {
                      id: shMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      enabled: !root.busy
                      onClicked: root.toggleShareSelection(String(modelData.name || ""))
                      onDoubleClicked: root.connectSelectedShares([String(modelData.name || "")])
                    }
                  }
                }
              }
            }

            // Fallback when server returned 0 browsable shares
            ColumnLayout {
              visible: root.serverShares.length === 0
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: strings.t("noShares")
                color: Util.alpha(Commons.Color.foreground, 0.65)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }

              TextField {
                id: manualShareField
                Layout.fillWidth: true
                placeholderText: strings.t("enterShareManually")
                enabled: !root.busy
                onTextChanged: root.manualShareName = text
                onAccepted: root.connectSelectedShares([])
              }
            }
          }

          // ---- Inline Error Banner ----
          Text {
            visible: root.errorText !== ""
            textFormat: Text.PlainText
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            text: root.errorText
            color: Commons.Color.urgent
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          // ---- Footer (for Auth & Shares steps) ----
          RowLayout {
            visible: root.step !== "servers"
            Layout.fillWidth: true
            spacing: Style.space(8)

            Button {
              text: strings.t("back")
              bordered: true
              enabled: !root.busy
              onClicked: {
                root.errorText = ""
                root.settingsNotice = ""
                root.step = "servers"
                Qt.callLater(function() { addressField.forceActiveFocus() })
              }
            }

            Text {
              visible: root.step === "shares" && root.selectedShareNames.length > 0
              textFormat: Text.PlainText
              Layout.fillWidth: true
              elide: Text.ElideRight
              text: strings.tn("selectedCount", root.selectedShareNames.length)
                .arg(Commons.I18n.formatNumber(root.selectedShareNames.length))
              color: Util.alpha(Commons.Color.foreground, 0.62)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            Item {
              visible: !(root.step === "shares" && root.selectedShareNames.length > 0)
              Layout.fillWidth: true
            }

            Button {
              visible: root.step === "auth"
              text: strings.t("guest")
              bordered: true
              enabled: !root.busy
              onClicked: root.submitAuth(true)
            }

            Button {
              visible: root.step === "auth"
              text: root.busy ? strings.t("signingIn") : strings.t("signIn")
              iconText: root.busy ? "󰑓" : ""
              iconSpinning: root.busy
              bordered: true
              selected: true
              enabled: !root.busy && root.currentUser.trim().length > 0
              onClicked: root.submitAuth(false)
            }

            Button {
              visible: root.step === "shares"
              text: root.busy ? strings.t("connecting") : strings.t("connect")
              iconText: root.busy ? "󰑓" : ""
              iconSpinning: root.busy
              bordered: true
              selected: true
              enabled: !root.busy && (root.selectedShareNames.length > 0 || root.manualShareName.trim().length > 0)
              onClicked: root.connectSelectedShares([])
            }
          }
        }
      }
      }
    }
  }
}
