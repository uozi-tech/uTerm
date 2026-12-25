# macOS 权限 API 调查报告

调查日期：2026-12-24 至 12-25。范围是远程控制用到的两项授权：键鼠控制（PostEvent）和屏幕录制。
代码里的约束见 [remote-control-notes.md](remote-control-notes.md)，本文记录依据。

## 结论

1. **授权后不用重启 uTerm。** 旧值只留在已经运行的进程里，换一个新的远控进程就能读到新状态。
2. **27.3 改动最大。** 键鼠授权换了名称，申请时不再弹框，还可以只授权部分 App。
3. **27.3 起判断能否控制整台 Mac，要查「所有 App」。** `CGPreflightPostEventAccess` 会返回旧值，`AXIsProcessTrusted` 会把部分授权也算作已授权。
4. **部分授权和「每次询问」都不会被误判成完整授权。** 完整授权没有「每次询问」选项，远控不会因此中途被弹窗拦住。

## 各版本的键鼠授权

| macOS | 系统设置里的名称 | 申请时 | 实测情况 |
|---|---|---|---|
| 26 及更早 | 辅助功能 | 弹框 | 15.7.7、26.6.2 虚拟机，授权靠直接改系统权限数据库（SIP 关闭） |
| 27.0–27.2 | 设备控制和数据访问 | 弹框 | 27.2 虚拟机，在系统设置里真实授权；27.0、27.1 未测 |
| 27.3 起 | 系统与 App 保护覆盖 | 不弹框 | 27.3.1 真机真实授权；27.3 虚拟机的授权同样靠改数据库 |

27.3 上，申请只会把 App 放进「添加」菜单的「最近请求」。用户要点「添加」，再选「覆盖系统保护」。

## 接口表现

| 接口 | 用途 | 结果 |
|---|---|---|
| `CGPreflightPostEventAccess` | 查键鼠控制 | 完整授权后，已运行的进程仍返回 false，新进程返回 true |
| `CGRequestPostEventAccess` | 申请键鼠控制 | 27.3.1 上返回 false，不弹框 |
| `CGPreflightScreenCaptureAccess` | 查屏幕录制 | 同样在已运行的进程里保持旧值 |
| `CGRequestScreenCaptureAccess` | 申请屏幕录制 | SDK 说明：拒绝过就不再弹框，只能去系统设置打开 |
| `AXIsProcessTrusted` | 查辅助功能信任 | 27.3 起只授权部分 App 也返回 true |
| `AXIsProcessTrustedWithOptions` + 目标 | 查对指定 App 或所有 App 的控制 | 27.3 新增的用法，授权后会在已运行的进程里更新 |

- **新查询的写法：** 键是 `kAXTrustedCheckOptionTargetBundleIdentifier`，值是 bundle id，或表示所有 App 的 `kAXTrustedCheckTargetAllApplications`。SDK 头文件说明授权随时会变，不要缓存结果。
- **查询状态和实际能力不同步：** 27.3.1 上完整授权后，已运行的进程马上能注入键鼠，也能用 ScreenCaptureKit 录屏，只是两个 `CGPreflight…` 还是旧值。
- **不要在主线程调用：** 查询一次实测 15–38 毫秒；申请会等系统处理完弹框才返回。
- **本地网络没有查询接口：** 只能实际浏览一次 Bonjour 服务，看有没有被拦。

## 27.3 的部分授权与「每次询问」

2026-12-25 在 27.3.1 真机上用独立探针测，开关由人在系统设置里点。只授权「文本编辑」一个 App，新进程和已运行的进程结果一致：

| 项目 | 每次询问，未放行 | 允许至明天 | 固定允许 |
|---|---|---|---|
| `CGPreflightPostEventAccess` | false | false | false |
| 查「所有 App」 | false | false | false |
| 查「文本编辑」 | false | true | true |
| `AXIsProcessTrusted` | true | true | true |
| 读「文本编辑」窗口 | 失败 | 成功 | 成功 |
| 读「访达」窗口（未授权） | 失败 | 未测 | 失败 |
| 移动指针 | 无效 | 无效 | 无效 |

- **弹窗：** 「每次询问」按单个目标 App 询问，按钮是「允许至明天」和「以后」。实测由读取该 App 的窗口触发。
- **请求不等弹窗：** 弹窗出现时，这次读取已经以 `kAXErrorAPIDisabled`（-25211）失败。允许后要再试一次，不用重启进程。
- **`AXIsProcessTrusted` 不能单独用：** 一个 App 都没放行时，它也返回 true。
- **完整授权（「覆盖系统保护」）没有「每次询问」选项**，这是在系统设置界面上看到的。

## Apple 官方说法

- 27.3 把原权限拆成「系统与 App 保护覆盖」和「辅助功能」，后者面向辅助技术类 App。
- 用户可以只授权部分 App，也可以设成每次使用都询问。
- App 正在用这项权限控制别的 App 时，系统会显示指示。
- 以前给过的授权继续有效。
- 辅助技术和磁盘备份类 App 可以申请 entitlement，恢复 27.3 之前的体验；截至公告发布，申请细节还没公布。按这个描述，uTerm 的远程控制大概率不符合（这是推断）。
- 从 27 起，App 不能再直接读取本地的权限数据库。

## uTerm 的做法

- **27.3 起：** 用「所有 App」查询，并单独识别部分授权（`RemoteControlGrant`）。
- **更早的系统和屏幕录制：** 自动换一个远控进程重新读取；有设备连着时不换。
- **27.2 实测：** 两项授权都在切回 uTerm 后约 1 秒变成「已允许」，主程序没有重启。
- **申请身份：** 键鼠权限以「uTerm 远程控制」的身份申请，避免用户授权两遍。
- **退路：** 仍读不到时，授权引导里会出现「重新启动」。

实现在 `uTerm/Features/Remote/Desktop/RemoteDesktopEnvironment.swift`（`SystemControlPermission`、`RemoteControlGrant`、`RemoteDesktopPermissions`）和 `uTerm/Features/PermissionGuide/`。

## 还没验证的

- **27.0、27.1：** 按 27.2 的行为处理，没有实测。
- **15 和 26：** 不确定授权后，已运行的进程能否立即注入键鼠。现有做法会换新进程，不依赖这一点。
- **「允许至明天」到期后**的表现没有测。

## 来源

- [Apple：Updates to Device Control and Data Access, and Full Disk Access in macOS（2026-11-16）](https://developer.apple.com/news/?id=oqng0zjk)
- [macOS 27.3 发行说明](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes)
- [macOS 27 发行说明](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes)
- [macOS 27 企业版更新说明](https://support.apple.com/en-us/148830)
- macOS 27.3 SDK 头文件：`AXUIElement.h`、`CGEvent.h`、`CGWindow.h`
