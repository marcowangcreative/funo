import Foundation

/// Whether the on-frame face badges should be torn down on this pass.
///
/// `layout()` and scroll notifications used to hide every badge the moment
/// face-focus scores were missing or the stage had a zero size (a mid-swap
/// layout, a thumbnail just replaced by a preview). The badges then stayed
/// gone if no later pass ran with a ready stage. Keep whatever is already
/// on screen until we can place it correctly, or until we know there is
/// nothing to show.
public enum FaceBadgeLayout {
    public enum Decision: Equatable {
        /// F is off, or this photo has no committed faces.
        case hideAll
        /// Scores or stage geometry are not ready. Leave badges as they are.
        case keepExisting
        /// Place, fade, or hide each badge against the live frame.
        case layout
    }

    public static func pass(enabled: Bool, hasFaces: Bool, hasScores: Bool, stageReady: Bool) -> Decision {
        guard enabled, hasFaces else { return .hideAll }
        guard hasScores, stageReady else { return .keepExisting }
        return .layout
    }
}

extension FacesNavigation {
    /// A recut that returned nothing must not wipe crops already on screen
    /// for this photo. The decode often loses a race with thumbnail I/O;
    /// the previous successful cut is still the right picture.
    public static func retainCropsAfterFailedRecut(alreadyShowingThisPhoto: Bool) -> Bool {
        alreadyShowingThisPhoto
    }
}
