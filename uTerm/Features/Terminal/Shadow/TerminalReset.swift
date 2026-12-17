import Foundation

/// 把一个用过的终端复位成刚建好的样子：CAN 结束接收端手上没走完的序列，RIS 清屏、清回滚、模式回默认；
/// OSC 110–112 清掉程序设过的前景 / 背景 / 光标色（RIS 只复位调色板）。
///
/// 回放（`ShadowTerminal.makeReplay`）以它开头；接回终端时中间缺了一段输出（Provider 的 `hello.offset` 跳过了一截），
/// 也先灌它，再接着显示后面的字节。
nonisolated enum TerminalReset {
    static let bytes = Data("\u{18}\u{1B}c\u{1B}]110\u{07}\u{1B}]111\u{07}\u{1B}]112\u{07}".utf8)
}
