/// Line shown centered in a chat whose transcript is empty: a new session or one just cleared.
///
/// Contract: `phrase(seed:)` is deterministic across launches (FNV-1a over the UTF-8 bytes, not `Hasher`, which is
/// seeded per process), so one session keeps its phrase and another session most likely gets a different one.
enum EmptyChatGreeting {
    static let phrases = [
        "What are we cooking today?",
        "Let's get to work.",
        "What shall we build?",
        "Ready when you are.",
        "A blank page. Where do we start?",
        "What's on the bench today?",
        "Let's make something good.",
        "What's the plan?",
        "Coffee's on. What's first?",
        "What are we shipping today?",
        "Tell me what you have in mind.",
        "One step at a time. What's first?",
        "Let's untangle something.",
        "Got a bug to squash?",
        "What should we tackle?",
        "Sleeves rolled up. Go ahead.",
        "Quiet start. What's next?",
        "Ideas welcome.",
        "Let's figure it out together.",
        "Fresh session, fresh ideas.",
    ]

    static func phrase(seed: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return phrases[Int(hash % UInt64(phrases.count))]
    }
}
