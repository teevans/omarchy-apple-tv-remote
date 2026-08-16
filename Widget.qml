import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.teevans.apple-tv-remote"

  property bool popupOpen: false
  readonly property bool opened: popupOpen
  property bool online: false
  property bool sessionReady: false
  property bool reconnecting: false
  property bool scanning: false
  property string statusText: "READY"
  property string processOutput: ""
  property string processError: ""
  property string viewMode: "remote"
  property string activeDeviceName: deviceName
  property string activeIdentifier: ""
  property string activeHost: host
  property string pairingName: ""
  property string pairingIdentifier: ""
  property var devices: []
  property var actionQueue: []
  property int selectedDeviceIndex: 0

  readonly property string deviceName: String(setting("deviceName", "Apple TV"))
  readonly property string host: String(setting("host", "Apple-TV.local"))
  readonly property string remotePath: decodeURIComponent(
    String(Qt.resolvedUrl("apple-tv-remote")).replace(/^file:\/\//, "")
  )
  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color dim: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.58)
  readonly property color accent: bar ? bar.urgent : Color.accent
  readonly property string fontFamily: bar ? bar.fontFamily : "JetBrainsMono Nerd Font"

  function close() {
    if (viewMode === "pin") sendRequest({ "op": "pair-cancel" })
    popupOpen = false
    viewMode = "remote"
    actionQueue = []
  }

  function open() {
    popupOpen = true
  }

  function sendAction(action) {
    if (!action) return
    if (sessionProcess.running && sessionReady) {
      statusText = action.toUpperCase().replace("-", " ")
      sessionProcess.write(action + "\n")
      return
    }
    if (actionQueue.length < 64) actionQueue = actionQueue.concat([action])
  }

  function sendRequest(request) {
    if (!sessionProcess.running) return false
    sessionProcess.write(JSON.stringify(request) + "\n")
    return true
  }

  function flushQueuedActions() {
    if (!sessionProcess.running || !sessionReady || actionQueue.length === 0) return

    var pending = actionQueue
    actionQueue = []
    for (var index = 0; index < pending.length; index++) {
      sessionProcess.write(pending[index] + "\n")
    }
  }

  function updateActiveDevice(message) {
    activeDeviceName = String(message.name || activeDeviceName)
    activeIdentifier = String(message.identifier || activeIdentifier)
    activeHost = String(message.host || activeHost)
  }

  function openDevices() {
    viewMode = "devices"
    processError = ""
    scanDevices()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function scanDevices() {
    processError = ""
    if (sendRequest({ "op": "discover" })) {
      scanning = true
      statusText = "SCANNING"
    } else {
      scanning = false
      statusText = "OFFLINE"
      processError = "Remote session is not running"
    }
  }

  function backToRemote() {
    if (viewMode === "pin") sendRequest({ "op": "pair-cancel" })
    viewMode = "remote"
    processError = ""
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function startPairing(identifier, name) {
    pairingIdentifier = String(identifier || "")
    pairingName = String(name || "Apple TV")
    processError = ""
    statusText = "STARTING PAIR"
    sendRequest({ "op": "pair-start", "identifier": pairingIdentifier })
  }

  function finishPairing(pin) {
    if (String(pin).length !== 4) {
      processError = "Enter all four digits"
      return
    }
    processError = ""
    statusText = "PAIRING"
    sendRequest({ "op": "pair-finish", "pin": String(pin) })
  }

  function cancelPairing() {
    sendRequest({ "op": "pair-cancel" })
    viewMode = "devices"
    processError = ""
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function activateSelectedDevice() {
    if (selectedDeviceIndex < 0 || selectedDeviceIndex >= devices.length) return
    var device = devices[selectedDeviceIndex]
    if (device.paired) {
      statusText = "CONNECTING"
      sendRequest({ "op": "switch", "identifier": String(device.identifier) })
    } else {
      startPairing(device.identifier, device.name)
    }
  }

  function moveDeviceCursor(dy) {
    if (devices.length === 0 || dy === 0) return
    selectedDeviceIndex = Math.max(0, Math.min(devices.length - 1, selectedDeviceIndex + dy))
  }

  function handleSessionLine(line) {
    var message
    try {
      message = JSON.parse(String(line || ""))
    } catch (error) {
      return
    }

    if (message.event === "ready") {
      sessionReady = true
      reconnecting = false
      online = true
      updateActiveDevice(message)
      statusText = String(message.status || "").indexOf(".On") >= 0 ? "ONLINE · AWAKE" : "ONLINE · ASLEEP"
      flushQueuedActions()
      return
    }

    if (message.event === "restarting") {
      sessionReady = false
      reconnecting = true
      online = false
      statusText = "RECONNECTING"
      actionQueue = [String(message.action || "")].concat(actionQueue)
      return
    }

    if (message.event === "devices") {
      scanning = false
      devices = message.devices || []
      selectedDeviceIndex = 0
      for (var index = 0; index < devices.length; index++) {
        if (String(devices[index].identifier) === activeIdentifier) {
          selectedDeviceIndex = index
          break
        }
      }
      statusText = String(devices.length) + " FOUND"
      return
    }

    if (message.event === "pairing-pin") {
      pairingIdentifier = String(message.identifier || pairingIdentifier)
      pairingName = String(message.name || pairingName)
      viewMode = "pin"
      statusText = "PIN REQUIRED"
      pinInput.text = ""
      Qt.callLater(function() { pinInput.forceActiveFocus() })
      return
    }

    if (message.event === "pairing-cancelled") {
      viewMode = "devices"
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
      return
    }

    if (message.event === "switched" || message.event === "paired") {
      updateActiveDevice(message)
      sessionReady = true
      online = true
      viewMode = "remote"
      statusText = message.event === "paired" ? "PAIRED" : "ONLINE"
      processError = ""
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
      return
    }

    if (message.event === "error") {
      scanning = false
      online = Boolean(message.connected)
      processError = String(message.message || "")
      statusText = online ? String(message.action || "").toUpperCase() + " FAILED" : "OFFLINE"
      if (message.action === "pair-finish") {
        viewMode = "devices"
        Qt.callLater(function() { keyCatcher.forceActiveFocus() })
      }
      return
    }

    if (message.event !== "result") return

    online = true
    processOutput = String(message.result || "")
    if (message.action === "status") {
      statusText = processOutput.indexOf(".On") >= 0 ? "ONLINE · AWAKE" : "ONLINE · ASLEEP"
    } else {
      statusText = String(message.action || "").toUpperCase().replace("-", " ")
    }
  }

  function goBack() {
    if (viewMode === "remote") sendAction("back")
    else if (viewMode === "devices") backToRemote()
  }

  function handleTextKey(text) {
    var key = String(text || "").toLowerCase()
    if (key === "\b") {
      goBack()
      return
    }
    if (viewMode === "devices") {
      if (key === "r") scanDevices()
      else if (key === "b") backToRemote()
      else if (key === "q") close()
      return
    }
    if (viewMode !== "remote") return

    if (key === "w") sendAction("up")
    else if (key === "a") sendAction("left")
    else if (key === "s") sendAction("down")
    else if (key === "d") sendAction("right")
    else if (key === "e") openDevices()
    else if (key === "g") sendAction("home")
    else if (key === "t") sendAction("tv")
    else if (key === "p") sendAction("play-pause")
    else if (key === "o") sendAction("wake")
    else if (key === "z") sendAction("sleep")
    else if (key === "+" || key === "=") sendAction("volume-up")
    else if (key === "-" || key === "_") sendAction("volume-down")
    else if (key === "q") close()
  }

  onPopupOpenChanged: {
    if (!popupOpen) return
    sendAction("status")
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Shortcut {
    sequence: "Backspace"
    enabled: root.popupOpen && !pinInput.activeFocus
    onActivated: root.goBack()
  }

  Process {
    id: sessionProcess
    command: [
      root.remotePath,
      "--host",
      root.host,
      "--name",
      root.deviceName,
      "session",
    ]
    stdinEnabled: true
    running: true

    stdout: SplitParser {
      onRead: function(line) { root.handleSessionLine(line) }
    }

    stderr: SplitParser {
      onRead: function(line) { root.processError = String(line || "").trim() }
    }

    onExited: function() {
      root.sessionReady = false
      root.online = false
      root.scanning = false
      root.statusText = root.reconnecting ? "RECONNECTING" : "OFFLINE"
      sessionRestart.restart()
    }
  }

  Timer {
    id: sessionRestart
    interval: 1000
    repeat: false
    onTriggered: {
      if (!sessionProcess.running) sessionProcess.running = true
    }
  }

  component RemoteKey: Button {
    property string action: ""
    property real keyWidth: 52
    property real keyHeight: 46

    width: keyWidth
    height: keyHeight
    foreground: root.foreground
    accent: root.accent
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    iconSize: Style.font.iconLarge
    bordered: true
    onClicked: root.sendAction(action)
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰟴"
    active: root.popupOpen
    tooltipText: root.activeDeviceName + " Apple TV"
    onPressed: root.popupOpen = !root.popupOpen
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.popupOpen
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(332))
    contentHeight: panel.fittedContentHeight(contentColumn.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: pinInput.activeFocus

      onMoveRequested: function(dx, dy) {
        if (root.viewMode === "devices") {
          root.moveDeviceCursor(dy)
        } else if (root.viewMode === "remote") {
          if (dx < 0) root.sendAction("left")
          else if (dx > 0) root.sendAction("right")
          else if (dy < 0) root.sendAction("up")
          else if (dy > 0) root.sendAction("down")
        }
      }
      onActivateRequested: {
        if (root.viewMode === "devices") root.activateSelectedDevice()
        else if (root.viewMode === "remote") root.sendAction("select")
      }
      onCloseRequested: {
        if (root.viewMode === "remote") root.close()
        else root.backToRemote()
      }
      onTextKey: function(text) { root.handleTextKey(text) }

      Column {
        id: contentColumn
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        Item {
          width: parent.width
          height: Math.max(titleBlock.implicitHeight, connectionLabel.implicitHeight)

          Row {
            id: titleBlock
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(9)

            Text {
              text: ""
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
            }

            Column {
              spacing: Style.space(1)

              Text {
                text: root.activeDeviceName.toUpperCase()
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.bold: true
              }

              Text {
                text: root.viewMode === "remote" ? "APPLE TV REMOTE"
                  : root.viewMode === "devices" ? "APPLE TV DEVICES"
                  : "PAIR APPLE TV"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }

          Text {
            id: connectionLabel
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: (root.online ? "● " : "○ ") + root.statusText
            color: root.online ? root.foreground : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
          }
        }

        PanelSeparator {
          width: parent.width
          foreground: root.foreground
        }

        Column {
          id: remoteView
          visible: root.viewMode === "remote"
          width: parent.width
          spacing: Style.space(12)

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(7)

            RemoteKey {
              action: "back"
              iconText: "󰁍"
              text: "BACK"
              keyWidth: 92
            }

            RemoteKey {
              action: "home"
              iconText: "󰋜"
              text: "HOME"
              keyWidth: 92
            }

            RemoteKey {
              action: "tv"
              iconText: "󰟴"
              text: "TV"
              keyWidth: 92
            }
          }

          Grid {
            anchors.horizontalCenter: parent.horizontalCenter
            columns: 3
            spacing: Style.space(7)

            Item { width: 56; height: 48 }
            RemoteKey { action: "up"; iconText: "󰜷"; keyWidth: 56; keyHeight: 48 }
            Item { width: 56; height: 48 }

            RemoteKey { action: "left"; iconText: "󰜱"; keyWidth: 56; keyHeight: 48 }
            RemoteKey { action: "select"; text: "OK"; keyWidth: 56; keyHeight: 48 }
            RemoteKey { action: "right"; iconText: "󰜴"; keyWidth: 56; keyHeight: 48 }

            Item { width: 56; height: 48 }
            RemoteKey { action: "down"; iconText: "󰜮"; keyWidth: 56; keyHeight: 48 }
            Item { width: 56; height: 48 }
          }

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(7)

            RemoteKey {
              action: "volume-down"
              iconText: "󰕿"
              text: "VOL−"
              keyWidth: 92
            }

            RemoteKey {
              action: "play-pause"
              iconText: "󰐎"
              keyWidth: 92
            }

            RemoteKey {
              action: "volume-up"
              iconText: "󰖀"
              text: "VOL+"
              keyWidth: 92
            }
          }

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(7)

            RemoteKey {
              action: "wake"
              iconText: "󰤄"
              text: "WAKE"
              keyWidth: 142
            }

            RemoteKey {
              action: "sleep"
              iconText: "󰒲"
              text: "SLEEP"
              keyWidth: 142
            }
          }

          Button {
            anchors.horizontalCenter: parent.horizontalCenter
            width: 291
            height: 38
            text: "DEVICES"
            iconText: "󰒋"
            foreground: root.foreground
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            bordered: true
            onClicked: root.openDevices()
          }

          PanelSeparator {
            width: parent.width
            foreground: root.foreground
          }

          Column {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(3)

            Repeater {
              model: [
                "[WASD] MOVE   [ENTER] OK",
                "[BKSP] BACK   [G] HOME   [T] TV",
                "[P] PLAY   [−/+] VOLUME",
                "[O] WAKE   [Z] SLEEP",
                "[E] DEVICES   [ESC] CLOSE",
              ]

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: modelData
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }
        }

        Column {
          id: devicesView
          visible: root.viewMode === "devices"
          width: parent.width
          spacing: Style.space(8)

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(7)

            Button {
              width: 142
              height: 38
              text: "BACK"
              iconText: "󰁍"
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              bordered: true
              onClicked: root.backToRemote()
            }

            Button {
              width: 142
              height: 38
              text: root.scanning ? "SCANNING" : "SCAN"
              iconText: "󰑓"
              iconSpinning: root.scanning
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              bordered: true
              onClicked: root.scanDevices()
            }
          }

          Text {
            visible: root.processError !== ""
            width: parent.width
            text: root.processError
            color: root.accent
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: !root.scanning && root.devices.length === 0 && root.processError === ""
            width: parent.width
            text: "NO APPLE TVS FOUND"
            color: root.dim
            horizontalAlignment: Text.AlignHCenter
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
          }

          Repeater {
            model: root.devices

            Button {
              required property int index
              required property var modelData

              width: devicesView.width
              height: 38
              text: String(modelData.name).toUpperCase()
                + (modelData.paired ? "  ·  PAIRED" : "  ·  PAIR")
                + (modelData.online ? "" : "  ·  OFFLINE")
              iconText: modelData.paired ? "󰌆" : "󰐕"
              tooltipText: String(modelData.address || "")
              selected: String(modelData.identifier) === root.activeIdentifier
              hasCursor: index === root.selectedDeviceIndex
              leftAlign: true
              foreground: modelData.online ? root.foreground : root.dim
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              bordered: true
              onHovered: function(isHovered) {
                if (isHovered) root.selectedDeviceIndex = index
              }
              onClicked: {
                root.selectedDeviceIndex = index
                root.activateSelectedDevice()
              }
            }
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "[J/K] SELECT   [ENTER] OPEN   [R] RESCAN   [ESC] BACK"
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }

        Column {
          id: pairingView
          visible: root.viewMode === "pin"
          width: parent.width
          spacing: Style.space(12)

          Text {
            width: parent.width
            text: "Enter the 4-digit code shown on\\n" + root.pairingName
            color: root.foreground
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          TextField {
            id: pinInput
            anchors.horizontalCenter: parent.horizontalCenter
            width: 180
            placeholderText: "0000"
            maximumLength: 4
            horizontalAlignment: TextInput.AlignHCenter
            inputMethodHints: Qt.ImhDigitsOnly
            validator: RegularExpressionValidator { regularExpression: /[0-9]{0,4}/ }
            foreground: root.foreground
            accent: root.accent
            onAccepted: root.finishPairing(text)
            Keys.onEscapePressed: function(event) {
              root.cancelPairing()
              event.accepted = true
            }
          }

          Text {
            visible: root.processError !== ""
            width: parent.width
            text: root.processError
            color: root.accent
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(7)

            Button {
              width: 142
              height: 38
              text: "CANCEL"
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              bordered: true
              onClicked: root.cancelPairing()
            }

            Button {
              width: 142
              height: 38
              text: "PAIR"
              iconText: "󰌆"
              enabled: pinInput.text.length === 4
              opacity: enabled ? 1 : 0.5
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              bordered: true
              onClicked: root.finishPairing(pinInput.text)
            }
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "[ENTER] PAIR   [ESC] CANCEL"
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }
      }
    }
  }
}
