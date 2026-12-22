import Foundation
import AppKit
import SwiftTreeSitter

/// 一次改动（原文里的 UTF-16 位置）。
private nonisolated struct PendingEdit: Sendable {
    let range: NSRange
    let newLength: Int
}

/// Parser、Query 和 MutableTree 都只在此 actor 内访问。tree-sitter 的同步解析因此不再
/// 阻塞 MainActor；调用方只接收摊平、配好色的着色段。
///
/// grammar 与查询第一次要用时才在这里取：编译一门语言的查询要几十到几百毫秒，`init` 是在主线程上跑的，不能放在那里。
private actor TreeSitterHighlightWorker {
    nonisolated struct Grammar: Sendable {
        let language: Language
        let query: Query
    }

    private let load: @Sendable () -> Grammar?
    /// 查询用不起来的语言退到规则高亮（`GrammarRegistry` 的约定）；空串 = 没有退路，不上色。
    private let fallbackLanguage: String
    private var isLoaded = false
    private var query: Query?
    private let parser = Parser()
    private var tree: MutableTree?
    /// 树对应的是第几次改动之后的文本；差着的那几次由 `edits` 补上。
    private var pending: [PendingEdit] = []

    init(fallbackLanguage: String, load: @escaping @Sendable () -> Grammar?) {
        self.fallbackLanguage = fallbackLanguage
        self.load = load
    }

    /// 从头解析。
    func highlight(text: String) -> [SyntaxHighlightRuns.Run]? {
        pending = []
        tree = nil
        return reparse(text)
    }

    /// `edits`：上一次解析之后的改动，按发生的顺序。防抖掉的那几次也要在里面：漏一次，树里的位置就和文本错开，
    /// tree-sitter 会把错位的旧节点当成没变的接着用。
    func highlight(edits: [PendingEdit], text: String) -> [SyntaxHighlightRuns.Run]? {
        pending += edits
        // 又有新的改动、这一次已经不要了：改动记下，留给下一次一起补。
        if Task.isCancelled { return nil }
        for edit in pending {
            // SwiftTreeSitter 使用 UTF-16LE；NSRange 也是 UTF-16 code-unit offset。
            tree?.edit(InputEdit(
                startByte: edit.range.location * 2,
                oldEndByte: NSMaxRange(edit.range) * 2,
                newEndByte: (edit.range.location + edit.newLength) * 2,
                startPoint: .zero,
                oldEndPoint: .zero,
                newEndPoint: .zero
            ))
        }
        pending = []
        return reparse(text)
    }

    func reset() {
        pending = []
        tree = nil
        parser.reset()
    }

    private func reparse(_ text: String) -> [SyntaxHighlightRuns.Run]? {
        if !isLoaded {
            isLoaded = true
            if let grammar = load(), (try? parser.setLanguage(grammar.language)) != nil { query = grammar.query }
        }
        let length = (text as NSString).length
        guard let query else {
            return SyntaxHighlightRuns.runs(SyntaxTokenizer.tokens(in: text, language: fallbackLanguage), length: length)
        }
        tree = tree.map { parser.parse(tree: $0, string: text) } ?? parser.parse(text)
        guard !Task.isCancelled else { return nil }
        guard let tree, let root = tree.rootNode else { return [] }
        let matches = query.execute(node: root, in: tree).resolve(with: .init(string: text))
        return SyntaxHighlightRuns.runs(SyntaxTokenizer.tokens(from: matches, length: length), length: length)
    }
}

/// 增量 tree-sitter 高亮。编辑事件在主线程登记，80ms 防抖后由独立 actor 解析；
/// generation 同时防止切文件或连续编辑时较旧结果覆盖新结果。
@MainActor
final class TreeSitterHighlighter: SyntaxHighlighter {
    private let worker: TreeSitterHighlightWorker
    private var highlightTask: Task<Void, Never>?
    private var generation = 0
    /// 还没交给 worker 的改动，按发生的顺序（防抖期间每一次按键都在里面）。
    private var pendingEdits: [PendingEdit] = []
    /// worker 手里还没有这一篇的树（刚换了文本，那一次解析可能还没轮到就被新的编辑取消了）：下一次从头解析。
    private var needsFullParse = true

    /// `debounceMs == 0` 仅表示跳过防抖；解析仍在 worker actor 上执行。
    let debounceMs: Int

    init(language: Language, highlightsQueryText: String, debounceMs: Int = 80) {
        worker = TreeSitterHighlightWorker(fallbackLanguage: "") {
            guard !highlightsQueryText.isEmpty,
                  let query = try? Query(language: language, data: Data(highlightsQueryText.utf8)) else { return nil }
            return .init(language: language, query: query)
        }
        self.debounceMs = debounceMs
    }

    /// 注册表里的一门语言：查询按语言只编译一次、各个编辑器共用，在 worker 上取。
    init(languageID: String, debounceMs: Int = 80) {
        worker = TreeSitterHighlightWorker(fallbackLanguage: languageID) {
            guard let entry = GrammarRegistry.entry(for: languageID),
                  let query = GrammarRegistry.query(for: languageID) else { return nil }
            return .init(language: entry.language, query: query)
        }
        self.debounceMs = debounceMs
    }

    func initialHighlight(text: String, apply: @escaping ([(NSRange, NSColor)]) -> Void) {
        pendingEdits = []
        needsFullParse = true
        schedule(text: text, delay: false, apply: apply)
    }

    func didEdit(range: NSRange, replacement: String, fullText: String,
                 apply: @escaping ([(NSRange, NSColor)]) -> Void) {
        pendingEdits.append(PendingEdit(range: range, newLength: (replacement as NSString).length))
        schedule(text: fullText, delay: true, apply: apply)
    }

    private func schedule(text: String, delay: Bool, apply: @escaping ([(NSRange, NSColor)]) -> Void) {
        generation &+= 1
        let requestedGeneration = generation
        highlightTask?.cancel()
        highlightTask = Task { [weak self, worker, debounceMs] in
            if delay, debounceMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(debounceMs))
                } catch {
                    return
                }
            }
            // 交出去的这一刻起，树归 worker 记账；之后取消了，worker 也已经记下这几次改动。
            guard !Task.isCancelled, let full = self?.needsFullParse, let edits = self?.pendingEdits else { return }
            self?.needsFullParse = false
            self?.pendingEdits = []
            let runs = full ? await worker.highlight(text: text) : await worker.highlight(edits: edits, text: text)
            guard let runs, !Task.isCancelled,
                  let self,
                  self.generation == requestedGeneration else { return }
            apply(runs.map { ($0.range, EditorTheme.color(for: $0.role)) })
        }
    }

    func dispose() {
        generation &+= 1
        highlightTask?.cancel()
        highlightTask = nil
        pendingEdits = []
        needsFullParse = true
        Task { [worker] in await worker.reset() }
    }
}
