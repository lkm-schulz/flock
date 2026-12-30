@testable import HerdrViewUI
import Testing

@MainActor @Suite struct RestingWriteTests {
    private final class Box { var value = 1; var stored: [Int] = [] }

    @Test func writesValueThatRested() async {
        let box = Box()
        await RestingWrite.store(box.value, after: .milliseconds(10), current: { box.value }, store: { box.stored.append($0) })
        #expect(box.stored == [1])
    }

    @Test func skipsValueThatChangedWhileWaiting() async {
        let box = Box()
        let write = Task { @MainActor in
            await RestingWrite.store(box.value, after: .milliseconds(50), current: { box.value }, store: { box.stored.append($0) })
        }
        try? await Task.sleep(for: .milliseconds(10))
        box.value = 2
        await write.value
        #expect(box.stored.isEmpty)
    }

    @Test func skipsCancelledTask() async {
        let box = Box()
        let task = Task { @MainActor in
            await RestingWrite.store(box.value, after: .milliseconds(50), current: { box.value }, store: { box.stored.append($0) })
        }
        task.cancel()
        await task.value
        #expect(box.stored.isEmpty)
    }

    @Test func zeroDelayWritesAtOnce() async {
        let box = Box()
        await RestingWrite.store(box.value, after: .zero, current: { box.value }, store: { box.stored.append($0) })
        #expect(box.stored == [1])
    }
}
