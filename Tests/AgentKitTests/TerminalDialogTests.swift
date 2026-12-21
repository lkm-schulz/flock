import AgentKit
import Testing

@Suite struct TerminalDialogTests {
    @Test func parsesSlashCommands() {
        #expect(SlashCommand(parsing: " /resume \n") == SlashCommand("resume"))
        #expect(SlashCommand(parsing: "/resume  my session\nnext") == SlashCommand("resume", arguments: "my session\nnext"))
        #expect(SlashCommand(parsing: "resume") == nil)
        #expect(SlashCommand(parsing: "/ resume") == nil)
    }

    @Test func opensThenClosesAfterConsecutiveReadsWithoutTheDialog() {
        var watch = DialogWatch()
        let start = ContinuousClock.now
        #expect(watch.observe(dialogShows: false, at: start) == .opening)
        #expect(watch.observe(dialogShows: true, at: start + .milliseconds(300)) == .open)
        #expect(watch.observe(dialogShows: false, at: start + .seconds(1)) == .open)
        #expect(watch.observe(dialogShows: true, at: start + .seconds(2)) == .open)
        #expect(watch.observe(dialogShows: false, at: start + .seconds(3)) == .open)
        #expect(watch.observe(dialogShows: false, at: start + .seconds(4)) == .closed)
        #expect(watch.observe(dialogShows: true, at: start + .seconds(5)) == .closed)
    }

    @Test func dialogNeverSeenGivesUnknown() {
        var watch = DialogWatch()
        let start = ContinuousClock.now
        #expect(watch.observe(dialogShows: false, at: start) == .opening)
        #expect(watch.observe(dialogShows: false, at: start + .seconds(2)) == .opening)
        #expect(watch.observe(dialogShows: false, at: start + .seconds(4)) == .unknown)
        #expect(watch.observe(dialogShows: true, at: start + .seconds(5)) == .unknown)
    }
}
