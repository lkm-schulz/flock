import AgentKit
import Foundation
@testable import HerdrViewUI
import Testing

struct MessageTimesTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int, month: Int = 11, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func text(_ date: Date, _ locale: String = "en_GB") -> String {
        MessageTimes.text(date, now: self.date(18, 15, 0), calendar: calendar, locale: Locale(identifier: locale))
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    @Test func todayShowsClockInLocaleFormat() {
        #expect(text(date(18, 14, 32)) == "14:32")
        #expect(text(date(18, 14, 32), "en_US") == "2:32 PM")
    }

    @Test func earlierDaysNameTheDay() {
        // The clock pattern (`9:10` or `09:10`) varies with the ICU version; the day prefix is the logic under test.
        let clock = text(date(18, 9, 10))
        #expect(text(date(17, 9, 10)) == "Yesterday \(clock)")
        #expect(text(date(15, 9, 10)) == "Sunday \(clock)")
        #expect(text(date(2, 9, 10)) == "2 Nov \(clock)")
        #expect(text(date(2, 9, 10, year: 2025)) == "2 Nov 2025 \(clock)")
    }

    @Test func yesterdayFollowsTheReferenceDayNotTheSystemClock() {
        // The reference day lies years away from the real date, as after a moved clock or a day change.
        let now = date(10, 8, 0, month: 3, year: 2031)
        let label = MessageTimes.text(date(9, 23, 30, month: 3, year: 2031), now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
        #expect(label.hasPrefix("Yesterday "))
    }

    @Test func reservesOnlyAReplyTimeThatCanAppear() {
        let timed = ConversationItem(id: "a", timestamp: date(18, 9, 5), content: .assistantText("Answer"))
        let untimed = ConversationItem(id: "b", content: .assistantText("More"))
        #expect(!MessageTimes.reserveReplyTime(style: .off, lastBlock: .reply([timed]), streaming: nil, lastItem: timed))
        #expect(!MessageTimes.reserveReplyTime(style: .last, lastBlock: .reply([timed, untimed]), streaming: nil, lastItem: timed))
        #expect(MessageTimes.reserveReplyTime(style: .every, lastBlock: .reply([timed]), streaming: nil, lastItem: untimed))
        #expect(!MessageTimes.reserveReplyTime(style: .every, lastBlock: nil, streaming: untimed, lastItem: timed))
        #expect(MessageTimes.reserveReplyTime(style: .last, lastBlock: nil, streaming: nil, lastItem: timed))
    }

    @Test func runningAnswerKeepsThePreviousReplyTimeUntilCompletion() {
        let previous = ConversationItem(id: "first", timestamp: date(18, 9, 0), content: .assistantText("Done"))
        let prompt = ConversationItem(id: "next", content: .userPrompt(UserPrompt(text: "Continue")))
        let answer = ConversationItem(id: "answer", timestamp: date(18, 9, 5), content: .assistantText("Ready"), isFinalAnswer: true)
        let items = [previous, prompt, answer]
        let running = ConversationTurns.blocks(items, isWorking: true)
        for style in [MessageTimeStyle.last, .every] {
            let times = MessageTimes.times(in: running, style: style, runningReplyID: running.runningReplyID)
            #expect(times == ["reply-first": date(18, 9, 0)])
        }
        let finished = ConversationTurns.blocks(items, isWorking: false)
        #expect(MessageTimes.times(in: finished, style: .last, runningReplyID: finished.runningReplyID) == ["reply-answer": date(18, 9, 5)])
    }

    @Test func timesPickPromptsAndReplies() {
        let prompt1 = ConversationItem(id: "u1", timestamp: date(18, 9, 0), content: .userPrompt(UserPrompt(text: "a")))
        let reply1 = [
            ConversationItem(id: "a1", timestamp: date(18, 9, 1), content: .assistantText("b")),
            ConversationItem(id: "a2", timestamp: date(18, 9, 2), content: .assistantText("c")),
        ]
        let prompt2 = ConversationItem(id: "u2", timestamp: date(18, 9, 5), content: .userPrompt(UserPrompt(text: "d")))
        let untimed = ConversationItem(id: "u3", timestamp: nil, content: .userPrompt(UserPrompt(text: "e")))
        let blocks: [ConversationBlock] = [
            .item(prompt1), .work(TurnWork(items: [], isRunning: false, durationMilliseconds: nil, id: "t")),
            .reply(reply1), .item(prompt2), .item(untimed),
        ]
        #expect(MessageTimes.times(in: blocks, style: .every) == ["u1": date(18, 9, 0), "reply-a1": date(18, 9, 2), "u2": date(18, 9, 5)])
        #expect(MessageTimes.times(in: blocks, style: .last) == ["reply-a1": date(18, 9, 2), "u2": date(18, 9, 5)])
        #expect(MessageTimes.times(in: blocks, style: .last, pendingPrompt: true) == ["reply-a1": date(18, 9, 2)])
        #expect(MessageTimes.times(in: blocks, style: .off).isEmpty)
    }
}
