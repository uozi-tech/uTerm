import Foundation
import AppKit

/// NSRegularExpression 实例只在该 actor 内访问，避免 fallback 语言的全文 regex 扫描
/// 占用 MainActor。
private actor PatternHighlightWorker {
    private let rules: [PatternHighlightRules.Rule]

    init(language: String) {
        rules = PatternHighlightRules.make(language: language)
    }

    func highlights(in text: String) -> [SyntaxHighlightRuns.Run] {
        SyntaxHighlightRuns.runs(PatternHighlightRules.tokens(in: text, rules: rules), length: (text as NSString).length)
    }
}

/// Lightweight fallback for code-like files without a registered tree-sitter grammar.
@MainActor
final class PatternSyntaxHighlighter: SyntaxHighlighter {
    private let worker: PatternHighlightWorker
    private var highlightTask: Task<Void, Never>?
    private var generation = 0
    private let debounceMs: Int

    init(language: String, debounceMs: Int = 80) {
        self.debounceMs = debounceMs
        worker = PatternHighlightWorker(language: language)
    }

    func initialHighlight(text: String, apply: @escaping ([(NSRange, NSColor)]) -> Void) {
        schedule(text: text, delay: false, apply: apply)
    }

    func didEdit(range: NSRange, replacement: String, fullText: String,
                 apply: @escaping ([(NSRange, NSColor)]) -> Void) {
        schedule(text: fullText, delay: true, apply: apply)
    }

    func dispose() {
        generation &+= 1
        highlightTask?.cancel()
        highlightTask = nil
    }

    private func schedule(text: String, delay: Bool,
                          apply: @escaping ([(NSRange, NSColor)]) -> Void) {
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
            let runs = await worker.highlights(in: text)
            guard !Task.isCancelled,
                  let self,
                  self.generation == requestedGeneration else { return }
            apply(runs.map { ($0.range, EditorTheme.color(for: $0.role)) })
        }
    }
}
