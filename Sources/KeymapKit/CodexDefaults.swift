import Foundation

extension CodexKeymap {
    /// Codex version the embedded action names and defaults were taken from.
    public static let defaultsCodexVersion = "0.177.4"

    /// Action names per `[tui.keymap.<context>]` table, in Codex order (`codex-rs/config/src/tui_keymap.rs`).
    static let catalog: [(context: String, actions: [String])] = [
        ("global", [
            "leader", "change_host", "choose_cloud_environment", "focus_main_composer", "focus_sidebar_content",
            "focus_sidebar_tabs", "hide_pane", "close_sidebar_tab", "sidebar_up", "sidebar_down", "focus_pane_left",
            "focus_pane_right", "minimize_pane_width", "maximize_pane_width", "equalize_pane_widths", "resize_panes",
            "move_divider_left", "move_divider_right", "toggle_pane_zoom", "open_agents", "open_transcript",
            "find_transcript", "select_transcript", "focus_activity", "open_external_editor", "copy", "clear_terminal",
            "submit", "queue", "toggle_shortcuts", "toggle_vim_mode", "toggle_fast_mode", "toggle_raw_output",
            "toggle_side_conversation",
        ]),
        ("chat", [
            "scroll_up", "scroll_down", "open_presets", "toggle_voice", "toggle_voice_mute", "interrupt_turn",
            "decrease_reasoning_effort", "increase_reasoning_effort", "previous_permission_mode", "next_permission_mode",
            "edit_queued_message", "prompt_stack_back", "skip_question",
        ]),
        ("composer", ["submit", "queue", "toggle_shortcuts", "history_search_previous", "history_search_next", "undo", "redo"]),
        ("editor", [
            "insert_newline", "move_left", "move_right", "move_up", "move_down", "move_word_left", "move_word_right",
            "move_line_start", "move_line_end", "delete_backward", "delete_forward", "delete_backward_word",
            "delete_forward_word", "kill_line_start", "kill_whole_line", "kill_line_end", "yank",
        ]),
        ("vim_normal", [
            "enter_insert", "append_after_cursor", "append_line_end", "insert_line_start", "open_line_below",
            "open_line_above", "enter_replace_mode", "move_left", "move_right", "move_up", "move_down",
            "move_word_forward", "move_word_backward", "move_word_end", "move_line_start", "move_line_end",
            "find_forward", "find_backward", "till_forward", "till_backward", "jump_top", "jump_bottom", "delete_char",
            "replace_char", "repeat_last_change", "substitute_char", "delete_to_line_end", "change_to_line_end",
            "yank_line", "delete_char_backward", "substitute_line", "paste_before", "paste_after",
            "start_delete_operator", "start_yank_operator", "start_change_operator", "undo", "redo", "cancel_operator",
        ]),
        ("vim_operator", [
            "delete_line", "yank_line", "motion_left", "motion_right", "motion_up", "motion_down", "motion_word_forward",
            "motion_word_backward", "motion_word_end", "motion_line_start", "motion_line_end", "motion_find_forward",
            "motion_find_backward", "motion_till_forward", "motion_till_backward", "motion_jump_top",
            "motion_jump_bottom", "select_inner_text_object", "select_around_text_object", "cancel",
        ]),
        ("vim_search", ["forward", "backward", "next", "previous"]),
        ("vim_text_object", [
            "word", "big_word", "parentheses", "brackets", "braces", "double_quote", "single_quote", "backtick", "cancel",
        ]),
        ("pager", [
            "scroll_up", "scroll_down", "page_up", "page_down", "half_page_up", "half_page_down", "jump_top",
            "jump_bottom", "close", "close_transcript", "find", "mark_markdown",
        ]),
        ("list", ["move_up", "move_down", "move_left", "move_right", "page_up", "page_down", "jump_top", "jump_bottom", "accept", "cancel"]),
        ("agents", [
            "next_group", "previous_group", "resume", "search", "new_task", "new_worktree", "fork", "rename", "stop",
            "archive", "delete", "hide", "toggle_pin", "toggle_grouping",
        ]),
        ("approval", [
            "open_fullscreen", "open_thread", "approve", "approve_for_session", "approve_for_prefix", "deny", "decline",
            "cancel",
        ]),
    ]

    /// Built-in bindings of the listed contexts (`RuntimeKeymap::built_in_defaults` in `codex-rs/tui/src/keymap.rs`,
    /// macOS), in `[tui.keymap]` syntax. Actions without a default are left out. Implicit leader chords
    /// (`keymap/chords/leader_defaults.rs`) are left out: they bind pane and sidebar actions only.
    ///
    /// Refresh procedure: compare `built_in_defaults` and the structs of `tui_keymap.rs` at the new Codex tag with
    /// `defaultsTOML` and `catalog`, edit both, and set `defaultsCodexVersion`. `CodexKeymapTests` fail when the TOML
    /// stops parsing.
    static let defaultsTOML = """
    [tui.keymap.global]
    open_transcript = "ctrl-t"
    find_transcript = "f3"
    focus_activity = "f4"
    open_external_editor = "ctrl-g"
    copy = "ctrl-o"
    clear_terminal = "ctrl-l"
    toggle_raw_output = "alt-r"
    toggle_side_conversation = "ctrl-/"

    [tui.keymap.chat]
    toggle_voice = "f8"
    toggle_voice_mute = "f9"
    interrupt_turn = "esc"
    decrease_reasoning_effort = ["alt-,", "shift-down"]
    increase_reasoning_effort = ["alt-.", "shift-up"]
    edit_queued_message = ["shift-left", "alt-up"]
    prompt_stack_back = ["shift-right", "alt-down"]
    skip_question = "ctrl-]"

    [tui.keymap.composer]
    submit = "enter"
    queue = "tab"
    toggle_shortcuts = ["?", "shift-?"]
    history_search_previous = "ctrl-r"
    history_search_next = "ctrl-s"
    undo = ["alt-z", "super-z", "f7"]
    redo = ["alt-shift-z", "shift-super-z", "shift-f7"]

    [tui.keymap.editor]
    insert_newline = ["ctrl-j", "ctrl-m", "enter", "shift-enter", "alt-enter"]
    move_left = ["left", "ctrl-b"]
    move_right = ["right", "ctrl-f"]
    move_up = ["up", "ctrl-p"]
    move_down = ["down", "ctrl-n"]
    move_word_left = ["alt-b", "alt-left", "ctrl-left"]
    move_word_right = ["alt-f", "alt-right", "ctrl-right"]
    move_line_start = ["home", "ctrl-a", "super-left"]
    move_line_end = ["end", "ctrl-e", "super-right"]
    delete_backward = ["backspace", "shift-backspace", "ctrl-h"]
    delete_forward = ["delete", "shift-delete", "ctrl-d"]
    delete_backward_word = ["alt-backspace", "ctrl-backspace", "ctrl-shift-backspace", "ctrl-w", "ctrl-alt-h"]
    delete_forward_word = ["alt-delete", "ctrl-delete", "ctrl-shift-delete", "alt-d"]
    kill_line_start = ["ctrl-u", "super-backspace"]
    kill_line_end = "ctrl-k"
    yank = "ctrl-y"
    """
}
