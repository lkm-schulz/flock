import AgentKit
import ClaudeKit
import Foundation

/// Times `FileTranscriptSource` on the transcript `<projects>/*/<session>.jsonl`: from subscribing to the first element
/// applied to a `Transcript`, and to the complete snapshot applied. Prints one JSON object per round.
enum TranscriptBench {
    static func run(projects: URL, session: String, rounds: Int) {
        for _ in 0 ..< rounds {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let source = FileTranscriptSource(projectsDirectory: projects)
                let start = ContinuousClock.now
                var transcript = Transcript()
                var first: Double?
                var firstBlocks = 0
                defer { done.signal() }
                do {
                    for try await update in source.lines(TranscriptID(session: ClaudeSessionID(rawValue: session))) {
                        let applyStart = ContinuousClock.now
                        transcript.apply(update)
                        let applyMs = (ContinuousClock.now - applyStart) / .milliseconds(1)
                        let elapsed = (ContinuousClock.now - start) / .milliseconds(1)
                        if first == nil {
                            first = elapsed
                            firstBlocks = ConversationTurns.blocks(ClaudeConversation.items(transcript.entries), isWorking: false).count
                        }
                        guard case .snapshot(_, complete: true) = update else { continue }
                        let blocksStart = ContinuousClock.now
                        let blocks = ConversationTurns.blocks(ClaudeConversation.items(transcript.entries), isWorking: false).count
                        let blocksMs = (ContinuousClock.now - blocksStart) / .milliseconds(1)
                        print(#"{"firstMs":\#(first!),"firstBlocks":\#(firstBlocks),"completeMs":\#(elapsed),"blocks":\#(blocks),"applyMs":\#(applyMs),"blocksMs":\#(blocksMs)}"#)
                        break
                    }
                } catch {
                    print(#"{"error":"\#(error)"}"#)
                }
            }
            done.wait()
        }
    }
}
