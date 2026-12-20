import QtQuick
import Quickshell
import Quickshell.Io

// One conversation with Claude Code, kept open so that follow-ups are quick and
// earlier messages come from the prompt cache. Claude gets no tools, settings,
// skills or MCP servers: it can only answer. Nothing is saved to disk.
Process {
  id: claude

  property string prompt: ""
  property string modelId: ""
  property string outbox: ""
  property bool started: false

  signal line(string text)
  signal ended()

  function send(message) {
    if (started) write(message)
    else outbox += message
  }

  workingDirectory: Quickshell.env("XDG_RUNTIME_DIR") || "/"
  environment: ({ CLAUDECODE: null })
  stdinEnabled: true
  command: ["setpriv", "--pdeathsig", "TERM", "claude", "--print", "--model", claude.modelId,
    "--effort", "low", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
    "--disable-slash-commands", "--no-session-persistence", "--system-prompt", prompt,
    "--input-format", "stream-json", "--output-format", "stream-json",
    "--include-partial-messages", "--verbose"]
  onStarted: {
    started = true
    if (outbox) write(outbox)
    outbox = ""
  }
  stdout: SplitParser { onRead: function(text) { claude.line(text) } }
  onExited: {
    claude.ended()
    claude.destroy()
  }
}
