import AgentKit
import Foundation

/// Actions auto-review denied in one thread, and the open question which of them may be retried (`/approve`). Pure.
///
/// Contract:
/// - `record` keeps the newest `limit` denials, newest first, as the TUI does; other reviews are ignored.
/// - `offer` opens a question with one option per distinct action. The options stay as offered while new denials
///   arrive, so an answer names the action the user saw; a new offer replaces the question under a new id.
/// - `take` closes the question and returns the chosen denial, which is no longer offered.
struct AutoReviewDenials: Sendable {
    static let limit = 10
    static let questionID = "denial"

    private(set) var recent: [ApprovalReview] = []
    private(set) var request: AgentRequest?
    private var choices: [String: ApprovalReview] = [:]

    mutating func record(_ review: ApprovalReview) {
        guard review.denied else { return }
        recent.removeAll { $0.reviewId == review.reviewId }
        recent.insert(review, at: 0)
        recent.removeLast(max(0, recent.count - Self.limit))
    }

    /// Opens the question; false without denials.
    mutating func offer(session: AgentSessionID, now: Date) -> Bool {
        close()
        guard !recent.isEmpty else { return false }
        var options: [Question.Option] = []
        for review in recent where !choices.values.contains(where: { $0.action == review.action }) {
            // Different actions can share a summary, such as one command in two directories.
            var label = review.summary
            var count = 1
            while choices[label] != nil {
                count += 1
                label = "\(review.summary) (\(count))"
            }
            choices[label] = review
            options.append(.init(label: label, description: review.review.rationale))
        }
        let question = Question(
            id: Self.questionID, question: "Allow one retry of a denied action?", options: options,
            allowsOther: false, formRequired: true
        )
        request = AgentRequest(
            id: "codex-denials:\(UUID().uuidString)", session: session, created: now, kind: .questions([question]), blocksTurn: false
        )
        return true
    }

    mutating func close() {
        request = nil
        choices = [:]
    }

    mutating func take(_ label: String) -> ApprovalReview? {
        guard let review = choices[label] else { return nil }
        close()
        recent.removeAll { $0.action == review.action }
        return review
    }
}
