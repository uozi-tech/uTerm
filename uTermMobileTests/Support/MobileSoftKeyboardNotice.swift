import UIKit

/// 造一条「系统键盘占屏 / 收起」的通知（`keyboardWillChangeFrame`），不真弹键盘。键盘条的 `softKeyboardUp`、
/// 全 App 的 `MSoftKeyboard` 都只认这条通知里的终点矩形。
@MainActor
enum MobileSoftKeyboardNotice {
    static func post(up: Bool, screen: UIScreen = .main) {
        let bounds = screen.bounds
        let frame = CGRect(x: 0, y: up ? bounds.height - 336 : bounds.height, width: bounds.width, height: 336)
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame])
    }
}
