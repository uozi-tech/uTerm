import SwiftUI

/// 被盖住的层在被盖住期间保持原来的尺寸与环境，不跟着系统的 scene 变化重排、重画；露出来时一次跟上。
///
/// 这个 App 里看不见的层都常驻挂着（状态、滚动位置不能丢）：终端下面压着的会话记录、叠着的子代理记录、
/// 切回终端后的 Agent 对话、不在前台的标签页、收起的工作区、被工作区盖住或不在前台的 Code 页。
/// 系统改一次 scene（转向、换深浅色，离开 App 拍切换器快照时连着做好几遍），它们每一遍都跟着重排、重画，
/// 而一个像素也看不见。实机（iPhone Duo，2026-12-04 整机 Time Profiler）：每一遍主线程约 1.5 秒，
/// 一次离开再回来连着五到八遍，其间界面完全不动；拆开量大半花在被盖住的层上（`ScenePassProbeTests`）。
///
/// 冻住的是这一层从外面收到的东西，不是它自己：
/// - 尺寸：定在被盖住前最后一次排到的大小（一挂上就被盖住的，定在第一次排到的大小）；外面再套一层跟着容器的框，
///   定住的那一层不会把容器撑大、挤歪兄弟层；
/// - 环境：**整份**定在被盖住那一刻（外观、尺寸类别、系统几何 `\.mChrome`……），只有 `scenePhase` 照常传
///   （里面有按前后台停、启动刷新的）。只钉 `colorScheme` 几个键不够：系统换一次外观，文字解析依赖的别的键也跟着变，
///   每段文字照样重新解析、重新量、重新画（`CoveredFreezeCostProbeTests`：400 行文字换一次外观约 200 ms，
///   只钉那几个键仍是约 200 ms，整份钉住约 12 ms）。
/// 层自己的状态变化（数据来了、跟随文件末尾）照常生效。视图一直挂着，身份不变，`onAppear` / `onDisappear` 不触发。
///
/// 管不到的：
/// - 里面是 UIKit 控制器的（`TabView`、`NavigationStack`）：外观与尺寸类别经 trait 直接传进去，它们还会往安全区里伸，
///   尺寸也定不住。那种要放进自己的宿主、在 UIKit 那一层定，见 `MobileTabShellLayer`；
/// - 上游用 `.environment(\.colorScheme, …)` 这样明写的系统键：换回整份环境钉不住它们（系统经 trait 给的钉得住）。
///   漏过去只是少省一点，不会出错。
///
/// 不要用在终端上：终端被盖住时也要跟着尺寸走（PTY 的行列数要对），而且它本来就便宜。
private struct MCoveredFreeze: ViewModifier {
    let covered: Bool

    /// 最近一次排到的大小。
    @State private var size: CGSize?
    /// 被盖住那一刻的大小；一挂上就被盖住的，是第一次排到的大小。
    @State private var heldSize: CGSize?
    /// 被盖住那一刻的环境。在算环境的那一步里当场记下，不参与视图更新（不经 `@Environment(\.self)`：
    /// 那样环境里随便哪个键一变，这个修饰符都要重算一遍）。
    @State private var environment = HeldEnvironment()

    private final class HeldEnvironment {
        var values: EnvironmentValues?
    }

    func body(content: Content) -> some View {
        // `covered` 刚翻成 true 的那一遍 `heldSize` 还没记下：这一遍先按当前大小过，下一遍起定住。
        let heldSize = covered ? heldSize : nil
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { measured in
                size = measured
                // 一挂上就被盖住：记下那一刻还没排过，补上第一次排到的大小。
                if covered, self.heldSize == nil { self.heldSize = measured }
            }
            .transformEnvironment(\.self) { [environment, covered] values in
                guard covered else { return environment.values = nil }
                guard let held = environment.values else { return environment.values = values }
                let phase = values.scenePhase
                values = held
                values.scenePhase = phase
            }
            .frame(width: heldSize?.width, height: heldSize?.height)
            .frame(minWidth: heldSize == nil ? nil : 0, maxWidth: heldSize == nil ? nil : .infinity,
                   minHeight: heldSize == nil ? nil : 0, maxHeight: heldSize == nil ? nil : .infinity,
                   alignment: .topLeading)
            .onChange(of: covered, initial: true) { _, covered in
                self.heldSize = covered ? size : nil
            }
    }
}

extension View {
    /// 被盖住（`covered`）期间保持原来的尺寸与环境，露出来再跟上。见 `MCoveredFreeze`。
    func mFreezesWhenCovered(_ covered: Bool) -> some View {
        modifier(MCoveredFreeze(covered: covered))
    }
}
