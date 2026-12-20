import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Two shortcuts that share one small panel and one kind of Claude session:
//   ask      select part of the screen, get an answer, ask follow-ups
//   rewrite  rewrite the selected text and paste it back over the original
// Nothing runs until a shortcut is pressed, and closing the panel ends the
// session. Claude gets no tools, so text on the screen can't make it do things.
Item {
  id: root

  property var shell: null
  property var manifest: null

  property string mode: "ask"
  property bool opened: false
  property bool reading: false
  property bool busy: false
  property bool slow: false
  property bool justCopied: false
  property string error: ""

  // Ask: the area chosen and the conversation, as [{ question, answer }].
  property var area: ({ x: 0, y: 0, width: 0, height: 0 })
  property var turns: []

  // Rewrite: the original, and Claude's current version.
  property var selection: ({ address: "", terminal: false, text: "" })
  property string version: ""
  property string style: ""
  property bool ready: false

  property var session: null
  property bool sessionUsed: false

  // Back to the lightest model every time a shortcut is pressed.
  property int modelIndex: 0
  readonly property var model: Model.MODELS[modelIndex]
  // There is something to be unhappy with, so offer the other models.
  readonly property bool canSwitch: mode === "ask" ? turns.length > 0 : instruction !== ""
  property string instruction: ""
  property string previous: ""
  readonly property string here: decodeURIComponent(String(Qt.resolvedUrl(".")).replace("file://", ""))
  readonly property color ink: Commons.Color.popups.text
  readonly property color dim: Util.alpha(ink, 0.6)

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ---- Claude ----

  Component {
    id: sessionComponent

    ClaudeSession {
      id: claude
      onLine: function(text) { if (root.session === claude) root.receive(text) }
      onEnded: {
        if (root.session !== claude) return
        root.session = null
        if (root.busy) root.fail("")
      }
    }
  }

  // Started as soon as the shortcut is pressed, so that Claude is ready by the
  // time there is something to send. An unused session costs nothing.
  function startSession() {
    endSession()
    sessionUsed = false
    session = sessionComponent.createObject(root, {
      modelId: model.id,
      prompt: mode === "ask" ? Model.ASK_PROMPT : Model.REWRITE_PROMPT
    })
    session.running = true
  }

  function endSession() {
    var old = session
    session = null
    busy = false
    slow = false
    if (old) old.running = false
  }

  function send(message) {
    error = ""
    busy = true
    slow = false
    session.send(message)
    sessionUsed = true
  }

  function receive(line) {
    var event = Model.parseEvent(line)
    if (event.kind === "text") {
      slow = false
      slowTimer.stop()
      show(event.text, false)
    } else if (event.kind === "done") {
      show(event.text, true)
      busy = false
      slow = false
      ready = mode === "rewrite" && version.trim() !== ""
    } else if (event.kind === "error") {
      fail(event.text)
    }
  }

  function show(text, whole) {
    if (mode === "rewrite") {
      version = whole ? text : (version + text).slice(0, Model.MAX_ANSWER)
      return
    }
    var next = turns.slice()
    var last = next[next.length - 1]
    if (!last) return
    next[next.length - 1] = { question: last.question, answer: whole ? text.trim() : (last.answer + text).slice(0, Model.MAX_ANSWER) }
    turns = next
  }

  // The session is over after an error. The next question starts a new one.
  function fail(message) {
    endSession()
    error = message || strings.t("error.stopped")
  }

  Timer {
    id: slowTimer
    interval: 12000
    running: root.busy
    onTriggered: root.slow = true
  }

  // ---- Ask ----

  function startAsk() {
    if (reading) return
    close()
    mode = "ask"
    modelIndex = 0
    turns = []
    error = ""
    reading = true
    startSession()
    capture.running = true
  }

  Process {
    id: capture
    property string image: ""
    property string mime: ""
    command: [root.here + "bin/capture.sh"]
    stdout: StdioCollector { id: captureOut; waitForEnd: true }
    onExited: function(code) {
      root.reading = false
      var shot = code === 0 ? Model.parseCapture(captureOut.text) : null
      if (!shot) {
        root.endSession()
        if (code !== 1) root.notify("error.capture", "")
        return
      }
      root.area = { x: shot.x, y: shot.y, width: shot.width, height: shot.height }
      image = shot.image
      mime = shot.mime
      root.opened = true
      root.ask(strings.t("ask.first"))
    }
  }

  function ask(question) {
    question = question.trim()
    if (busy || !question) return false
    if (!session) startSession()
    var message = sessionUsed ? Model.askMessage(question)
      : Model.askMessage(question, capture.mime, capture.image, turns)
    turns = turns.concat([{ question: question, answer: "" }])
    send(message)
    return true
  }

  // Hands over to another model, which knows what was said so far. It takes the
  // words typed, or the last request again if there are none, and stays until
  // the panel closes or another is picked.
  function switchTo(index, words) {
    if (!canSwitch || !Model.MODELS[index]) return false
    words = words.trim()
    endSession()
    modelIndex = index
    if (mode === "ask") {
      if (!words && turns.length > 0) {
        words = turns[turns.length - 1].question
        turns = turns.slice(0, -1)
      }
      return ask(words)
    }
    if (words) return rewrite(words, "")
    return run(instruction, style, previous)
  }

  // ---- Rewrite ----

  function startRewrite() {
    if (reading) return
    // With the panel open there is no window selection to read.
    if (opened) { close(); return }
    mode = "rewrite"
    modelIndex = 0
    version = ""
    style = ""
    ready = false
    instruction = ""
    error = ""
    reading = true
    startSession()
    selectionProc.running = true
  }

  Process {
    id: selectionProc
    command: [root.here + "bin/selection.sh"]
    stdout: StdioCollector { id: selectionOut; waitForEnd: true }
    onExited: {
      root.reading = false
      var found = Model.parseSelection(selectionOut.text)
      if (!found.text.trim()) {
        root.endSession()
        root.notify("error.empty", strings.t("error.emptyBody"))
      } else if (found.text.length > Model.MAX_TEXT) {
        root.endSession()
        root.notify("error.long", strings.t("error.longBody").arg(Commons.I18n.formatNumber(Model.MAX_TEXT)))
      } else {
        root.selection = found
        root.opened = true
      }
    }
  }

  // A style starts from the original; typed words change the version on screen.
  function rewrite(words, styleId) {
    if (busy || !words.trim()) return false
    return run(words.trim(), styleId, styleId ? "" : (ready ? version : ""))
  }

  function run(words, styleId, from) {
    if (!session) startSession()
    var message = Model.rewriteMessage(words, selection.text, !sessionUsed, from)
    instruction = words
    style = styleId
    previous = from
    version = ""
    ready = false
    send(message)
    return true
  }

  function pickStyle(index) {
    var choice = Model.STYLES[index]
    return choice ? rewrite(choice.ask, choice.id) : false
  }

  function replace() {
    if (!ready) return
    var text = Model.framed(selection.text, version)
    if (selection.terminal) {
      // Pasting in a terminal would add to the prompt, or run something.
      copy(text)
      close()
      notify("copied", "")
      return
    }
    paster.text = text
    paster.command = [here + "bin/replace.sh", selection.address]
    close()
    paster.running = true
  }

  Process {
    id: paster
    property string text: ""
    stdinEnabled: true
    onStarted: {
      write(text)
      text = ""
      stdinEnabled = false
    }
    onExited: function(code) {
      stdinEnabled = true
      if (code !== 0) root.notify("error.paste", strings.t("error.pasteBody"))
    }
  }

  // ---- Guide ----

  Guide { id: guide; here: root.here }

  // From the answer panel the guide carries on with the same conversation.
  function startGuide() {
    if (reading) return
    var said = mode === "ask" && opened ? turns : []
    close()
    guide.summon(said)
  }

  // ---- Shared ----

  function close() {
    opened = false
    endSession()
    capture.image = ""
    turns = []
    version = ""
    justCopied = false
  }

  function copy(text) {
    if (!text) return
    Quickshell.clipboardText = text
    justCopied = true
    copiedTimer.restart()
  }

  function copyLatest() {
    if (mode === "rewrite") copy(ready ? Model.framed(selection.text, version) : "")
    else if (turns.length > 0) copy(turns[turns.length - 1].answer)
  }

  Timer { id: copiedTimer; interval: 1500; onTriggered: root.justCopied = false }

  function notify(titleKey, body) {
    Quickshell.execDetached(["omarchy-notification-send", "-g", "\u{F06A9}", strings.t(titleKey), body])
  }

  IpcHandler {
    target: "animesh.assist"
    function ask(): void { root.startAsk() }
    function rewrite(): void { root.startRewrite() }
    function close(): void { root.close() }
    function guide(): void { root.startGuide() }
    function endGuide(): void { guide.end() }
    function next(): void { guide.next() }
    function step(): void { guide.shortcut = true; guide.act(true) }
    function all(): void { guide.shortcut = true; guide.toggleAuto() }
  }

  // ---- Panel ----

  component Label: Text {
    textFormat: Text.PlainText
    color: root.ink
    font.family: Style.font.family
    font.pixelSize: Style.font.body
    wrapMode: Text.Wrap
  }

  OverlayWindow {
    id: overlay
    shown: root.opened
    WlrLayershell.namespace: "omarchy-assist"

    onShownChanged: if (shown) { input.text = ""; Qt.callLater(function() { input.forceActiveFocus() }) }

    MouseArea { anchors.fill: parent; onClicked: root.close() }

    BorderSurface {
      id: card

      readonly property bool asking: root.mode === "ask"
      readonly property real edge: Style.gapsOut * 2
      readonly property real topEdge: Style.space(40)
      readonly property real areaLeft: root.area.x - (overlay.screen ? overlay.screen.x : 0)
      readonly property real areaTop: root.area.y - (overlay.screen ? overlay.screen.y : 0)
      readonly property real roomLeft: areaLeft
      readonly property real roomRight: overlay.width - areaLeft - root.area.width

      // Beside the selected area, on the side with more room, so that the
      // answer doesn't cover what it is about.
      x: {
        if (!asking) return Math.round((overlay.width - width) / 2)
        var beside = roomRight >= roomLeft ? areaLeft + root.area.width + edge : areaLeft - width - edge
        return Math.round(Util.clamp(beside, edge, Math.max(edge, overlay.width - width - edge)))
      }
      y: {
        var bottom = Math.max(topEdge, overlay.height - height - edge)
        return Math.round(Util.clamp(asking ? areaTop : overlay.height * 0.22, topEdge, bottom))
      }
      width: Math.min(Style.space(asking ? 420 : 500), overlay.width - edge * 2)
      height: Math.min(column.implicitHeight + contentTopInset + contentBottomInset, maxHeight)
      readonly property real maxHeight: overlay.height - topEdge - edge
      // What is left for the scrolling text once everything else is placed.
      readonly property real textRoom: Math.max(Style.space(60),
        maxHeight - contentTopInset - contentBottomInset - column.spacing * 7 - title.height
        - (originalText.visible ? originalText.height : 0) - (note.visible ? note.height : 0)
        - (styles.visible ? styles.height : 0) - (models.visible ? models.height : 0) - input.height - keys.height)

      radius: Style.cornerRadius
      color: Commons.Color.popups.background
      borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
      padding: Style.spacing.panelPadding

      MouseArea { anchors.fill: parent }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.topMargin: card.contentTopInset
        anchors.leftMargin: card.contentLeftInset
        anchors.rightMargin: card.contentRightInset
        spacing: Style.spacing.panelGap

        Item {
          width: parent.width
          height: title.implicitHeight
          Label {
            id: title
            text: strings.t(card.asking ? "ask.title" : "rewrite.title")
            color: Commons.Color.accent
            font.pixelSize: Style.font.caption
            font.bold: true
          }
          Label {
            anchors.right: parent.right
            text: root.justCopied ? strings.t("copied")
              : (root.busy ? strings.t("thinking").arg(root.model.name) : root.model.name)
            color: root.dim
            font.pixelSize: Style.font.caption
          }
        }

        Label {
          id: originalText
          visible: !card.asking
          width: parent.width
          text: root.selection.text.trim()
          color: root.version ? root.dim : root.ink
          maximumLineCount: root.version ? 3 : 8
          elide: Text.ElideRight
        }

        Flickable {
          id: scroller
          width: parent.width
          height: visible ? Math.min(contentHeight, card.textRoom) : 0
          visible: card.asking ? root.turns.length > 0 : root.version !== ""
          contentHeight: card.asking ? talk.implicitHeight : versionText.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          function by(distance) {
            contentY = Util.clamp(contentY + distance, 0, Math.max(0, contentHeight - height))
          }
          // Keep the newest question at the top, so a long answer is read from
          // its first line.
          function toNewest() {
            if (!card.asking) return
            var newest = talkTurns.itemAt(talkTurns.count - 1)
            if (newest) contentY = Util.clamp(newest.y, 0, Math.max(0, contentHeight - height))
          }

          Column {
            id: talk
            visible: card.asking
            width: parent.width
            spacing: Style.spacing.panelGap

            Repeater {
              id: talkTurns
              model: card.asking ? root.turns.length : 0
              onCountChanged: Qt.callLater(scroller.toNewest)

              Column {
                id: turn
                required property int index
                readonly property var entry: root.turns[index] || { question: "", answer: "" }
                width: talk.width
                spacing: Style.spacing.sm

                Label {
                  // The first question is always the same, so it isn't shown.
                  visible: turn.index > 0
                  width: parent.width
                  text: turn.entry.question
                  color: root.dim
                }
                TextEdit {
                  width: parent.width
                  visible: text !== ""
                  text: turn.entry.answer
                  textFormat: TextEdit.PlainText
                  readOnly: true
                  selectByMouse: true
                  activeFocusOnPress: false
                  persistentSelection: true
                  wrapMode: TextEdit.Wrap
                  color: root.ink
                  selectionColor: Style.selectionFillFor(root.ink, Commons.Color.accent)
                  selectedTextColor: root.ink
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                  onTextChanged: if (turn.index === root.turns.length - 1 && root.busy) Qt.callLater(scroller.toNewest)
                }
              }
            }
          }

          Label {
            id: versionText
            visible: !card.asking
            width: parent.width
            text: root.version.trim()
          }
        }

        Label {
          id: note
          visible: root.slow || root.error !== ""
          width: parent.width
          text: root.error || strings.t("slow")
          color: root.error ? Commons.Color.urgent : root.dim
          maximumLineCount: 6
          elide: Text.ElideRight
        }

        Flow {
          id: styles
          visible: !card.asking
          width: parent.width
          spacing: Style.spacing.md
          Repeater {
            model: Model.STYLES
            Button {
              required property int index
              required property var modelData
              text: (index + 1) + " " + strings.t("style." + modelData.id)
              bordered: true
              horizontalPadding: Style.spacing.lg
              selected: root.style === modelData.id
              foreground: root.ink
              fontSize: Style.font.bodySmall
              onClicked: { root.pickStyle(index); input.forceActiveFocus() }
            }
          }
        }

        TextField {
          id: input
          width: parent.width
          foreground: root.ink
          maximumLength: 2000
          placeholderText: strings.t(card.asking ? "ask.input" : (root.ready ? "rewrite.refine" : "rewrite.input"))

          function switchTo(index) { if (root.switchTo(index, text)) text = "" }

          Keys.onPressed: function(event) {
            var ctrl = event.modifiers & Qt.ControlModifier
            var digit = event.key - Qt.Key_1
            if (event.key === Qt.Key_Escape) root.close()
            else if (ctrl && card.asking && event.key === Qt.Key_G) root.startGuide()
            else if (ctrl && digit >= 0 && digit < Model.MODELS.length) input.switchTo(digit)
            else if (ctrl && event.key === Qt.Key_C && input.selectedText === "") root.copyLatest()
            else if (event.key === Qt.Key_Up) scroller.by(-Style.space(40))
            else if (event.key === Qt.Key_Down) scroller.by(Style.space(40))
            else if (event.key === Qt.Key_PageUp) scroller.by(-scroller.height * 0.9)
            else if (event.key === Qt.Key_PageDown) scroller.by(scroller.height * 0.9)
            else if (!card.asking && input.text === "" && !ctrl && digit >= 0 && digit < Model.STYLES.length) root.pickStyle(digit)
            else return
            event.accepted = true
          }
          onAccepted: {
            if (card.asking) { if (root.ask(text)) text = "" }
            else if (text.trim()) { if (root.rewrite(text, "")) text = "" }
            else if (root.ready) root.replace()
            else root.pickStyle(0)
          }
        }

        Flow {
          id: models
          visible: root.canSwitch
          width: parent.width
          spacing: Style.spacing.md
          Label {
            height: Math.max(implicitHeight, modelButtons.count > 0 && modelButtons.itemAt(0) ? modelButtons.itemAt(0).height : 0)
            verticalAlignment: Text.AlignVCenter
            text: strings.t("models")
            color: root.dim
            font.pixelSize: Style.font.caption
          }
          Repeater {
            id: modelButtons
            model: Model.MODELS
            Button {
              required property int index
              required property var modelData
              text: (index + 1) + " " + modelData.name
              bordered: true
              horizontalPadding: Style.spacing.lg
              selected: root.modelIndex === index
              foreground: root.ink
              fontSize: Style.font.caption
              onClicked: { input.switchTo(index); input.forceActiveFocus() }
            }
          }
        }

        Label {
          id: keys
          width: parent.width
          text: strings.t(card.asking ? "ask.keys"
            : (!root.ready ? "rewrite.keys" : (root.selection.terminal ? "rewrite.keysTerminal" : "rewrite.keysReady")))
          color: root.dim
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
