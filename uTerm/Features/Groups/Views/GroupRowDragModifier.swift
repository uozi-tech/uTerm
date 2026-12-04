import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers

/// Shared drag source/drop target for reordering custom server groups.
/// The caller owns the ordered list and persists the final position.
struct GroupRowDragModifier: ViewModifier {
    let enabled: Bool
    let groupID: PersistentIdentifier
    @Binding var draggingID: PersistentIdentifier?
    let onMove: (PersistentIdentifier, PersistentIdentifier) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .onDrag {
                    draggingID = groupID
                    return NSItemProvider(object: "group" as NSString)
                }
                .appKitDrop(of: [.text], delegate: GroupReorderDropDelegate(
                    targetID: groupID,
                    draggingID: $draggingID,
                    onMove: onMove
                ))
        } else {
            content
        }
    }
}

/// Moves the dragged group to the target row as soon as the drag enters it.
struct GroupReorderDropDelegate: AppKitDropDelegate {
    let targetID: PersistentIdentifier
    @Binding var draggingID: PersistentIdentifier?
    let onMove: (PersistentIdentifier, PersistentIdentifier) -> Void

    func dropEntered(info: AppKitDropInfo) {
        guard let from = draggingID, from != targetID else { return }
        onMove(from, targetID)
    }

    func dropUpdated(info: AppKitDropInfo) -> NSDragOperation? {
        .move
    }

    func performDrop(info: AppKitDropInfo) -> Bool {
        draggingID = nil
        return true
    }
}
