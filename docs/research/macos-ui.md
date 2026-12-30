# macOS UI Building Blocks

Verification legend: **[V]** verified via `gh api` on 2026-11-17; **[K]** from training knowledge of Apple docs, not re-fetched in this session (check against Xcode docs before relying).

## 1. Liquid Glass (SwiftUI, macOS 26)

| API | Use | Where |
|---|---|---|
| Toolbar, sidebar, `NavigationSplitView`, sheets, popovers | Automatic glass when built with the macOS 26 SDK; no code **[K]** | Chrome only |
| `glassEffect(_:in:)` | Custom floating control (prompt bar, status pill) **[K]** | Controls floating above content |
| `GlassEffectContainer` | Groups several glass views: shared sampling, morphing, `glassEffectID` **[K]** | Any cluster of 2+ glass views |
| `.buttonStyle(.glass)` / `.glassProminent` | Buttons **[K]** | Prompt-bar actions, toolbar-adjacent buttons |
| `backgroundExtensionEffect()` | Mirrors/blurs content under sidebar or inspector edge **[K]** | Hero content that should run edge to edge |
| `.scrollEdgeEffectStyle(.soft/.hard, for:)` | Edge fade where scroll content meets chrome **[K]** | Transcript `ScrollView` under toolbar and prompt bar |
| `.inspector(isPresented:)` | Trailing detail column **[K]** | Agent or pane metadata |

Rules:
- Glass belongs to the navigation and control layer; never to transcript content (messages, code blocks, tables).
- Do not stack glass on glass; wrap neighbours in one `GlassEffectContainer`.
- Use the system sidebar: `List(.sidebar)` in a sidebar split view item (`NSSplitViewItem(sidebarWithViewController:)`); no custom sidebar background (system supplies material).
- Do not paint opaque backgrounds on toolbars or sidebars; the glass disappears.
- Prompt input: `safeAreaInset(edge: .bottom)` with a glass-capsule container; transcript scrolls beneath with `scrollEdgeEffectStyle`.

## 2. Markdown Rendering

Packages **[V]**:

| Package | Latest | Released | State |
|---|---|---|---|
| swift-markdown-ui | 2.4.1 | 2024-10-13 | README: "maintenance mode", development moved to Textual |
| Textual (same author, gonzalezreal) | 0.5.0 | 2026-06-15 | Active, pre-1.0 |
| swift-markdown (Apple) | 0.9.0 | 2026-09-21 | Active parser only (cmark-gfm AST), no UI |
| SwiftMath | 1.7.3 | 2025-08-03 | Pushed 2026-10-28 |

| Criterion | MarkdownUI 2.4.1 | Textual 0.5.0 | `AttributedString(markdown:)` | swift-markdown + custom | WKWebView |
|---|---|---|---|---|---|
| Long transcript | One view per message; no cross-message laziness in the package, put each message in `LazyVStack` | Same model; renders through SwiftUI `Text` pipeline (README) | Cheap | Depends on the renderer written | One web view per message is heavy; one for all loses native feel |
| Selection across blocks | Per block, weak | `.textual.textSelection(.enabled)` across blocks; code blocks scroll with own selection context (README) | Inline only; no block structure (tables, lists flatten) | Must be built | Native web selection, works |
| Code highlighting | Needs external plugin | Built in, themeable (README) | None | Own (Highlightr, Splash, tree-sitter) | highlight.js |
| Tables | Yes | Yes (README) | No | Own | Yes |
| Theming | `Theme` | Style protocols per block and inline (README) | Attributes only | Total | CSS |
| Math | None (PoC uses SwiftMath out of band) | `.math` syntax extension (README); renderer not verified | None | Own, SwiftMath | KaTeX/MathJax |

**Superseded:** the app ships its own native renderer; the benchmark against Textual and MarkdownUI is in `docs/decisions.md`.
**Recommendation (superseded):** migrate to **Textual**, keep SwiftMath only if Textual math output proves insufficient, keep Mermaid in WKWebView as a dedicated block (no native Mermaid renderer exists). Risk: Textual is 0.x; pin `exact`/`upToNextMinor`. Fallback: swift-markdown AST plus own SwiftUI renderer (full control, most work). Assumption (unverified): Textual scroll performance on 10k-line transcripts; benchmark with the PoC before committing.

## 3. Embedded Terminal

| Option | State **[V]** | Fit |
|---|---|---|
| SwiftTerm | v1.99.3, 2026-11-06; pushed 2026-11-17; AppKit/UIKit; macOS find bar, selection, optional Metal rendering (README) | SwiftPM dependency, works today |
| libghostty / GhosttyKit | `libghostty-vt` (parser plus terminal state only) usable from C/Zig, "API signatures still in flux"; full GUI embedding lib not split out yet (Ghostty README); `vt-X.Y.Z` tags, no GitHub "latest release" | Needs Zig toolchain, XCFramework build, own renderer and PTY; high cost |

SwiftTerm macOS: `LocalProcessTerminalView` (NSView with built-in PTY, `startProcess(executable:args:environment:)`) **[K]**. SwiftUI: `NSViewRepresentable` wrapping it; keep the NSView instance in the model so it survives view re-creation.

