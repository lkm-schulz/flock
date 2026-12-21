---
name: native-ui
description: Use when changing Flock windows, controls, shortcuts, transcript presentation, or user-facing text.
---

# Native UI

- Look for existing SwiftUI and AppKit components, commands, and theme values before introducing another implementation.
- Prefer system controls and standard macOS shortcuts. Verify keyboard navigation, focus restoration, and accessibility labels.
- With multiple splits open, verify that shortcuts target only the focused pane after switching, closing, or restoring a session.
- For transcript changes, verify both following the latest reply and reading earlier messages while a long reply streams. Check selection, search, and scroll position.
- Check the affected views in narrow and wide windows, light and dark appearance, and relevant loading, empty, and failure states.
- Report the scenarios exercised and include before and after screenshots for visible changes. Remove personal content from captures.
