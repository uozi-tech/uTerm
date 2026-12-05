import CoreGraphics
import Foundation

/// 一个 computer use 动作展开成的一步：一次输入，或停一会儿。
nonisolated enum RemoteComputerUseStep: Equatable, Sendable {
    case input(RemoteDesktopInput)
    case pause(millis: Int)
}

/// 把 `RemoteComputerUseAction` 展开成 `RemoteDesktopInput` 序列（纯函数，两端共用，也编进远控进程）。
///
/// 展开在被控端做：按下与抬起、拖动的插值、组合键的先后都在一条请求里，交给和人的远程桌面同一条注入路
/// （`RemoteEventInjector`，`mouseEventNumber` 成组）。规则：
/// - 点击：移过去 → 按下 / 抬起，双击、三击的 `clickCount` 逐次递增，中间隔 30 ms。
/// - 拖动：按下 → 沿路径每 8 点插一个移动（总时长默认 300 ms）→ 抬起。
/// - 滚动：不带阶段（滚轮式），拆成每步至多一格的小步。修饰键（⇧ 横向滚动）按着做完再松开。
/// - 按键：修饰键依次按下 → 主键按下 / 抬起 → 修饰键倒序抬起。
/// - 打字：至多 64 个字一块走 Unicode 注入（绕开 Mac 的输入法），块间 10 ms；换行拆成回车键。
nonisolated enum RemoteComputerUsePlanner {
    static let clickGapMillis = 30
    static let dragSpacingPoints = 8.0
    static let defaultDragMillis = 300
    static let maxDragMillis = 10_000
    static let typeChunk = 64
    static let typeGapMillis = 10
    static let keyRepeatGapMillis = 20
    static let maxKeyRepeat = 100
    static let maxHoldMillis = 10_000
    static let maxTextLength = 20_000
    /// 一格滚轮换成多少点。远程桌面里鼠标滚轮按「系统给的行 × 10 点」换（`RemoteDesktopEventMapper.lineScrollPixels`，
    /// 那里的行已经带了系统的滚轮加速）；这里的一格没有加速，按 4 行算，和在 Mac 上拨一格滚轮差不多远。
    static let pixelsPerScrollLine = 40.0
    static let scrollStepGapMillis = 15
    static let maxScrollLines = 200.0

    /// 修饰键的名字 → 位与它自己的键码（左边那个）。顺序决定按下的先后。
    static let modifierKeys: [(names: Set<String>, flag: RemoteKeyModifiers, code: UInt16)] = [
        (["cmd", "command", "super", "meta", "win", "⌘"], .command, 0x37),
        (["shift", "⇧"], .shift, 0x38),
        (["option", "opt", "alt", "⌥"], .option, 0x3A),
        (["control", "ctrl", "ctl", "⌃"], .control, 0x3B),
        (["fn", "function"], .function, 0x3F),
    ]

    /// 主键的名字 → 键码（xdotool / Anthropic 工具常用的写法都收）。单个字符走 US 布局反查。
    static let namedKeys: [String: UInt16] = {
        var table: [String: UInt16] = [
            "return": RemoteKeyMap.Key.returnKey, "enter": RemoteKeyMap.Key.returnKey, "kpenter": 0x4C,
            "tab": RemoteKeyMap.Key.tab, "space": RemoteKeyMap.Key.space, "spacebar": RemoteKeyMap.Key.space,
            "delete": RemoteKeyMap.Key.delete, "backspace": RemoteKeyMap.Key.delete,
            "forwarddelete": RemoteKeyMap.Key.forwardDelete, "del": RemoteKeyMap.Key.forwardDelete,
            "escape": RemoteKeyMap.Key.escape, "esc": RemoteKeyMap.Key.escape,
            "home": RemoteKeyMap.Key.home, "end": RemoteKeyMap.Key.end,
            "pageup": RemoteKeyMap.Key.pageUp, "pagedown": RemoteKeyMap.Key.pageDown,
            "pgup": RemoteKeyMap.Key.pageUp, "pgdn": RemoteKeyMap.Key.pageDown,
            "left": RemoteKeyMap.Key.left, "right": RemoteKeyMap.Key.right,
            "up": RemoteKeyMap.Key.up, "down": RemoteKeyMap.Key.down,
            "arrowleft": RemoteKeyMap.Key.left, "arrowright": RemoteKeyMap.Key.right,
            "arrowup": RemoteKeyMap.Key.up, "arrowdown": RemoteKeyMap.Key.down,
            "capslock": 0x39, "help": 0x72, "insert": 0x72,
            "minus": 0x1B, "plus": 0x18, "equal": 0x18, "comma": 0x2B, "period": 0x2F, "slash": 0x2C,
            "backslash": 0x2A, "semicolon": 0x29, "quote": 0x27, "apostrophe": 0x27, "grave": 0x32,
            "bracketleft": 0x21, "bracketright": 0x1E,
        ]
        for (index, code) in RemoteKeyMap.Key.function.enumerated() { table["f\(index + 1)"] = code }
        for (index, code) in [UInt16(0x69), 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A].enumerated() {
            table["f\(index + 13)"] = code
        }
        return table
    }()

    /// 认得的名字（报 `invalid_key` 时列给调用方）。
    static var knownKeyNames: String {
        let modifiers = ["cmd", "shift", "option", "control", "fn"]
        let keys = ["return", "tab", "space", "delete", "forwarddelete", "escape", "home", "end", "pageup", "pagedown",
                    "left", "right", "up", "down", "f1…f20"]
        let names = (modifiers + keys).joined(separator: ", ")
        return String(localized: "\(names)，以及单个字符（a、1、/ …）")
    }

    /// 解析出来的组合键。`key` 为 nil：只有修饰键（`hold-key shift`）。
    struct Combo: Equatable, Sendable {
        var modifiers: RemoteKeyModifiers
        /// 按下的先后（键码）。
        var modifierCodes: [UInt16]
        var key: UInt16?
    }

    static func parseModifiers(_ names: [String]) -> (flags: RemoteKeyModifiers, codes: [UInt16])? {
        var flags: RemoteKeyModifiers = []
        var codes: [UInt16] = []
        for raw in names {
            let name = normalize(raw)
            guard !name.isEmpty else { continue }
            guard let entry = modifierKeys.first(where: { $0.names.contains(name) }) else { return nil }
            if !flags.contains(entry.flag) {
                flags.insert(entry.flag)
                codes.append(entry.code)
            }
        }
        return (flags, codes)
    }

    /// `cmd+shift+t` / `Return` / `ctrl+c` / `cmd++`。认不出返回 nil。
    static func parseCombo(_ combo: String) -> Combo? {
        let trimmed = combo.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var tokens = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // `cmd++`：最后一个键就是 +。
        if trimmed.hasSuffix("++") {
            tokens = Array(tokens.dropLast(2)) + ["+"]
        } else if trimmed == "+" {
            tokens = ["+"]
        }
        guard !tokens.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        var flags: RemoteKeyModifiers = []
        var codes: [UInt16] = []
        var key: UInt16?
        for (index, raw) in tokens.enumerated() {
            let isLast = index == tokens.count - 1
            let name = normalize(raw)
            if let entry = modifierKeys.first(where: { $0.names.contains(name) }) {
                if !flags.contains(entry.flag) {
                    flags.insert(entry.flag)
                    codes.append(entry.code)
                }
                continue
            }
            guard isLast else { return nil }
            if let code = namedKeys[name] {
                key = code
            } else if raw.count == 1, let character = raw.first, let mapped = RemoteKeyMap.keyCode(for: character) {
                key = mapped.code
                if mapped.shift, !flags.contains(.shift) {
                    flags.insert(.shift)
                    codes.append(0x38)
                }
            } else {
                return nil
            }
        }
        return Combo(modifiers: flags, modifierCodes: codes, key: key)
    }

    private static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 1 else { return trimmed.lowercased() }
        return trimmed.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
    }

    // MARK: - 展开

    /// `targetSize`：目标的点尺寸（拖动按点数定插值的疏密）。不注入输入的动作（截图、等待……）返回空表。
    static func plan(_ action: RemoteComputerUseAction, targetSize: CGSize) -> Result<[RemoteComputerUseStep], RemoteComputerUseError> {
        do {
            return .success(try steps(action, targetSize: targetSize))
        } catch let error as RemoteComputerUseError {
            return .failure(error)
        } catch {
            return .failure(RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidRequest,
                                                   message: error.localizedDescription))
        }
    }

    private static func steps(_ action: RemoteComputerUseAction, targetSize: CGSize) throws -> [RemoteComputerUseStep] {
        switch action {
        case .screenshot, .cursor, .windows, .focusWindow, .wait:
            return []
        case .move(let x, let y):
            let p = try point(x, y)
            return [.input(.move(x: p.x, y: p.y))]
        case .click(let x, let y, let button, let count, let modifiers):
            let p = try point(x, y)
            let flags = try modifierFlags(modifiers)
            let clicks = min(max(count, 1), 3)
            var result: [RemoteComputerUseStep] = [.input(.move(x: p.x, y: p.y))]
            for index in 1...clicks {
                if index > 1 { result.append(.pause(millis: clickGapMillis)) }
                result.append(.input(.button(button.mouseButton, down: true, clickCount: UInt8(index), x: p.x, y: p.y,
                                             modifiers: flags)))
                result.append(.input(.button(button.mouseButton, down: false, clickCount: UInt8(index), x: p.x, y: p.y,
                                             modifiers: flags)))
            }
            return result
        case .mouseDown(let x, let y, let button):
            let p = try point(x, y)
            return [.input(.move(x: p.x, y: p.y)),
                    .input(.button(button.mouseButton, down: true, clickCount: 1, x: p.x, y: p.y, modifiers: []))]
        case .mouseUp(let x, let y, let button):
            let p = try point(x, y)
            return [.input(.move(x: p.x, y: p.y)),
                    .input(.button(button.mouseButton, down: false, clickCount: 1, x: p.x, y: p.y, modifiers: []))]
        case .drag(let path, let button, let modifiers, let duration):
            return try drag(path, button: button, modifiers: modifiers, durationMillis: duration, targetSize: targetSize)
        case .scroll(let x, let y, let dx, let dy, let unit, let modifiers):
            return try scroll(x: x, y: y, dx: dx, dy: dy, unit: unit, modifiers: modifiers)
        case .key(let combo, let repeatCount):
            let parsed = try keyCombo(combo)
            guard parsed.key != nil || !parsed.modifierCodes.isEmpty else { throw invalidKey(combo) }
            var result: [RemoteComputerUseStep] = []
            for index in 0..<min(max(repeatCount, 1), maxKeyRepeat) {
                if index > 0 { result.append(.pause(millis: keyRepeatGapMillis)) }
                result += press(parsed, hold: nil)
            }
            return result
        case .holdKey(let combo, let duration):
            let parsed = try keyCombo(combo)
            return press(parsed, hold: min(max(duration, 0), maxHoldMillis))
        case .type(let text):
            return try type(text)
        }
    }

    private static func point(_ x: Double, _ y: Double) throws -> (x: Float, y: Float) {
        guard x.isFinite, y.isFinite else {
            throw RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidRequest,
                                         message: String(localized: "坐标不是有效的数字"))
        }
        return (Float(min(max(x, 0), 1)), Float(min(max(y, 0), 1)))
    }

    private static func modifierFlags(_ names: [String]) throws -> RemoteKeyModifiers {
        guard let parsed = parseModifiers(names) else { throw invalidKey(names.joined(separator: ",")) }
        return parsed.flags
    }

    private static func keyCombo(_ combo: String) throws -> Combo {
        guard let parsed = parseCombo(combo) else { throw invalidKey(combo) }
        return parsed
    }

    static func invalidKey(_ text: String) -> RemoteComputerUseError {
        RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidKey,
                               message: String(localized: "认不出按键「\(text)」。认得的有：\(knownKeyNames)"))
    }

    /// 修饰键依次按下 → 主键 → 修饰键倒序抬起。`hold`：主键（没有主键时最后一个修饰键）按住多久。
    private static func press(_ combo: Combo, hold: Int?) -> [RemoteComputerUseStep] {
        var result: [RemoteComputerUseStep] = []
        var held: RemoteKeyModifiers = []
        for code in combo.modifierCodes {
            held.insert(flag(forModifierCode: code))
            result.append(.input(.key(code: code, down: true, modifiers: held)))
        }
        if let key = combo.key {
            result.append(.input(.key(code: key, down: true, modifiers: combo.modifiers)))
            if let hold, hold > 0 { result.append(.pause(millis: hold)) }
            result.append(.input(.key(code: key, down: false, modifiers: combo.modifiers)))
        } else if let hold, hold > 0 {
            result.append(.pause(millis: hold))
        }
        for code in combo.modifierCodes.reversed() {
            held.remove(flag(forModifierCode: code))
            result.append(.input(.key(code: code, down: false, modifiers: held)))
        }
        return result
    }

    static func flag(forModifierCode code: UInt16) -> RemoteKeyModifiers {
        switch code {
        case 0x37, 0x36: .command
        case 0x38, 0x3C: .shift
        case 0x3A, 0x3D: .option
        case 0x3B, 0x3E: .control
        case 0x3F: .function
        default: []
        }
    }

    static func isModifierCode(_ code: UInt16) -> Bool { !flag(forModifierCode: code).isEmpty }

    private static func drag(_ path: [RemoteComputerUsePoint], button: RemoteComputerUseButton, modifiers: [String],
                             durationMillis: Int, targetSize: CGSize) throws -> [RemoteComputerUseStep] {
        guard path.count >= 2 else {
            throw RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidRequest,
                                         message: String(localized: "拖动至少要有起点和终点两个点"))
        }
        let points = try path.map { try point($0.x, $0.y) }
        let flags = try modifierFlags(modifiers)
        let width = Double(max(targetSize.width, 1)), height = Double(max(targetSize.height, 1))
        // 每段按点数插值：至少一步。
        var moves: [(x: Float, y: Float)] = []
        for (from, to) in zip(points, points.dropFirst()) {
            let dx = Double(to.x - from.x) * width, dy = Double(to.y - from.y) * height
            let count = max(1, Int(((dx * dx + dy * dy).squareRoot() / dragSpacingPoints).rounded(.up)))
            for step in 1...count {
                let t = Float(step) / Float(count)
                moves.append((from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t))
            }
        }
        let total = min(max(durationMillis > 0 ? durationMillis : defaultDragMillis, 0), maxDragMillis)
        let gap = moves.isEmpty ? 0 : total / moves.count
        let start = points[0], end = points[points.count - 1]
        var result: [RemoteComputerUseStep] = [
            .input(.move(x: start.x, y: start.y)),
            .input(.button(button.mouseButton, down: true, clickCount: 1, x: start.x, y: start.y, modifiers: flags)),
        ]
        for move in moves {
            if gap > 0 { result.append(.pause(millis: gap)) }
            result.append(.input(.move(x: move.x, y: move.y)))
        }
        result.append(.input(.button(button.mouseButton, down: false, clickCount: 1, x: end.x, y: end.y, modifiers: flags)))
        return result
    }

    /// `dy > 0` 往下翻（露出下面的内容），`dx > 0` 往右翻。注入时换成滚轮的符号：滚轮为正是往上翻。
    private static func scroll(x: Double, y: Double, dx: Double, dy: Double, unit: RemoteComputerUseScrollUnit,
                               modifiers: [String]) throws -> [RemoteComputerUseStep] {
        let p = try point(x, y)
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else {
            throw RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidRequest,
                                         message: String(localized: "滚动量不能为 0"))
        }
        guard let parsed = parseModifiers(modifiers) else { throw invalidKey(modifiers.joined(separator: ",")) }
        let factor = unit == .lines ? pixelsPerScrollLine : 1
        let limit = maxScrollLines * pixelsPerScrollLine
        let totalX = min(max(dx * factor, -limit), limit), totalY = min(max(dy * factor, -limit), limit)
        let stepCount = max(1, Int((max(abs(totalX), abs(totalY)) / pixelsPerScrollLine).rounded(.up)))
        var result: [RemoteComputerUseStep] = [.input(.move(x: p.x, y: p.y))]
        var held: RemoteKeyModifiers = []
        for code in parsed.codes {
            held.insert(flag(forModifierCode: code))
            result.append(.input(.key(code: code, down: true, modifiers: held)))
        }
        for index in 0..<stepCount {
            if index > 0 { result.append(.pause(millis: scrollStepGapMillis)) }
            result.append(.input(.scroll(dx: Float(-totalX / Double(stepCount)), dy: Float(-totalY / Double(stepCount)),
                                         phase: .none)))
        }
        for code in parsed.codes.reversed() {
            held.remove(flag(forModifierCode: code))
            result.append(.input(.key(code: code, down: false, modifiers: held)))
        }
        return result
    }

    private static func type(_ text: String) throws -> [RemoteComputerUseStep] {
        guard !text.isEmpty, text.count <= maxTextLength else {
            throw RemoteComputerUseError(code: RemoteComputerUseError.Code.invalidRequest,
                                         message: String(localized: "要输入的文字为空或太长（上限 \(String(maxTextLength)) 个字）"))
        }
        var result: [RemoteComputerUseStep] = []
        var pending = ""
        func flush() {
            while !pending.isEmpty {
                let chunk = String(pending.prefix(typeChunk))
                pending.removeFirst(chunk.count)
                if !result.isEmpty { result.append(.pause(millis: typeGapMillis)) }
                result.append(.input(.text(chunk)))
            }
        }
        for character in text {
            if character == "\n" || character == "\r" || character == "\r\n" {
                flush()
                if !result.isEmpty { result.append(.pause(millis: typeGapMillis)) }
                result.append(.input(.key(code: RemoteKeyMap.Key.returnKey, down: true, modifiers: [])))
                result.append(.input(.key(code: RemoteKeyMap.Key.returnKey, down: false, modifiers: [])))
            } else {
                pending.append(character)
            }
        }
        flush()
        return result
    }

    // MARK: - 中途停下

    /// 做了 `executed` 这些输入之后还按着的东西，按松开的顺序给出抬起事件（先鼠标、再主键、修饰键倒序）。
    static func releases(after executed: [RemoteDesktopInput]) -> [RemoteDesktopInput] {
        var buttons: [RemoteMouseButton] = []
        var keys: [UInt16] = []
        var last: (x: Float, y: Float) = (0.5, 0.5)
        for input in executed {
            switch input {
            case .move(let x, let y):
                last = (x, y)
            case .button(let button, let down, _, let x, let y, _):
                last = (x, y)
                if down {
                    if !buttons.contains(button) { buttons.append(button) }
                } else {
                    buttons.removeAll { $0 == button }
                }
            case .key(let code, let down, _):
                if down {
                    if !keys.contains(code) { keys.append(code) }
                } else {
                    keys.removeAll { $0 == code }
                }
            case .scroll, .text:
                break
            }
        }
        var result: [RemoteDesktopInput] = buttons.map {
            .button($0, down: false, clickCount: 1, x: last.x, y: last.y, modifiers: [])
        }
        let main = keys.filter { !isModifierCode($0) }, modifiers = keys.filter(isModifierCode)
        result += main.reversed().map { .key(code: $0, down: false, modifiers: []) }
        result += modifiers.reversed().map { .key(code: $0, down: false, modifiers: []) }
        return result
    }
}
