import Foundation

public extension Notification.Name {
    /// Posted when the active grid's color-class filter changes.
    /// `userInfo["showsUnlabeled"]` is a Bool for the View menu checkmark.
    static let quickCullColorFilterChanged = Notification.Name("QuickCullColorFilterChanged")
}

/// Photo Mechanic-style color-class visibility.
///
/// Each class is independently on or off. `0` is unlabeled ("no color");
/// `1...5` are red, yellow, green, blue, purple. A photo stays on screen
/// when its class is on: a labeled frame shows if that color's box is on,
/// and an unlabeled frame shows only if the no-color box is on.
///
/// The default is every class on, so nothing is hidden until a box is
/// turned off. Turning the last box off hides every class.
public enum ColorLabelFilter {

    public static let unlabeled = 0
    /// 0 = no color, then the five color classes.
    public static let allClasses: Set<Int> = [0, 1, 2, 3, 4, 5]
    /// UserDefaults key. The stored value is the sorted list of HIDDEN
    /// classes; missing or empty means show everything.
    public static let defaultsKey = "QuickCullColorLabelFilter"

    public struct State: Equatable {
        /// Classes currently shown. A class absent from this set is hidden.
        public var shown: Set<Int>

        public init(shown: Set<Int> = ColorLabelFilter.allClasses) {
            self.shown = shown.intersection(ColorLabelFilter.allClasses)
        }

        /// Rebuild from the persisted hidden-class list.
        public init(hiddenLabels: [Int]) {
            let hidden = Set(hiddenLabels).intersection(ColorLabelFilter.allClasses)
            self.shown = ColorLabelFilter.allClasses.subtracting(hidden)
        }

        public static var showAll: State { State() }

        /// True when at least one class is switched off.
        public var hidesAnything: Bool { shown != ColorLabelFilter.allClasses }

        public var showsUnlabeled: Bool { shown.contains(ColorLabelFilter.unlabeled) }

        /// Hidden classes, stable order: no-color first, then 1...5.
        public var hiddenLabels: [Int] {
            ColorLabelFilter.allClasses.subtracting(shown).sorted()
        }

        /// Whether a photo with this label stays visible.
        /// Values outside 0...5 are unlabeled.
        public func shows(label: Int) -> Bool {
            let key = (1...5).contains(label) ? label : ColorLabelFilter.unlabeled
            return shown.contains(key)
        }

        /// Flip one class. Unknown labels are ignored.
        public func toggling(_ label: Int) -> State {
            guard ColorLabelFilter.allClasses.contains(label) else { return self }
            var next = shown
            if next.contains(label) {
                next.remove(label)
            } else {
                next.insert(label)
            }
            return State(shown: next)
        }
    }

    /// Where the selection should land after the visible set changes.
    ///
    /// `previousOrder` is the on-screen order before the change. The focus
    /// stays put when it is still visible. When it is not, the next still-
    /// visible item after it wins, then the previous one. Nil when nothing
    /// in the old order remains — callers must not substitute index 0.
    public static func continuedSelection(
        previousOrder: [String],
        focusID: String?,
        isStillVisible: (String) -> Bool
    ) -> String? {
        if let focusID, previousOrder.contains(focusID), isStillVisible(focusID) {
            return focusID
        }
        guard let focusID, let index = previousOrder.firstIndex(of: focusID) else {
            return previousOrder.first(where: isStillVisible)
        }
        if let next = previousOrder[index...].dropFirst().first(where: isStillVisible) {
            return next
        }
        return previousOrder[..<index].last(where: isStillVisible)
    }

    /// New loupe / filmstrip order. Photos that were already open keep their
    /// relative order; newly visible photos append at the end. This keeps a
    /// filter change from reshuffling the frame the user is on.
    public static func mergedVisibleOrder(previous: [String], visible: [String]) -> [String] {
        let visibleSet = Set(visible)
        var kept = previous.filter { visibleSet.contains($0) }
        var keptSet = Set(kept)
        for id in visible where !keptSet.contains(id) {
            kept.append(id)
            keptSet.insert(id)
        }
        return kept
    }
}
