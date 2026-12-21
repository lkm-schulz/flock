# Status

North Star items from `CLAUDE.md` against the running app.
Evidence "live" means seen in the bundled app against a running Herdr, driven by `herdrview://` links and accessibility actions, and captured with `screencapture -l`.
Keyboard input was not exercised: the app must be frontmost, and activating it while the user works in another app redirects their typing.

| Feature | State | Evidence | Gap |
| --- | --- | --- | --- |
| Open pane in terminal (parity fallback) | done | Live: toolbar button and sidebar context menu; `TerminalLaunchPlan` tests | none |
| Parity with terminal Herdr | partial | Live: Settings › Shortcuts lists Herdr actions with an "In App" column | Help, Detach and Reload Config have no app equivalent; Detach and Reload Config do not apply (app follows config changes) |
| Sidebar: workspaces, tabs, panes with status | done | Live: sidebar grouped by workspace, agent status icons | Potential cleanup: rebuild the sidebar on `NSOutlineView` (drop retargeting lifts the workspace drop limit in `docs/decisions.md`; the split docks share the outline view) |
| Chat scroll edge effects | done | Live: transcript blurs under the toolbar; `ChatHarness shots` (`scrolled-short`, scrolled by a wheel event handed to the view): soft bottom edge under prompt bar and status line, no line, light and dark | Bottom edge and fade not seen in the live app (scrolling needs input); offscreen render shows no fade, transcript visible between bar and status line |
| Chat Markdown: code, tables, math, Mermaid | done | Live: code blocks with highlighting and copy, inline math, diff blocks; tables and Mermaid by `ChatHarness` and renderer source only | Tables and Mermaid not seen in a live transcript |
| Custom chat theme | done | Live: Settings › Appearance presets, colors, preview, in light and dark; `ChatHarness`: inline math (Fira Math) at body text colour and stroke weight | Math font change not seen in the live app |
| Claude controls: prompt, interrupt, permissions, AskUserQuestion, model, effort, permission mode, slash commands | done | Live (before the menus moved into the statusline): prompt bar, model, effort and permission-mode menus; interrupt, request cards, AskUserQuestion and slash completion by tests and source | Input paths not exercised live (no input to user panes) |
| ccstatusline elements | done | App-owned status line layout with every statusline JSON value as a widget, Settings › Statusline (toggles, order, separator, preview, import from ccstatusline, reset); `ChatHarness shots` (chat status bar, `settings-statusline`, light and dark); `StatuslineKit` tests | Not seen in the live app; model, effort and permission-mode menus, hover fill, drag reorder and the import dialog not exercised (no input to the app) |
| Terminal pane mirror | done | Live: scratch panes resized to 51x43 to fit three-column splits; a second window on the same panes showed "View Only" observers | Restore of the original size on close not observed live |
| Shortcuts from Herdr config, live-reloaded | done | Live: Settings › Shortcuts table and menu key equivalents read via accessibility (⌘], ⌘[, ⌥⌘T, Herdr chords); `KeymapSource` and `ShellKeyBindings` tests | Key presses not exercised live |
| Multiple windows, side-by-side splits | done | Live: `split` link opened a three-column window (two chats, one terminal); `open` link focused the existing window; ⌘W closed the last split and its window | Divider drag and ⌘\ ⇧⌘\ ⌘[ ⌘] not exercised live |
| `herdrview://` links | done | Live: `split` adopted the auto-filled window, a second `split` opened a new window, a link at relaunch beside restored windows landed in a new key window, a link to an open layout focused that window; `AppURLTests`, `LinkRouterTests` | Handling a link activates the app (window ordering) |
| Settings window | done | Live: all four tabs in light and dark; Appearance as one full-width form with the preview as a section, rendered offscreen | Appearance toolbar edge after the change not seen live (Settings link not run: links only to throwaway panes) |
