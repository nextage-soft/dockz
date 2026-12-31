import Foundation

/// The readers of long-lived streams must not keep what they have handed out.
/// `Data.removeFirst` and `data = data.suffix(n)` only move the start of the
/// same storage, so the next append grows it for as long as the stream lives.
extension TestRunner {
    static func streamMemory() {
        let megabytes = 96
        let line = String(repeating: "x", count: 1023) + "\n"
        let block = Data(String(repeating: line, count: 64).utf8)

        /// Runs `feed` with `block` until `megabytes` went through, then says
        /// how much more is allocated. What is being fed stays alive meanwhile.
        func growth(_ feed: (Data) -> Void) -> Int {
            let before = allocatedMB()
            for _ in 0..<(megabytes * 1024 * 1024 / block.count) { autoreleasepool { feed(block) } }
            return allocatedMB() - before
        }
        func keepsNothing(_ name: String, _ grown: Int) {
            expect(grown < megabytes / 3, "stream memory: \(name) grew \(grown) MB while \(megabytes) MB went through")
        }

        let chunked = ChunkedDecoder()
        var delivered = 0
        let chunk = Data((String(block.count, radix: 16) + "\r\n").utf8) + block + Data("\r\n".utf8)
        keepsNothing("chunked decoder", growth { _ in delivered += chunked.feed(chunk).count })
        expectEqual(delivered, megabytes * 1024 * 1024, "stream memory: the chunked decoder still delivers every byte")

        var splitter = JSONLineSplitter()
        keepsNothing("JSON line splitter", growth { _ = splitter.feed($0) })

        let stderr = StderrCollector()
        keepsNothing("stderr collector", growth { try? stderr.pipe.fileHandleForWriting.write(contentsOf: $0) })
        try? stderr.pipe.fileHandleForWriting.write(contentsOf: Data("the end".utf8))
        expect(spin { stderr.text?.hasSuffix("the end") == true }, "stream memory: the stderr collector keeps the tail")
        expect((stderr.text?.utf8.count ?? .max) <= 8192, "stream memory: and only the tail")
        try? stderr.pipe.fileHandleForWriting.close()
    }

    /// Bytes allocated and not freed. Unlike the process footprint it does not
    /// depend on whether freed pages were reused or given back.
    private static func allocatedMB() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return statistics.size_in_use / 1_048_576
    }
}
