import AppKit
import PinchosCore

/// The one place Pinchos creates native status items.
@MainActor
enum SystemStatusBar {
    /// AppKit reads an item's position from this key in the app's own
    /// defaults whenever the item enters the menu bar: when it is given its
    /// autosave name, and each time it goes from hidden to visible. AppKit
    /// also deletes the key when the item is hidden or removed, so the
    /// position has to be written before every one of those entries. See
    /// `StatusItemBlockPlan`.
    private static let preferredPositionKeyPrefix = "NSStatusItem Preferred Position "

    static func makeStatusItem(placement: StatusItemPlacement?) -> NSStatusItem? {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let placement {
            writePreferredPosition(of: placement)
            statusItem.autosaveName = placement.autosaveName
        }
        return statusItem
    }

    fileprivate static func writePreferredPosition(of placement: StatusItemPlacement) {
        UserDefaults.standard.set(
            placement.preferredPosition,
            forKey: preferredPositionKeyPrefix + placement.autosaveName
        )
    }
}

extension NSStatusItem {
    /// Shows or hides the item, returning a shown item to `placement`. Use
    /// this instead of assigning `isVisible`, which would let a reshown item
    /// land wherever macOS puts a new one.
    @MainActor
    func setVisible(_ visible: Bool, at placement: StatusItemPlacement?) {
        if visible, !isVisible, let placement, autosaveName == placement.autosaveName {
            SystemStatusBar.writePreferredPosition(of: placement)
        }
        isVisible = visible
    }

    /// The item's frame in the menu bar, or nil while it has none to judge:
    /// hidden, not yet laid out, or not on any screen.
    @MainActor
    var menuBarFrame: CGRect? {
        guard isVisible, let window = button?.window, window.screen != nil, window.frame.width > 0 else {
            return nil
        }
        return window.frame
    }
}
