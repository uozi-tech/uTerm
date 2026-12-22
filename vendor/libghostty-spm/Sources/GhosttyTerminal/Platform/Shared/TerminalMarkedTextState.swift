import Foundation

/// Platform-agnostic IME marked-text editing state shared by AppKit and UIKit.
struct TerminalMarkedTextState {
    private(set) var text: String?
    private(set) var selectedRange = NSRange(location: 0, length: 0)

    var hasMarkedText: Bool { text?.isEmpty == false }
    var documentLength: Int { text?.utf16.count ?? 0 }

    var markedRange: NSRange {
        hasMarkedText ? NSRange(location: 0, length: documentLength) : NSRange(location: NSNotFound, length: 0)
    }

    var currentSelectedRange: NSRange {
        hasMarkedText ? selectedRange : NSRange(location: NSNotFound, length: 0)
    }

    mutating func setMarkedText(_ text: String?, selectedRange: NSRange) {
        let normalizedText = text.flatMap { $0.isEmpty ? nil : $0 }
        self.text = normalizedText
        self.selectedRange = clampedRange(selectedRange, in: normalizedText)
    }

    mutating func clear() {
        text = nil
        selectedRange = NSRange(location: 0, length: 0)
    }

    mutating func deleteBackward() -> Bool {
        guard let text, !text.isEmpty else { return false }

        let mutableText = NSMutableString(string: text)
        let deletionRange: NSRange
        if selectedRange.length > 0 {
            deletionRange = selectedRange
        } else if selectedRange.location > 0 {
            // Delete a full scalar so an astral character never splits into a lone surrogate.
            var start = selectedRange.location - 1
            if start > 0,
               UTF16.isTrailSurrogate(mutableText.character(at: start)),
               UTF16.isLeadSurrogate(mutableText.character(at: start - 1))
            {
                start -= 1
            }
            deletionRange = NSRange(location: start, length: selectedRange.location - start)
        } else {
            return true
        }

        mutableText.deleteCharacters(in: deletionRange)
        let updatedText = mutableText as String
        self.text = updatedText.isEmpty ? nil : updatedText
        selectedRange = NSRange(location: self.text == nil ? 0 : deletionRange.location, length: 0)
        return true
    }

    func text(in range: NSRange) -> String? {
        guard let text else { return range.length == 0 ? "" : nil }
        let nsText = text as NSString
        guard range.location >= 0, range.length >= 0,
              range.location + range.length <= nsText.length else { return nil }
        return nsText.substring(with: range)
    }

    func clampedRange(_ range: NSRange) -> NSRange {
        clampedRange(range, in: text)
    }

    private func clampedRange(_ range: NSRange, in text: String?) -> NSRange {
        let length = text?.utf16.count ?? 0
        let location = min(max(range.location, 0), length)
        let end = min(max(range.location + range.length, location), length)
        return NSRange(location: location, length: end - location)
    }
}

/// The document a text input client presents to the system: `anchorLength`
/// positions that hold no text, then `committedLength` positions of text
/// already sent to the terminal that the system may still rewrite (iOS
/// dictation's running hypothesis), then the marked text. Positions handed
/// to the system are document positions; the marked-text state and the
/// committed tail work in their own offsets, and this is the one place that
/// converts between them.
///
/// uTerm 本地补丁：`committedLength` 与 `committedRange(of:)`（见 `TerminalCommittedTail`）。
struct TerminalInputDocument {
    let anchorLength: Int
    var committedLength: Int = 0
    let markedLength: Int

    var length: Int {
        anchorLength + committedLength + markedLength
    }

    private var markedStart: Int {
        anchorLength + committedLength
    }

    /// The document position of an offset into the marked text.
    func position(ofMarkedOffset offset: Int) -> Int {
        markedStart + min(max(offset, 0), markedLength)
    }

    /// The marked-text offset nearest a document position: anything before
    /// the marked text is its start.
    func markedOffset(of position: Int) -> Int {
        min(max(position - markedStart, 0), markedLength)
    }

    /// The part of a document range that lies in the marked text, in
    /// marked-text offsets. The anchor and the committed tail contribute
    /// nothing.
    func markedRange(of range: NSRange) -> NSRange {
        let start = markedOffset(of: range.location)
        let end = max(markedOffset(of: range.location + range.length), start)
        return NSRange(location: start, length: end - start)
    }

    /// The part of a document range that lies in the committed tail, in
    /// tail offsets.
    func committedRange(of range: NSRange) -> NSRange {
        func offset(_ position: Int) -> Int {
            min(max(position - anchorLength, 0), committedLength)
        }
        let start = offset(range.location)
        let end = max(offset(range.location + range.length), start)
        return NSRange(location: start, length: end - start)
    }
}
