import UDesignKit
// uTerm/Models/HighlightedText.swift
import SwiftUI

/// 命中字符高亮工具。把 source 转 AttributedString，所有匹配 query 的子串加
/// warning 背景色。query 为空 / source 为空 / 无命中时退化为无属性。
nonisolated enum HighlightedText {

    static func attributed(_ source: String, highlighting query: String) -> AttributedString {
        var result = AttributedString(source)
        for range in ranges(of: query, in: source) {
            // 把 String.Range<String.Index> 映射到 AttributedString 上。
            if let attrRange = Range(range, in: result) {
                result[attrRange].backgroundColor = UD.warning.opacity(0.35)
                result[attrRange].foregroundColor = UD.warning
            }
        }
        return result
    }

    /// `query` 在 `source` 里的每一处；空的都算没有。
    static func ranges(of query: String, in source: String) -> [Range<String.Index>] {
        guard !query.isEmpty, !source.isEmpty else { return [] }
        var result: [Range<String.Index>] = []
        // 直接在 source 上找：先 lowercased() 再找会改变长度（如「İ」小写成两个标量），
        // 下标套回原文就错位。规则与筛选用的 localizedStandardContains 一致（忽略大小写与变音）。
        var searchStart = source.startIndex
        while searchStart < source.endIndex,
              let range = source.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: searchStart..<source.endIndex, locale: .current),
              !range.isEmpty {
            result.append(range)
            searchStart = range.upperBound
        }
        return result
    }
}
