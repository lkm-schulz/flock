import Foundation

extension ClaudeKeymap {
    /// Claude Code version the embedded defaults were taken from.
    public static let defaultsClaudeVersion = "2.1.326"

    /// Claude Code defaults of the contexts the app routes (`Global`, `Chat` with the history actions, `Task`) and of
    /// `Scroll`, which import into the chat keymap (`ClaudeChatKeySettings`).
    ///
    /// Refresh procedure: compare the default tables of https://code.claude.com/docs/en/keybindings for these contexts
    /// with `defaultsJSON`, edit `defaultsJSON` in the `keybindings.json` format, set `defaultsClaudeVersion` to
    /// `claude --version`, and update the table in `docs/research/claude-keybindings.md`.
    /// `ClaudeKeymapTests` fail when the JSON stops parsing.
    public static let defaults: ClaudeKeymap = {
        let keymap = ClaudeKeymapParser.parse(
            defaultsJSON, over: ClaudeKeymap(), checkReserved: false, keepingOnSyntaxError: ClaudeKeymap()
        )
        assert(keymap.issues.isEmpty, "Claude Code defaults do not parse: \(keymap.issues)")
        return keymap
    }()

    static let defaultsJSON = """
    {
      "bindings": [
        {
          "context": "Global",
          "bindings": {
            "ctrl+c": "app:interrupt",
            "ctrl+d": "app:exit",
            "ctrl+t": "app:toggleTodos",
            "ctrl+o": "app:toggleTranscript"
          }
        },
        {
          "context": "Chat",
          "bindings": {
            "escape": "chat:cancel",
            "ctrl+l": "chat:clearInput",
            "cmd+k": "chat:clearScreen",
            "ctrl+x ctrl+k": "chat:killAgents",
            "shift+tab": "chat:cycleMode",
            "meta+p": "chat:modelPicker",
            "meta+o": "chat:fastMode",
            "meta+t": "chat:thinkingToggle",
            "enter": "chat:submit",
            "ctrl+x enter": "chat:queueSubmit",
            "ctrl+enter": "chat:sendNow",
            "ctrl+x ctrl+s": "chat:sendNow",
            "ctrl+j": "chat:newline",
            "ctrl+_": "chat:undo",
            "ctrl+shift+-": "chat:undo",
            "ctrl+g": "chat:externalEditor",
            "ctrl+x ctrl+e": "chat:externalEditor",
            "ctrl+s": "chat:stash",
            "ctrl+v": "chat:imagePaste",
            "ctrl+x ctrl+a": "abovePrompt:toggle",
            "ctrl+x tab": "abovePrompt:focus",
            "ctrl+r": "history:search",
            "up": "history:previous",
            "down": "history:next"
          }
        },
        {
          "context": "Task",
          "bindings": {
            "ctrl+b": "task:background",
            "ctrl+x ctrl+b": "task:background"
          }
        },
        {
          "context": "Scroll",
          "bindings": {
            "pageup": "scroll:pageUp",
            "pagedown": "scroll:pageDown",
            "ctrl+home": "scroll:top",
            "ctrl+end": "scroll:bottom"
          }
        }
      ]
    }
    """
}
