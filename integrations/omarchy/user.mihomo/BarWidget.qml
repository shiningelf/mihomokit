import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "user.mihomo"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property bool popupOpen: false
  property string node: "Mihomo"
  property string currentNode: ""
  property string mode: "unknown"
  property bool tunEnabled: false
  property string delay: ""
  property var nodeGroups: []
  property string expandedProviderName: ""
  property bool providerExpansionTouched: false
  property bool online: false
  property string pendingNode: ""
  property string feedback: ""

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function safeText(value) {
    return String(value || "").trim().replace(/&/g, "＆").replace(/</g, "‹").replace(/>/g, "›")
  }

  function refresh() {
    if (!statusProcess.running) statusProcess.running = true
  }

  function refreshNodes() {
    if (!nodesProcess.running) nodesProcess.running = true
  }

  function parseStatus(raw) {
    try {
      var data = JSON.parse(String(raw || ""))
      currentNode = String(data.node || "")
      node = safeText(currentNode).slice(0, 80)
      mode = String(data.mode || "unknown").slice(0, 16)
      tunEnabled = data.tun === true
      delay = data.delay === null ? "" : String(Number(data.delay))
      online = true
    } catch (error) {
      online = false
      node = strings.t("status.offline")
      delay = ""
    }
  }

  function parseNodes(raw) {
    try {
      var values = JSON.parse(String(raw || ""))
      var groups = []
      if (Array.isArray(values)) {
        groups = [{key: "other", nodes: values}]
      } else if (values && Array.isArray(values.providers)) {
        values.providers.slice(0, 20).forEach(function(provider) {
          if (!provider || typeof provider.name !== "string" || !Array.isArray(provider.nodes)) return
          var providerNodes = provider.nodes.filter(function(name) { return typeof name === "string" && name.length > 0 }).slice(0, 100)
          if (providerNodes.length) groups.push({key: "provider:" + provider.name, name: provider.name.slice(0, 120), nodes: providerNodes})
        })
        if (Array.isArray(values.other) && values.other.length) {
          groups.push({key: "other", nodes: values.other.filter(function(name) { return typeof name === "string" && name.length > 0 }).slice(0, 100)})
        }
      } else {
        throw new Error("Invalid provider list")
      }
      nodeGroups = groups
      if (!providerExpansionTouched) expandCurrentProvider()
    } catch (error) {
      nodeGroups = []
    }
  }

  function expandCurrentProvider() {
    for (var i = 0; i < nodeGroups.length; i++) {
      if (nodeGroups[i].nodes.indexOf(currentNode) !== -1) {
        expandedProviderName = nodeGroups[i].key
        return
      }
    }
    expandedProviderName = ""
  }

  function toggleProvider(name) {
    providerExpansionTouched = true
    expandedProviderName = expandedProviderName === name ? "" : name
  }

  function runControl(args) {
    controlProcess.command = ["mihomoctl"].concat(args)
    controlProcess.running = true
  }

  function selectNode(name) {
    pendingNode = name
    feedback = strings.t("controls.switching").arg(safeText(name).slice(0, 80))
    feedbackTimer.stop()
    switchProcess.command = ["mihomoctl", "switch", name]
    switchProcess.running = true
  }

  function close() { popupOpen = false }

  Component.onCompleted: refresh()

  Timer {
    interval: 5000
    running: true
    repeat: true
    onTriggered: root.refresh()
  }

  Process {
    id: statusProcess
    command: ["mihomoctl", "status-json"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.parseStatus(text) }
    onExited: function(exitCode) { if (exitCode !== 0) root.online = false }
  }

  Process {
    id: nodesProcess
    command: ["mihomoctl", "provider-nodes-json"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.parseNodes(text) }
  }

  Process {
    id: controlProcess
    command: ["true"]
    onExited: function(exitCode) { root.refresh(); if (root.popupOpen) root.refreshNodes() }
  }

  Process {
    id: switchProcess
    command: ["true"]
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.feedback = strings.t("controls.selected").arg(root.safeText(root.pendingNode).slice(0, 80))
        root.refresh()
      } else {
        root.feedback = strings.t("controls.switchFailed").arg(root.safeText(root.pendingNode).slice(0, 80))
      }
      feedbackTimer.restart()
    }
  }

  Timer {
    id: feedbackTimer
    interval: 2800
    onTriggered: {
      root.feedback = ""
      root.pendingNode = ""
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.online
      ? "󰓅 " + root.node + " · " + root.mode + " · TUN " + (root.tunEnabled ? "on" : "off")
      : "󰓅 Mihomo"
    active: false
    tooltipText: root.online
      ? root.node + " · " + root.mode + " · TUN " + (root.tunEnabled ? "on" : "off")
      : strings.t("status.offline")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) Quickshell.execDetached(["mihomoctl", "dashboard"])
      else {
        root.popupOpen = !root.popupOpen
        if (root.popupOpen) {
          root.providerExpansionTouched = false
          root.refresh()
          root.refreshNodes()
        }
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: fittedContentWidth(Style.space(340))
    contentHeight: fittedContentHeight(content.implicitHeight, Style.space(480))

    Column {
      id: content
      width: parent.width
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        text: root.online ? root.node : strings.t("status.offline")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.subtitle
        font.bold: true
        width: parent.width
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        text: strings.t("status.summary").arg(root.mode).arg(root.tunEnabled ? strings.t("status.on") : strings.t("status.off"))
          + (root.delay.length ? " · " + root.delay + " ms" : "")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }

      Text {
        textFormat: Text.PlainText
        text: strings.t("controls.mode")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        font.bold: true
      }

      Row {
        spacing: Style.space(6)
        Repeater {
          model: ["rule", "global", "direct"]
          delegate: Rectangle {
            required property string modelData
            width: modeLabel.implicitWidth + Style.space(20)
            height: Style.space(32)
            radius: Style.cornerRadius
            color: root.mode === modelData ? Commons.Color.accent : Commons.Color.popups.background
            border.color: Commons.Color.popups.border
            Text {
              id: modeLabel
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: modelData
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.body
            }
            MouseArea {
              anchors.fill: parent
              onClicked: root.runControl(["mode", modelData])
            }
          }
        }
      }

      Rectangle {
        width: parent.width
        height: Style.space(34)
        radius: Style.cornerRadius
        color: Commons.Color.popups.background
        border.color: Commons.Color.popups.border
        Text {
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: strings.t("controls.tun").arg(root.tunEnabled ? strings.t("status.on") : strings.t("status.off"))
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        MouseArea {
          anchors.fill: parent
          onClicked: root.runControl(["tun", root.tunEnabled ? "off" : "on"])
        }
      }

      Text {
        textFormat: Text.PlainText
        text: strings.t("controls.nodes")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        font.bold: true
      }

      Flickable {
        width: parent.width
        height: Math.min(Style.space(210), nodeColumn.implicitHeight)
        clip: true
        contentHeight: nodeColumn.implicitHeight
        Column {
          id: nodeColumn
          width: parent.width
          spacing: Style.space(3)
          Repeater {
            model: root.nodeGroups
            delegate: Column {
              required property var modelData
              width: nodeColumn.width
              spacing: Style.space(2)

              Rectangle {
                width: parent.width
                height: Style.space(34)
                radius: Style.cornerRadius
                color: root.expandedProviderName === modelData.key
                  ? Style.hoverFillFor(root.bar.foreground, Commons.Color.accent)
                  : Commons.Color.popups.background
                border.color: Commons.Color.popups.border
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(10)
                  anchors.verticalCenter: parent.verticalCenter
                  width: parent.width - Style.space(112)
                  textFormat: Text.PlainText
                  text: modelData.key === "other" ? strings.t("controls.otherNodes") : root.safeText(modelData.name)
                  color: Commons.Color.popups.text
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                  font.bold: true
                  elide: Text.ElideRight
                }
                Text {
                  anchors.right: parent.right
                  anchors.rightMargin: Style.space(10)
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText
                  text: (modelData.nodes.indexOf(root.currentNode) !== -1 ? strings.t("controls.currentProvider") + " · " : "")
                    + strings.t("controls.providerNodeCount").arg(modelData.nodes.length)
                    + " · " + (root.expandedProviderName === modelData.key ? "▾" : "▸")
                  color: Commons.Color.popups.text
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
                MouseArea {
                  anchors.fill: parent
                  onClicked: root.toggleProvider(modelData.key)
                }
              }

              Repeater {
                model: root.expandedProviderName === modelData.key ? modelData.nodes : []
                delegate: Rectangle {
                  required property string modelData
                  width: nodeColumn.width
                  height: Style.space(30)
                  radius: Style.cornerRadius
                  color: modelData === root.currentNode
                    ? Style.selectedFillFor(root.bar.foreground, Commons.Color.accent)
                    : (modelData === root.pendingNode ? Style.hoverFillFor(root.bar.foreground, Commons.Color.accent) : "transparent")
                  border.width: modelData === root.currentNode ? Style.space(1) : 0
                  border.color: Commons.Color.accent
                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: Style.space(16)
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width - Style.space(36)
                    textFormat: Text.PlainText
                    text: root.safeText(modelData).slice(0, 100)
                    color: modelData === root.currentNode
                      ? Style.selectedStateColor(root.bar.foreground, Commons.Color.accent)
                      : Commons.Color.popups.text
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: modelData === root.currentNode
                    elide: Text.ElideRight
                  }
                  Text {
                    anchors.right: parent.right
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                    textFormat: Text.PlainText
                    text: modelData === root.currentNode
                      ? "✓ " + strings.t("controls.current")
                      : (modelData === root.pendingNode ? "… " + strings.t("controls.pending") : "")
                    color: modelData === root.currentNode ? Style.selectedStateColor(root.bar.foreground, Commons.Color.accent) : Commons.Color.accent
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                  MouseArea {
                    anchors.fill: parent
                    enabled: root.pendingNode === ""
                    onClicked: root.selectNode(modelData)
                  }
                }
              }
            }
          }
        }
      }

      Text {
        visible: root.feedback !== ""
        textFormat: Text.PlainText
        text: root.feedback
        color: Commons.Color.accent
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
        width: parent.width
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        text: strings.t("controls.runtimeNote")
        color: Commons.Color.popups.text
        opacity: 0.7
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        width: parent.width
        wrapMode: Text.WordWrap
      }
    }
  }
}
