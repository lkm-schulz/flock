import ClaudeKit
import Foundation
import HerdrKit

/// Sample data shaped like real Herdr and Claude Code output (paths anonymised).
public enum Fixtures {
    /// `ping` result of herdr 0.9.5.
    public static let pingResult: JSONValue = [
        "type": "pong", "version": "0.9.5", "protocol": 22, "capabilities": ["live_handoff": true],
    ]

    /// `session.snapshot` result: one workspace, two tabs, one Claude agent in `w1:p2`.
    public static let snapshotJSON = #"""
    {"type":"session_snapshot","snapshot":{
      "version":"0.9.5","protocol":22,
      "focused_workspace_id":"w1","focused_tab_id":"w1:t2","focused_pane_id":"w1:p2",
      "workspaces":[{"workspace_id":"w1","number":1,"label":"demo","focused":true,"pane_count":2,"tab_count":2,
        "active_tab_id":"w1:t2","agent_status":"working"}],
      "tabs":[
        {"tab_id":"w1:t1","workspace_id":"w1","number":1,"label":"shell","focused":false,"pane_count":1,"agent_status":"unknown"},
        {"tab_id":"w1:t2","workspace_id":"w1","number":2,"label":"claude","focused":true,"pane_count":1,"agent_status":"working"}],
      "panes":[
        {"pane_id":"w1:p1","terminal_id":"term_1","workspace_id":"w1","tab_id":"w1:t1","focused":false,
         "cwd":"/tmp/demo","foreground_cwd":"/tmp/demo","terminal_title":"~/demo","terminal_title_stripped":"~/demo",
         "agent_status":"unknown","scroll":{"offset_from_bottom":0,"max_offset_from_bottom":0,"viewport_rows":40},"revision":1},
        {"pane_id":"w1:p2","terminal_id":"term_2","workspace_id":"w1","tab_id":"w1:t2","focused":true,
         "cwd":"/tmp/demo","foreground_cwd":"/tmp/demo","terminal_title":"✳ Fix the parser",
         "terminal_title_stripped":"Fix the parser","agent":"claude","agent_status":"working",
         "agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"11111111-2222-3333-4444-555555555555"},
         "revision":3}],
      "layouts":[
        {"workspace_id":"w1","tab_id":"w1:t1","zoomed":false,"area":{"x":0,"y":0,"width":80,"height":40},
         "focused_pane_id":"w1:p1","panes":[{"pane_id":"w1:p1","focused":true,"rect":{"x":0,"y":0,"width":80,"height":40}}],
         "splits":[]},
        {"workspace_id":"w1","tab_id":"w1:t2","zoomed":false,"area":{"x":0,"y":0,"width":80,"height":40},
         "focused_pane_id":"w1:p2","panes":[{"pane_id":"w1:p2","focused":true,"rect":{"x":0,"y":0,"width":80,"height":40}}],
         "splits":[]}],
      "agents":[
        {"terminal_id":"term_2","agent":"claude","terminal_title":"✳ Fix the parser",
         "terminal_title_stripped":"Fix the parser","agent_status":"working",
         "agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"11111111-2222-3333-4444-555555555555"},
         "workspace_id":"w1","tab_id":"w1:t2","pane_id":"w1:p2","focused":true,"state_change_seq":7,"completion_seq":5,
         "cwd":"/tmp/demo","foreground_cwd":"/tmp/demo","revision":3}]
    }}
    """#

    public static var snapshotResult: JSONValue {
        // Fixture is a literal; failure is a programming error.
        try! JSONValue.parse(Data(snapshotJSON.utf8))
    }

    public static var snapshot: SessionSnapshot {
        try! snapshotResult["snapshot"]!.decode(SessionSnapshot.self)
    }

    public static let claudeSession = ClaudeSessionID(rawValue: "11111111-2222-3333-4444-555555555555")

    /// Claude Code transcript lines: prompt, thinking, tool call, tool result, answer, turn end.
    public static let transcriptLines: [String] = [
        #"{"type":"permission-mode","permissionMode":"acceptEdits","sessionId":"s"}"#,
        #"{"type":"user","uuid":"u1","timestamp":"2026-11-17T10:00:00.000Z","message":{"role":"user","content":"Fix the parser [Image: source: /tmp/shot.png]"}}"#,
        #"{"type":"assistant","uuid":"a1","timestamp":"2026-11-17T10:00:01.000Z","effort":"high","thinkingDurationMs":1200,"message":{"model":"claude-opus-5-5","content":[{"type":"thinking","thinking":""},{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"swift test\nmore","description":"Run tests"}}]}}"#,
        #"{"type":"user","uuid":"u2","timestamp":"2026-11-17T10:00:05.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok","is_error":false}]}}"#,
        #"{"type":"assistant","uuid":"a2","timestamp":"2026-11-17T10:00:06.000Z","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"All **green**."}]}}"#,
        #"{"type":"system","subtype":"turn_duration","uuid":"s1","durationMs":6000}"#,
        #"{"type":"ai-title","aiTitle":"Fix the parser"}"#,
    ]

    public static var transcriptRecords: [TranscriptRecord] {
        transcriptLines.flatMap { TranscriptParser.records(line: Data($0.utf8)) }
    }
}
