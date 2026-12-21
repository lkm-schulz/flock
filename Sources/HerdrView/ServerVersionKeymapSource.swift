import Foundation
import HerdrKit
import KeymapKit

/// `FileKeymapSource` told the version of the running Herdr server, so keymaps warn when the built-in defaults belong
/// to another Herdr release. The version comes from one `ping`; no answer within `timeout` skips the check.
struct ServerVersionKeymapSource: KeymapSource {
    let client: HerdrClient
    var timeout: Duration = .seconds(2)

    func keymaps() -> AsyncThrowingStream<Keymap, Error> {
        let client = client
        let timeout = timeout
        return AsyncThrowingStream { continuation in
            let task = Task {
                let version = await withTaskGroup(of: String?.self) { group in
                    group.addTask { try? await client.ping().version }
                    group.addTask { try? await Task.sleep(for: timeout); return nil }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
                do {
                    for try await keymap in FileKeymapSource(installedHerdrVersion: version).keymaps() {
                        continuation.yield(keymap)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
