// iOS 版 Markdown 核心的公式排版：没有。
//
// 上游的公式库（vendor/markdown-core/pkg/ratex，Rust）只带了 macOS 的预编二进制，本机的 cargo 也没有 iOS 的标准库，
// 编不出 iOS 版。这里给核心要的两个函数（src/formula/formula.odin）一个替身：排版一律「失败」，失败说明就是公式的源码，
// 核心把它画在公式的位置上，读的人看到的是 LaTeX 原文。
#include <stddef.h>
#include <stdint.h>

int32_t mdcore_math_layout(const uint8_t *latex, size_t len, int32_t display, const uint8_t **out, size_t *out_len) {
    (void)display;
    *out = latex;
    *out_len = len;
    return 1;
}

// 交出去的是核心自己的源码字节，不是这里分配的：不用释放。
void mdcore_math_free(const uint8_t *bytes, size_t len) {
    (void)bytes;
    (void)len;
}
