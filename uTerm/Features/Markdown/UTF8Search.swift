import Foundation

nonisolated extension StringProtocol {
    /// 里面有没有 `needle`（ASCII），按字节找。`contains(_:)` 按字符比，开了优化一条几千字的回答也要几十到一百多微秒，
    /// 拼一份几百条的文档就多出十几毫秒。
    func containsBytes(_ needle: StaticString) -> Bool {
        func find(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            guard let base = bytes.baseAddress else { return false }
            return memmem(base, bytes.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
        }
        if let found = utf8.withContiguousStorageIfAvailable(find) { return found }
        // 从 Objective-C 来的字不是连着的 UTF-8。
        var copy = String(self)
        return copy.withUTF8(find)
    }
}
