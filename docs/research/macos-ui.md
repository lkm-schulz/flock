# macOS Window and Transcript Behavior

## Splits and Toolbars

Each Flock window has independent split selection and keyboard focus.
`SplitShellController` uses an AppKit sidebar item and a nested split view controller for the columns.
AppKit supplies the sidebar material and collapse animation.
`WindowToolbar` uses tracking separators to align the toolbar sections with the column dividers.

Toolbar controls set the minimum column width.
At 260 points, controls in the last column moved into the overflow menu.
At 320 points, the same column retained room for about eight title characters.
Check the last column with all actions visible when changing toolbar items.

## Keyboard Focus

Menu shortcuts cannot represent prefix sequences.
`WindowModel` monitors local key events and checks the target window before dispatch.
A first responder left in another split can otherwise receive typing intended for the selected split.
Typing after selecting transcript text moves focus to the prompt and delivers the first character.
Search and rename fields keep text editing keys.

## Transcript Layout

`TextKitMarkdownRenderer` groups adjacent paragraphs, lists, tables, and code blocks in one selectable text view.
Display math and Mermaid diagrams interrupt the selection range.
Synchronous measurement gives each row a stable height on the first layout pass.
During streaming, the renderer reuses unchanged chunks and lays out the changing tail.

`ChatViewCache` detaches hidden views and pauses updates.
Preloading a neighboring chat loads conversation data only.
Building and laying out a large hidden chat blocked the main thread for up to a second.

## Visual Checks

Use the [offscreen harness](../testing.md#offscreen-checks) with `toolbar-shots` for minimum widths and `shots` for transcript layouts in light and dark appearances.
Capturing the window by ID preserves Liquid Glass in the toolbar and floating controls.
Rendering the layer tree alone loses the glass effect.
