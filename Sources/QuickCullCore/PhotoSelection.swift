import Foundation

/// Finder / Photo Mechanic selection over a visible, ordered list of photos.
///
/// The list is the photos on screen right now — active sort and filters
/// already applied. A photo that is not in `order` cannot be selected, so a
/// hidden frame never joins a range.
///
/// Gestures:
/// - **Click** selects that photo and makes it the anchor.
/// - **Shift-click** selects the inclusive range from the anchor to the
///   photo, in the current order. With no anchor (after Select All), the
///   click becomes the anchor and selects only that photo.
/// - **Command-click** toggles that photo, leaves the rest selected, and
///   moves the anchor there. The selection is committed: it will not shrink
///   when the next range changes.
/// - **Another shift-click** (or shift-arrow) from that same anchor grows or
///   shrinks only the new range. Photos committed earlier stay selected.
/// - **Shift-arrow** moves the free end of the current range by a number of
///   visible positions (one frame, or a whole grid row). It uses the same
///   anchor and the same committed set as shift-click.
/// - **Plain arrow** collapses to the edge in the direction of travel and
///   selects that one photo.
public struct PhotoSelection<ID: Hashable>: Equatable, CustomStringConvertible {

    public private(set) var order: [ID]
    public private(set) var selected: Set<ID>
    /// Last click or command-click. Nil after Select All, so the next
    /// shift-click starts a fresh anchor instead of ranging from photo 0.
    public private(set) var anchor: ID?
    /// Free end of the shift range. Nil until a shift-click or shift-arrow.
    public private(set) var lead: ID?

    /// Selection that survives while the anchor range grows and shrinks.
    /// Shift gestures replace the range but union it with this set.
    private var base: Set<ID>

    public init(order: [ID] = []) {
        self.order = order
        self.selected = []
        self.anchor = nil
        self.lead = nil
        self.base = []
    }

    public var description: String {
        let chosen = order.filter { selected.contains($0) }.map { String(describing: $0) }
        let pinned = order.filter { base.contains($0) }.map { String(describing: $0) }
        return "selected=\(chosen) anchor=\(String(describing: anchor)) lead=\(String(describing: lead)) pinned=\(pinned)"
    }

    public static func == (lhs: PhotoSelection<ID>, rhs: PhotoSelection<ID>) -> Bool {
        lhs.order == rhs.order
            && lhs.selected == rhs.selected
            && lhs.anchor == rhs.anchor
            && lhs.lead == rhs.lead
            && lhs.base == rhs.base
    }

    /// Indexes of the selected photos in visible order.
    public var selectedIndexes: [Int] {
        var indexes: [Int] = []
        indexes.reserveCapacity(selected.count)
        for (index, id) in order.enumerated() where selected.contains(id) {
            indexes.append(index)
        }
        return indexes
    }

    public func index(of id: ID) -> Int? {
        order.firstIndex(of: id)
    }

    /// The visible list changed (sort, star filter, color-class filter).
    /// Photos that dropped out of the list leave the selection. If the
    /// anchor itself dropped out, the next shift-click starts fresh.
    public mutating func setOrder(_ newOrder: [ID]) {
        let visible = Set(newOrder)
        let anchorGone = anchor.map { !visible.contains($0) } ?? false
        let leadGone = lead.map { !visible.contains($0) } ?? false
        order = newOrder
        selected.formIntersection(visible)
        base.formIntersection(visible)
        if anchorGone {
            anchor = nil
            lead = nil
            base = selected
        } else if leadGone {
            lead = nil
            base = selected
        }
    }

    public mutating func click(_ id: ID) {
        guard index(of: id) != nil else { return }
        selected = [id]
        anchor = id
        lead = nil
        base = []
    }

    /// Toggle one photo. The anchor moves here even when the photo is
    /// turned off, matching Finder: the next shift range starts at the
    /// photo you command-clicked and includes it again.
    public mutating func commandClick(_ id: ID) {
        guard index(of: id) != nil else { return }
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
        anchor = id
        lead = nil
        base = selected
    }

    /// Shift-click and shift-command-click. Both extend the anchor range
    /// and keep photos that were already committed.
    public mutating func shiftClick(_ id: ID) {
        guard index(of: id) != nil else { return }
        guard let anchor, index(of: anchor) != nil else {
            click(id)
            return
        }
        lead = id
        selected = base.union(ids(from: anchor, to: id))
    }

    /// Shift-arrow. `delta` is in visible positions: ±1 along a filmstrip,
    /// or ±column count for a grid row. With no anchor, the first selected
    /// photo (or the first visible photo) becomes the anchor and the range
    /// steps from there — a key has no clicked photo to land on.
    @discardableResult
    public mutating func extendLead(by delta: Int) -> ID? {
        guard !order.isEmpty else { return nil }
        if delta == 0 { return lead ?? anchor }
        if anchor.flatMap({ index(of: $0) }) == nil {
            let start = selectedIndexes.first ?? 0
            click(order[clamped(start)])
        }
        guard let anchor, let origin = index(of: lead ?? anchor) else { return nil }
        let id = order[clamped(origin + delta)]
        shiftClick(id)
        return id
    }

    /// Plain arrow. A multi-selection collapses to the edge in the
    /// direction of travel, then steps one position, and that photo
    /// becomes the anchor.
    @discardableResult
    public mutating func move(by delta: Int) -> ID? {
        guard !order.isEmpty else { return nil }
        let origin: Int
        if selected.isEmpty {
            origin = 0
        } else if delta > 0 {
            origin = selectedIndexes.last ?? 0
        } else if delta < 0 {
            origin = selectedIndexes.first ?? 0
        } else {
            origin = index(of: anchor ?? order[0]) ?? selectedIndexes.first ?? 0
        }
        let id = order[clamped(origin + delta)]
        click(id)
        return id
    }

    /// Every visible photo. The anchor is cleared on purpose: the next
    /// shift-click establishes a new one instead of ranging from the first
    /// photo while the whole roll stays selected.
    public mutating func selectAll() {
        selected = Set(order)
        anchor = nil
        lead = nil
        base = []
    }

    public mutating func clear() {
        selected = []
        anchor = nil
        lead = nil
        base = []
    }

    /// Restore a known set (returning from the loupe, adopting a rubber-band).
    /// `focus` becomes the anchor when it is visible. Otherwise the anchor
    /// is the last selected photo in the current order, so a later shift
    /// extends from that edge and keeps the set.
    public mutating func select<S: Sequence>(ids: S, focus: ID?) where S.Element == ID {
        let visible = Set(order)
        selected = Set(ids).intersection(visible)
        lead = nil
        if let focus, visible.contains(focus) {
            selected.insert(focus)
            anchor = focus
        } else {
            anchor = order.last { selected.contains($0) }
        }
        base = selected
    }

    /// The open frame changed out from under the anchor (a filter hid it).
    /// Pin whatever is still selected and start the next range here.
    public mutating func retargetAnchor(_ id: ID) {
        guard index(of: id) != nil else { return }
        selected.insert(id)
        anchor = id
        lead = nil
        base = selected
    }

    private func ids(from start: ID, to end: ID) -> Set<ID> {
        guard let a = index(of: start), let b = index(of: end) else { return [] }
        let lower = min(a, b)
        let upper = max(a, b)
        return Set(order[lower...upper])
    }

    private func clamped(_ index: Int) -> Int {
        min(max(0, index), order.count - 1)
    }
}
