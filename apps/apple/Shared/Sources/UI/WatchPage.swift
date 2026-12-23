#if os(watchOS)
    import Foundation
    import WaterKit

    /// Every page the watch opens over its start, session or way-back screen, on the one path of
    /// `WatchContentView`'s stack. Open them with `NavigationLink(value:)` or by adding to the
    /// path, never with a link that holds its destination view: on a slow watch simulator such
    /// a link handed the stack a new destination each time the open page was laid out, which
    /// laid it out again, and the main thread never got out (#429).
    enum WatchPage: Hashable {
        case sportSettings(Sport)
        case alertsAndCues(Sport)
        case targetBound(TargetBound)
        /// The start screen over the way back, while a man-overboard mark is kept.
        case newSession
        case about
        case transferDiagnostics
        #if MADEGOOD_VOYAGES
            case route
            case voyage
            /// The log of the voyage with this ID, never of the one after it.
            case voyageLog(UUID)
        #endif
    }
#endif
