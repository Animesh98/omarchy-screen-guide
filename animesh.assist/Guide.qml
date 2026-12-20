import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// The guide stays with the user through a task. It looks at the screen, points
// at the next thing to do, notices when it's done, and looks again. It can also
// do a step, or all of them, with the real pointer.
//
// It looks only when there is a reason to: the user said something, or the
// screen changed after a step. In between no process polls anything, and after
// five quiet minutes Claude is closed too; what was said is kept.
Item {
  id: root

  property string here: ""

  property bool active: false
  property bool typing: false
  // "ready", "looking", "thinking", "showing" or "acting"
  property string phase: "ready"
  property var step: null
  property string say: ""
  property string notice: ""
  property bool auto: false
  property bool approval: false
  // The kind of risk waiting for an OK, and the kinds already allowed in this
  // task, each for the window it was allowed in.
  property string risk: ""
  property var allowed: ({})
  property int count: 0
  property int modelIndex: 0

  property var screen: null
  readonly property var model: Model.MODELS[modelIndex]
  // see.sh makes the picture this size.
  readonly property var pictureSize: {
    var w = screen ? screen.width : 1280, h = screen ? screen.height : 720, scale = Math.min(1, 1280 / w)
    return { width: Math.round(w * scale), height: Math.round(h * scale) }
  }
  property var view: ({ address: "", terminal: false, name: "", windows: [] })
  property var said: []
  property string reply: ""
  property string words: ""
  property string expected: ""
  property int unattended: 0
  property int repeats: 0
  property int mended: 0
  // The last look was because the user said something.
  property bool answering: false
  // The target is hidden while the screen moves, as it may have moved too.
  property bool stale: false
  // Nothing of the guide may be in the picture Claude gets.
  property bool hidden: false

  property var session: null
  property int pictures: 0

  readonly property bool working: phase === "looking" || phase === "reading" || phase === "thinking" || phase === "acting"
  readonly property bool canAct: phase === "showing" && !!step && step.action !== "wait"
  readonly property var box: phase === "showing" && step && step.box && !stale ? step.box : null
  readonly property color ink: Commons.Color.popups.text
  readonly property color dim: Util.alpha(ink, 0.6)
  readonly property color accent: Commons.Color.accent

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ---- Starting, talking, ending ----

  // The shortcut: starts the guide, or brings the keyboard to it. While it is
  // doing things by itself, it also stops it.
  // ---- The record ----
  // Every session is written down, so that it can be looked back on later:
  // bin/record.sh keeps it small and deletes the oldest. A line per event.

  property string historyDir: ""
  property int shots: 0
  property string shotFile: ""
  property double startedAt: 0
  property double askedAt: 0
  property double actedAt: 0
  property var tally: ({})
  Process {
    id: recorder
    command: [root.here + "bin/record.sh"]
    stdinEnabled: true
    stdout: SplitParser { onRead: function(line) { root.historyDir = line === "off" ? "" : line } }
  }

  function note(kind, data) {
    if (!recorder.running) return
    data = data || {}
    data.kind = kind
    data.t = Date.now() - startedAt
    recorder.write(JSON.stringify(data) + "\n")
  }

  function count1(key, by) { var t = tally; t[key] = (t[key] || 0) + (by === undefined ? 1 : by); tally = t }

  function startRecord(carried) {
    if (recorder.running) return
    historyDir = ""
    shots = 0
    startedAt = Date.now()
    tally = { words: [], models: [Model.MODELS[modelIndex].name] }
    recorder.stdinEnabled = true
    recorder.running = true
    note("start", { at: new Date().toISOString(), model: Model.MODELS[modelIndex].name, carried: carried,
      screen: screen ? { name: screen.name, width: screen.width, height: screen.height } : null })
  }

  function endRecord(why) {
    if (!recorder.running) return
    var t = tally
    note("end", { why: why, at: new Date(startedAt).toISOString(), seconds: Math.round((Date.now() - startedAt) / 1000),
      asked: (t.words || []).slice(0, 12), steps: count, done: t.acts || 0, failed: t.failed || 0, approvals: t.approvals || 0,
      paused: t.pauses || 0, takeovers: t.takeovers || 0, models: t.models || [], looks: t.looks || 0,
      tokens: { input: t.input || 0, output: t.output || 0, cached: t.cached || 0, written: t.written || 0 },
      cost: Math.round((t.cost || 0) * 10000) / 10000, last: say.slice(0, 300) })
    recorder.stdinEnabled = false
  }

  function summon(conversation) {
    if (active) {
      if (auto) pause("")
      typing = !typing || phase === "acting"
      return
    }
    var monitor = Hyprland.focusedMonitor
    screen = Quickshell.screens.find(function(s) { return monitor && s.name === monitor.name }) || Quickshell.screens[0]
    said = []
    for (var i = 0; i < conversation.length; i++) {
      remember("User: " + conversation[i].question)
      remember("You: " + conversation[i].answer)
    }
    step = null; say = ""; notice = ""; count = 0; repeats = 0; unattended = 0; modelIndex = 0
    auto = false; approval = false; risk = ""; allowed = {}; stale = false; hidden = false; expected = ""
    phase = "ready"
    active = true
    typing = true
    startRecord(conversation.length)
    startSession()
  }

  function end() {
    endRecord("ended")
    active = false
    typing = false
    auto = false
    stopWork()
    endSession()
    said = []
    step = null
    view = { address: "", terminal: false, name: "" }
    phase = "ready"
  }

  function stopWork() {
    watcher.running = false
    viewer.running = false
    loading.running = false
    arrived = false
    actor.running = false
    hideTimer.stop()
    reader.running = false
    hidden = false
  }

  // Files and folders the user names are read and sent along, since Claude
  // can't open them. Only what they named, and nothing that looks private.
  property string readingWords: ""
  property string readingUser: ""
  Process {
    id: reader
    stdout: StdioCollector { id: readerOut; waitForEnd: true }
    onExited: function(code) {
      root.note("readDone", { code: code, bytes: readerOut.text.length })
      if (root.phase !== "reading") return
      root.look(root.readingWords + "\n\n" + (code === 0 ? "Files:\n" : "") + readerOut.text.slice(0, 64000), root.readingUser)
    }
  }
  function readFiles(path, words, userWords) {
    stopWork()
    readingWords = words
    readingUser = userWords
    note("read", { path: path, asked: userWords ? "user" : "claude" })
    phase = "reading"
    reader.command = [here + "bin/files.sh", path]
    reader.running = true
  }

  function tell(text) {
    text = text.trim()
    note("user", { text: text.slice(0, 2000) })
    if (text) { var t = tally; (t.words = t.words || []).push(text.slice(0, 200)); tally = t }
    var named = text.match(/(^|\s)((~|\/home|\/opt|\/tmp)\/[^\s'"`]*)/)
    if (named) {
      typing = false
      unattended = 0
      allowed = {}
      readFiles(named[2].replace(/[.,;:)]+$/, ""), "The user says: " + text, text)
      return
    }
    typing = false
    unattended = 0
    // Something new to do needs asking afresh.
    if (text) allowed = {}
    look(text ? "The user says: " + text : "The user says this step is done. Give the next one.", text)
  }

  function useModel(index, text) {
    if (!Model.MODELS[index]) return
    note("model", { model: Model.MODELS[index].name })
    var t = tally; if ((t.models = t.models || []).indexOf(Model.MODELS[index].name) < 0) t.models.push(Model.MODELS[index].name); tally = t
    modelIndex = index
    endSession()
    if (text.trim()) tell(text)
    else if (count > 0) { typing = false; look("The user wasn't happy with your last step. Think again about what is on the screen and what they want.", "") }
    else startSession()
  }

  function remember(line) {
    said = said.concat([line.slice(0, 400)]).slice(-30)
  }

  // ---- Looking ----

  function look(reason, userWords) {
    stopWork()
    if (session && session.asked) endSession()
    words = reason
    answering = userWords !== ""
    if (userWords) remember("User: " + userWords)
    notice = ""
    approval = false
    phase = "looking"
    count1("looks")
    shotFile = historyDir && shots < 300 ? historyDir + "/" + String(++shots).padStart(3, "0") + ".jpg" : ""
    note("look", { why: reason.slice(0, 400), shot: shotFile ? shotFile.slice(historyDir.length + 1) : "" })
    // Start Claude, if it isn't running, while the picture is taken.
    if (!session || pictures >= 20) startSession()
    hidden = true
    hideTimer.restart()
  }

  // Two frames for the desktop to draw itself without the guide.
  Timer { id: hideTimer; interval: 45; onTriggered: viewer.running = true }

  // If Claude finds the page still loading, this has been waiting since the
  // picture was taken, so a change in the meantime isn't missed. It leaves out
  // the top of the screen, where the badge is.
  property bool arrived: false
  Process {
    id: loading
    command: root.screen ? ["setpriv", "--pdeathsig", "TERM", root.here + "bin/helper", "watch", root.screen.name,
      root.screen.x, root.screen.y, root.screen.width, root.screen.height, 130, 0, 0, 0, 0, 0].map(String) : []
    stdout: SplitParser {
      onRead: function(line) {
        if (line !== "changed") return
        root.arrived = true
        root.lookAgain()
      }
    }
  }
  function lookAgain() {
    if (!auto || phase !== "showing" || !step || step.action !== "wait") return
    autoWait.stop()
    unattended++
    look("You waited.", "")
  }

  Process {
    id: viewer
    command: [root.here + "bin/see.sh", root.screen ? root.screen.name : "", String(root.screen ? root.screen.width : 0), root.shotFile]
    stdout: StdioCollector { id: viewerOut; waitForEnd: true }
    onExited: {
      root.hidden = false
      if (root.phase !== "looking") return
      var seen = Model.parseView(viewerOut.text)
      if (!seen) { root.stumble(strings.t("guide.capture")); return }
      root.view = { address: seen.address, terminal: seen.terminal, name: seen.name, windows: seen.windows }
      root.note("seen", { window: seen.name, windows: seen.windows.map(function(w) { return w.name + " @" + w.workspace }) })
      root.askedAt = Date.now()
      root.phase = "thinking"
      if (root.auto) loading.running = true
      root.reply = ""
      root.say = ""
      root.session.send(Model.guideMessage(root.words, seen.name, "image/jpeg", seen.image, root.pictures === 0 ? root.said : [], root.auto, seen.windows))
      root.session.asked = true
      root.pictures++
    }
  }

  // ---- Claude ----

  Component {
    id: sessionComponent
    ClaudeSession {
      id: claude
      // An answer is on its way.
      property bool asked: false
      // What Claude has said it cost so far, to tell each answer's share.
      property real spent: 0
      onLine: function(text) { if (root.session === claude) root.receive(text) }
      onEnded: {
        if (root.session !== claude) return
        root.session = null
        if (root.phase === "thinking") root.stumble(strings.t("error.stopped"))
      }
    }
  }

  // A fresh session gets the gist of what was said instead of old pictures, so
  // a long task doesn't grow without end.
  function startSession() {
    endSession()
    pictures = 0
    session = sessionComponent.createObject(root, { modelId: model.id,
      prompt: Model.guidePrompt(model, pictureSize) })
    session.running = true
  }

  function endSession() {
    var old = session
    session = null
    if (old) old.running = false
  }

  function receive(line) {
    var event = Model.parseEvent(line)
    if (event.kind === "text") {
      reply = (reply + event.text).slice(0, Model.MAX_ANSWER)
      say = Model.partialSay(reply)
    } else if (event.kind === "done") {
      session.asked = false
      var u = event.usage, spent = u.cost >= (session.spent || 0) ? u.cost - (session.spent || 0) : u.cost
      session.spent = u.cost
      count1("input", u.input); count1("output", u.output); count1("cached", u.cached); count1("written", u.written); count1("cost", spent)
      note("reply", { ms: Date.now() - askedAt, model: model.name, text: event.text.slice(0, 4000),
        tokens: { input: u.input, output: u.output, cached: u.cached, written: u.written }, cost: Math.round(spent * 100000) / 100000 })
      show(Model.parseStep(event.text, model, pictureSize))
    } else if (event.kind === "error") {
      note("error", { text: event.text.slice(0, 400) })
      endSession()
      stumble(event.text.slice(0, 200) || strings.t("error.stopped"))
    }
  }

  function stumble(message) {
    note("stumble", { text: String(message).slice(0, 300) })
    auto = false
    stopWork()
    step = null
    say = message
    phase = "ready"
  }

  // ---- Showing a step ----

  function show(next) {
    if (next.missing && mended < 2) {
      mended++
      look("Your last step can't be used: it has no " + next.missing + ". Give that step again, complete.", "")
      return
    }
    mended = 0
    var before = step
    count++
    repeats = Model.sameStep(step, next) ? repeats + 1 : 0
    note("step", { n: count, action: next.action, say: next.say, box: next.box, to: next.to, text: next.text.slice(0, 600),
      enter: next.enter, key: next.key ? next.key.label : "", way: next.action === "scroll" ? next.way : "", window: next.window,
      path: next.path, left: next.left, risk: Model.riskKind(next, view.terminal, before), auto: auto, repeats: repeats })
    step = next
    say = next.say
    stale = false
    phase = "showing"
    remember("You: " + next.say + (next.action === "none" ? "" : " (" + next.action + ")"))
    if (next.action === "none" || next.action === "ask") {
      // "Do it all" stays on through a question, and goes on after the answer.
      if (next.action === "none") auto = false
      phase = "ready"
      if (next.action === "ask" && (auto || answering)) typing = true
      return
    }
    risk = Model.riskKind(next, view.terminal, before)
    approval = risk !== "" && (Model.ALWAYS_ASK.indexOf(risk) >= 0 || allowed[risk] !== view.address)
    if (approval) note("asking", { risk: risk })
    if (auto && repeats >= 2) pause(strings.t("guide.stuck"))
    else if (auto && next.action === "wait") { if (arrived) Qt.callLater(lookAgain); else autoWait.restart() }
    else if (auto && unattended >= 25) pause(strings.t("guide.long"))
    else if (auto && !approval) act()
    else watchTimer.restart()
  }

  Timer {
    id: autoWait
    interval: 2500
    onTriggered: root.lookAgain()
  }

  // Once the target has been drawn, wait for the screen to change.
  Timer {
    id: watchTimer
    interval: 400
    onTriggered: {
      if (!root.active || root.phase !== "showing" || !root.screen || root.unattended >= 40) return
      var s = root.screen, b = root.step.box || { x: 0, y: 0, width: 0, height: 0 }
      watcher.command = ["setpriv", "--pdeathsig", "TERM", root.here + "bin/helper", "watch", s.name, s.x, s.y, s.width, s.height, 28,
        s.x + b.x * s.width, s.y + b.y * s.height, b.width * s.width, b.height * s.height, root.step.action === "type" ? 1 : 0].map(String)
      watcher.running = true
    }
  }

  Process {
    id: watcher
    stdout: SplitParser {
      onRead: function(line) {
        if (root.phase !== "showing" || root.typing) return
        if (line === "moving") root.stale = true
        else if (line === "changed") {
          root.unattended++
          root.look("The screen changed. If your last step is done, give the next one; if not, give it again for how things look now.", "")
        }
      }
    }
  }

  // Typing in the badge changes the screen as well, so watching stops meanwhile.
  onTypingChanged: {
    if (typing) watcher.running = false
    else if (active && phase === "showing" && !auto) watchTimer.restart()
  }

  // ---- Doing a step ----

  function act(asked) {
    if (!canAct) return
    // The user may well have used the mouse to ask for this one.
    if (asked) { expected = ""; unattended = 0 }
    if (stale) { look("The screen changed before the step was done. Give the step again for how things look now.", ""); return }
    watcher.running = false
    loading.running = false
    watchTimer.stop()
    typing = false
    // Allowing one lets the rest like it through, in this window and task.
    if (approval) { count1("approvals"); note("approved", { risk: risk, once: Model.ALWAYS_ASK.indexOf(risk) < 0 }) }
    if (approval && Model.ALWAYS_ASK.indexOf(risk) < 0) { var grant = allowed; grant[risk] = view.address; allowed = grant }
    approval = false
    notice = ""
    var s = screen, next = step
    function middle(b) { return [String(Math.round(s.x + (b.x + b.width / 2) * s.width)), String(Math.round(s.y + (b.y + b.height / 2) * s.height))] }
    var target = next.box ? middle(next.box) : ["-", "-"], args = []
    if (next.action === "drag") args = target.concat(middle(next.to))
    else if (next.action === "scroll") args = target.concat([next.way])
    else if (next.action === "key") args = [next.key.key].concat(next.key.mods)
    else if (next.action === "type") args = target.concat(next.enter ? ["enter"] : [])
    else if (next.action === "switch") {
      var w = view.windows[next.window - 1]
      if (!w) { look("There is no window " + next.window + " in the list. Look again.", ""); return }
      args = [w.address]
    } else if (next.action === "read") { readFiles(next.path, "Here is what you asked to read.", ""); return }
    else args = target
    actor.text = next.action === "type" ? next.text : ""
    actor.command = [here + "bin/act.sh", s.name, auto ? expected : "", view.address, next.action].concat(args)
    phase = "acting"
    actedAt = Date.now()
    note("act", { n: count, action: next.action, asked: !!asked })
    actorDelay.restart()
  }

  // Lets go of the keyboard first, so that keys reach the app.
  // After a shortcut, also give the fingers time to leave Super: with it held, a
  // click would move the window.
  property bool shortcut: false
  Timer { id: actorDelay; interval: root.shortcut ? 450 : 120; onTriggered: { root.shortcut = false; if (root.phase === "acting") actor.running = true } }

  Process {
    id: actor
    property string text: ""
    stdinEnabled: true
    stdout: StdioCollector { id: actorOut; waitForEnd: true }
    onStarted: {
      write(text)
      text = ""
      stdinEnabled = false
    }
    onExited: function(code) {
      stdinEnabled = true
      root.note("acted", { code: code, ms: Date.now() - root.actedAt })
      if (code === 0) root.count1("acts"); else if (code === 4) root.count1("takeovers"); else root.count1("failed")
      if (root.phase !== "acting") return
      if (code === 4) { root.pause(strings.t("guide.yours")); return }
      if (code === 5) { root.unattended++; root.look("That window is gone. Look again and give the step for how things look now.", ""); return }
      if (code !== 0) { root.stumble(strings.t("error.stopped")); return }
      root.expected = actorOut.text.trim()
      root.unattended++
      root.look("You did that step yourself just now. Check that it worked, then give the next one.", "")
    }
  }

  function setAuto(on) {
    note("auto", { on: on })
    auto = on
    expected = ""
    unattended = 0
    if (!on) return
    typing = false
    notice = ""
    if (canAct) { if (!approval) act() }
    else if (phase === "showing") autoWait.restart()
    else if (phase === "ready" && step && step.action === "ask") typing = true
    else if (phase === "ready" && count > 0) look("The user wants you to carry on by yourself from here.", "")
    else if (phase === "ready") typing = true
  }

  function toggleAuto() {
    if (!active) return
    if (auto) pause("")
    else setAuto(true)
  }

  function next() {
    if (active && phase === "showing" && !auto) tell("")
  }

  // Back to showing the step, and leaving it to the user.
  function pause(message) {
    if (auto) { count1("pauses"); note("pause", { why: String(message).slice(0, 200) }) }
    auto = false
    stopWork()
    notice = message
    if (phase === "acting" || phase === "looking") phase = step && step.action !== "none" ? "showing" : "ready"
    if (phase === "showing") watchTimer.restart()
  }

  Timer {
    interval: 5 * 60 * 1000
    running: root.active && !!root.session && !root.working
    onTriggered: root.endSession()
  }

  // ---- On the screen ----

  component Label: Text {
    textFormat: Text.PlainText
    color: root.ink
    font.family: Style.font.family
    font.pixelSize: Style.font.body
    wrapMode: Text.Wrap
  }

  component Plate: BorderSurface {
    radius: Style.cornerRadius
    color: Commons.Color.popups.background
    borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(1)))
  }

  function actionLabel() {
    if (!step) return ""
    if (step.action === "type") return strings.t(step.enter ? "guide.typeEnter" : "guide.type").arg(Model.plainShort(step.text))
    if (step.action === "key") return strings.t("guide.key").arg(step.key.label)
    if (step.action === "switch") return strings.t("guide.switch").arg(view.windows[step.window - 1] ? Model.plainShort(view.windows[step.window - 1].name) : "")
    if (step.action === "read") return strings.t("guide.read").arg(step.path)
    if (step.action === "scroll") return strings.t("guide.scroll").arg(step.way === "up" ? "↑" : "↓")
    return ["click", "double", "right", "drag"].indexOf(step.action) >= 0 ? strings.t("guide." + step.action) : ""
  }

  // Outlines and words beside the target. Clicks go straight through it.
  PanelWindow {
    id: marks
    screen: root.screen
    visible: root.active && !!root.screen && (root.box !== null || fade.running)
    anchors { top: true; left: true; bottom: true; right: true }
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    mask: Region {}
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
    WlrLayershell.namespace: "omarchy-assist-marks"

    Item {
      id: canvas
      anchors.fill: parent
      opacity: root.hidden || !root.box ? 0 : 1
      Behavior on opacity { enabled: !root.hidden; NumberAnimation { id: fade; duration: Style.duration(120); easing.type: Easing.OutCubic } }

      // Keeps its place while fading out.
      property var shown: ({ x: 0, y: 0, width: 0, height: 0 })
      property var goal: null
      Connections {
        target: root
        function onBoxChanged() {
          if (!root.box) return
          canvas.shown = root.box
          canvas.goal = root.step.action === "drag" ? root.step.to : null
        }
      }
      readonly property real gap: Style.space(5)

      component Ring: Rectangle {
        property var at: ({ x: 0, y: 0, width: 0, height: 0 })
        x: Math.round(at.x * canvas.width - canvas.gap)
        y: Math.round(at.y * canvas.height - canvas.gap)
        width: Math.round(at.width * canvas.width + canvas.gap * 2)
        height: Math.round(at.height * canvas.height + canvas.gap * 2)
        radius: Style.cornerRadius
        color: Util.alpha(root.accent, 0.12)
        border.color: root.accent
        border.width: Math.max(2, Style.space(2))
        antialiasing: true
      }

      Ring {
        id: ring
        at: canvas.shown
        // Glides from the last target, so the eye follows it.
        Behavior on x { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
        Behavior on y { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
        Behavior on width { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
        Behavior on height { NumberAnimation { duration: Style.duration(220); easing.type: Easing.OutCubic } }
      }
      Ring { id: goalRing; visible: canvas.goal !== null; at: canvas.goal || ({ x: 0, y: 0, width: 0, height: 0 }) }

      // From the thing to drag to where it goes.
      Item {
        visible: canvas.goal !== null
        x: ring.x + ring.width / 2
        y: ring.y + ring.height / 2
        rotation: Math.atan2(goalRing.y + goalRing.height / 2 - y, goalRing.x + goalRing.width / 2 - x) * 180 / Math.PI
        readonly property real reach: Math.hypot(goalRing.x + goalRing.width / 2 - x, goalRing.y + goalRing.height / 2 - y)
        Rectangle { y: -1; width: parent.reach; height: 2; color: root.accent; antialiasing: true }
        Rectangle { x: parent.reach - 10; y: -1; width: 11; height: 2; color: root.accent; rotation: 40; transformOrigin: Item.Right; antialiasing: true }
        Rectangle { x: parent.reach - 10; y: -1; width: 11; height: 2; color: root.accent; rotation: -40; transformOrigin: Item.Right; antialiasing: true }
      }

      Plate {
        id: chip
        readonly property real room: Style.space(8)
        readonly property bool below: ring.y + ring.height + height + room * 2 < canvas.height
        readonly property bool above: ring.y - height - room > Style.space(34)
        width: chipText.width + contentLeftInset + contentRightInset
        height: chipText.height + contentTopInset + contentBottomInset
        padding: Style.spacing.lg
        x: Math.round(Util.clamp(ring.x, room, Math.max(room, canvas.width - width - room)))
        y: Math.round(below ? ring.y + ring.height + room : (above ? ring.y - height - room : ring.y + room))
        Column {
          id: chipText
          x: chip.contentLeftInset
          y: chip.contentTopInset
          spacing: Style.spacing.xs
          Label {
            text: root.actionLabel()
            color: root.approval ? Commons.Color.urgent : root.accent
            font.pixelSize: Style.font.caption
            font.bold: true
            width: Math.min(implicitWidth, Style.space(300))
            elide: Text.ElideRight
            maximumLineCount: 2
          }
          Label { text: root.say; width: Math.min(implicitWidth, Style.space(300)) }
        }
      }
    }
  }

  // The badge: what the guide is doing, the buttons, and where to talk to it.
  PanelWindow {
    id: badge
    screen: root.screen
    visible: root.active && !!root.screen
    readonly property real margin: Style.space(8)
    // Out of the way of a target near the top.
    readonly property bool atBottom: {
      var box = root.phase === "showing" || root.phase === "acting" ? (root.step ? root.step.box : null) : null
      if (!box || !root.screen) return false
      var half = implicitWidth / 2 + margin * 2, middle = root.screen.width / 2
      var left = box.x * root.screen.width, right = left + box.width * root.screen.width
      return box.y * root.screen.height < implicitHeight + Style.space(46) && right > middle - half && left < middle + half
    }
    anchors { top: !atBottom; bottom: atBottom }
    margins { top: margin; bottom: margin }
    // Whatever happens, the guide must never click its own buttons.
    readonly property bool inTheWay: root.phase === "acting" && atBottom
    mask: inTheWay ? nothing : null
    Region { id: nothing }
    exclusiveZone: 0
    implicitWidth: plate.width
    implicitHeight: plate.height
    color: "transparent"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.typing ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    WlrLayershell.namespace: "omarchy-assist"

    Plate {
      id: plate
      opacity: root.hidden ? 0 : 1
      padding: Style.spacing.lg
      // Always the same width, with the buttons in the same place, so that they
      // don't slip away from under the pointer.
      readonly property real inner: Style.space(440)
      width: Math.ceil(inner + contentLeftInset + contentRightInset)
      height: Math.ceil(rows.implicitHeight + contentTopInset + contentBottomInset)

      Column {
        id: rows
        x: plate.contentLeftInset
        y: plate.contentTopInset
        width: plate.inner
        spacing: Style.spacing.lg

        Row {
          spacing: Style.spacing.lg

          Rectangle {
            id: orb
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(9)
            height: width
            radius: width / 2
            color: root.approval && root.phase === "showing" ? Commons.Color.urgent : root.accent
            SequentialAnimation on opacity {
              running: root.active && root.working && !root.hidden && Style.duration(100) > 0
              loops: Animation.Infinite
              onRunningChanged: if (!running) orb.opacity = 1
              NumberAnimation { to: 0.3; duration: 450; easing.type: Easing.InOutSine }
              NumberAnimation { to: 1; duration: 450; easing.type: Easing.InOutSine }
            }
          }

          Label {
            readonly property string progress: root.step && root.step.left > 0
              ? strings.t("guide.left").arg(Commons.I18n.formatNumber(root.count)).arg(Commons.I18n.formatNumber(root.step.left))
              : strings.t("guide.step").arg(Commons.I18n.formatNumber(root.count))
            text: {
              if (root.notice) return root.notice
              if (root.phase === "looking") return strings.t("guide.looking")
              if (root.phase === "reading") return strings.t("guide.reading")
              if (root.phase === "acting") return strings.t("guide.acting")
              if (root.phase === "thinking") return root.say || strings.t("guide.thinking")
              if (root.phase === "ready") return strings.t(root.count === 0 ? "guide.hello"
                : (root.step && root.step.action === "ask" ? "guide.asks" : "guide.ready"))
              if (!root.approval) return progress
              var once = Model.ALWAYS_ASK.indexOf(root.risk) < 0
              return strings.t(once ? "guide.checkOnce" : (root.auto ? "guide.checkAuto" : "guide.check")).arg(strings.t("risk." + root.risk))
            }
            width: plate.inner - orb.width - Style.spacing.lg
            wrapMode: Text.WordWrap
            maximumLineCount: 2
            elide: Text.ElideRight
          }
        }

        Row {
          spacing: Style.spacing.sm

          component Control: Button {
            bordered: true
            foreground: root.ink
            fontSize: Style.font.caption
            horizontalPadding: Style.spacing.md
            verticalPadding: Style.spacing.xs
            opacity: enabled ? 1 : 0.35
          }

          Label {
            anchors.verticalCenter: parent.verticalCenter
            text: strings.t("guide.super")
            color: root.dim
            font.pixelSize: Style.font.caption
          }
          Control { text: strings.t("guide.next"); enabled: root.phase === "showing" && !root.auto; onClicked: root.next() }
          Control { text: strings.t("guide.do"); enabled: root.canAct; onClicked: root.act(true) }
          Control {
            text: strings.t(root.auto ? "guide.pause" : "guide.auto")
            selected: root.auto
            enabled: root.auto || root.count > 0
            onClicked: root.toggleAuto()
          }
          Control { text: strings.t("guide.talk"); selected: root.typing; onClicked: root.summon([]) }
          Control { text: strings.t("guide.end"); onClicked: root.end() }
        }

        // Beside the target when there is one, so it isn't repeated here.
        Label {
          width: parent.width
          visible: text !== ""
          text: {
            if (root.phase === "ready") return root.say
            if (root.phase !== "showing" || root.box) return ""
            return (root.actionLabel() ? root.actionLabel() + " · " : "") + root.say
          }
        }

        TextField {
          id: input
          visible: root.typing
          width: parent.width
          foreground: root.ink
          maximumLength: 2000
          placeholderText: strings.t("guide.input")
          onVisibleChanged: if (visible) { text = ""; Qt.callLater(function() { input.forceActiveFocus() }) }

          Keys.priority: Keys.BeforeItem
          Keys.onPressed: function(event) {
            var ctrl = event.modifiers & Qt.ControlModifier, digit = event.key - Qt.Key_1
            if (event.key === Qt.Key_Escape) root.typing = false
            else if (event.key === Qt.Key_Tab) root.act(true)
            else if (ctrl && event.key === Qt.Key_Q) root.end()
            else if (ctrl && digit >= 0 && digit < Model.MODELS.length) root.useModel(digit, input.text)
            else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              if (ctrl) {
                if (input.text.trim()) { root.auto = true; root.expected = ""; root.tell(input.text) }
                else root.setAuto(!root.auto)
              } else if (input.text.trim() || root.count > 0) root.tell(input.text)
            }
            else return
            event.accepted = true
          }
        }

        Flow {
          visible: root.typing && root.count > 0
          width: parent.width
          spacing: Style.spacing.sm
          Label {
            height: models.count > 0 && models.itemAt(0) ? models.itemAt(0).height : implicitHeight
            verticalAlignment: Text.AlignVCenter
            text: strings.t("models")
            color: root.dim
            font.pixelSize: Style.font.caption
          }
          Repeater {
            id: models
            model: Model.MODELS
            Button {
              required property int index
              required property var modelData
              text: (index + 1) + " " + modelData.name
              bordered: true
              selected: root.modelIndex === index
              foreground: root.ink
              fontSize: Style.font.caption
              horizontalPadding: Style.spacing.md
              verticalPadding: Style.spacing.xs
              onClicked: root.useModel(index, input.text)
            }
          }
        }

        Label {
          visible: root.typing
          width: parent.width
          text: strings.t("guide.keys")
          color: root.dim
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
