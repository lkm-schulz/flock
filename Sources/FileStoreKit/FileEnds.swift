import Foundation

/// Start and end of a file that can exceed 100 MB. The file is mapped, so only the pages a reader touches are read.
package struct FileEnds {
    package let head: Data
    package let tail: Data
    package let size: Int64

    /// `tail` holds the whole file.
    package var isWhole: Bool { tail.count == size }

    package init(_ file: URL, head: Int, tail: Int) throws {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        self.head = data.prefix(head)
        self.tail = data.suffix(tail)
        size = Int64(data.count)
    }
}

/// Lines of `data`, the last one first. An unfinished line at the end is left out; the first line of `data` may be cut.
package struct LinesFromEnd: Sequence, IteratorProtocol {
    private let data: Data
    private var end: Data.Index?

    package init(_ data: Data) {
        self.data = data
        end = data.lastIndex(of: UInt8(ascii: "\n"))
    }

    package mutating func next() -> Data? {
        guard let stop = end else { return nil }
        end = data[..<stop].lastIndex(of: UInt8(ascii: "\n"))
        return data[(end.map { $0 + 1 } ?? data.startIndex)..<stop]
    }
}