**Recommendation:** SwiftTerm for `herdr agent attach <pane>`. Revisit libghostty-vt when the API stabilises.

## 4. Windows, Panes, Shortcuts

| Topic | Approach |
|---|---|
| Windows | Superseded: the app uses `WindowGroup(id: "main", for: UUID.self)`, the UUID only a token for a layout a link asked for; each window keeps its own `SplitLayout`, and `LinkRouter` places `herdrview://` links. Original note: `WindowGroup(for: Route.self)` (Hashable, Codable value) opens per-value windows via `openWindow(value:)`; native tabbing is automatic via `NSWindow.tabbingMode`, `.windowToolbarStyle`, and the Window menu **[K]** |
| Flock sidebar in full screen | Keep **Settings → General → Sidebar → Collapsed sidebar** set to **Dock** for the colored strips and floating dock. To suppress the full sidebar when the pointer touches the left screen edge, try `defaults write dev.flock.Flock NSSplitViewItemFullscreenEdgeRevealDelay -float -1`. To restore the default, run `defaults delete dev.flock.Flock NSSplitViewItemFullscreenEdgeRevealDelay`. Quit and reopen Flock after either command. The [workaround reported for Safari](https://www.reddit.com/r/MacOS/comments/1yi68t4/just_fixed_my_biggest_safari_annoyance_in_1_second/) uses an undocumented macOS preference and remains unverified in Flock. |
| In-window splits | `HSplitView`/`VSplitView` are fixed AppKit split views, awkward for dynamic trees. Prefer a recursive enum tree (`indirect enum PaneNode`) rendered with `GeometryReader` plus draggable dividers, or `NSSplitViewController` via representable if native dividers and persistence needed **[K]** |
| Focus | `@FocusState` / `focusedSceneValue` for the active pane; ⌘[ ⌘] as commands mutating a model `activePaneID`, view reacts by setting focus. Terminal NSView needs `window.makeFirstResponder` explicitly **[K]** |
| Menu commands | `Commands`/`CommandMenu` with `Button(...).keyboardShortcut(KeyEquivalent, modifiers:)` |
| Runtime keymap | Menu `Commands` body is re-evaluated when observed state changes, so `keyboardShortcut` taking values from an `@Observable` keymap does update **[K, Assumption (unverified) for reliable live updates on macOS 26; prototype first]**. Caveat: SwiftUI shortcuts do not take effect when a terminal NSView consumes key events; handle with `NSEvent.addLocalMonitorForEvents(.keyDown)` driven by the same keymap, or `performKeyEquivalent` override in the terminal subclass. NSMenu items with `keyEquivalent` set at runtime are the alternative, but fight SwiftUI's menu ownership |

**Recommendation:** SwiftUI `Commands` bound to an `@Observable` keymap for menu display, plus one NSEvent local monitor for terminal-focused cases, both reading the same keymap.

## 5. Settings and Theme

| Topic | Approach |
|---|---|
| Scene | `Settings { TabView { ... } }`, opens with ⌘, automatically **[K]** |
| Fonts | `NSFontPanel` via `NSFontManager` (representable bridge); SwiftUI has no font-picker view on macOS **[K]** (verify for 26 SDK) |
| Colors | `ColorPicker`; store as sRGB hex strings |
| `@AppStorage` | Fine for scalar prefs (UI toggles, sizes) |
| File-backed | Use for theme and keymap (Codable JSON/TOML in `~/.config/herdr-view/` or Application Support): hand-editable, shareable, watchable via `DispatchSource` file events. Recommend file-backed for theme and keymap, `@AppStorage` only for window/UI state |

## 6. Testing and Packaging

| Topic | Finding |
|---|---|
| Swift Testing | `import Testing`, `@Test`, `#expect`; works in SwiftPM test targets. Executable targets cannot be imported by tests in old toolchains; since Swift 5.5 `@testable import` of executable targets is supported on macOS **[K]**. Cleaner: move logic into a library target, thin executable on top |
| `.app` bundle | SwiftPM builds executables only; no Info.plist, entitlements, icon, signing, or asset catalog. Needs a script (copy binary and resource bundle into `X.app/Contents/{MacOS,Resources}`, write Info.plist, `codesign`) **[K]** |
| Alternatives | Xcode project (hand-maintained pbxproj, merge pain); XcodeGen (YAML to xcodeproj, small); Tuist (helm 0.347.1, 2026-11-17 **[V]**, heavier) |

**Recommendation:** stay pure SwiftPM for libraries, tests, and dev (`swift run`/`swift test`), with logic in library targets. Add a ~30-line bundling script now. Introduce XcodeGen (one `project.yml` referencing the local package) only when asset catalog, Sparkle, notarisation, or Liquid Glass app-icon (Icon Composer) require an Xcode app target. Assumption (unverified): the Icon Composer `.icon` format needs Xcode's build to compile into the bundle.

## Open Points
- Textual performance measured (superseded, see `docs/decisions.md`); Textual math output not evaluated.
- Runtime `keyboardShortcut` updates unprototyped.
- All **[K]** rows need confirmation against Apple docs (WebFetch of developer.apple.com not run).
