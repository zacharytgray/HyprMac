// How a window crossing onto another screen takes its frame. Pure; the engine
// reads the screens and logs the "write order:" notice.

import CoreGraphics

/// How a window crossing onto another screen takes its frame, and why.
enum CrossScreenWriteOrder: CustomStringConvertible {
    /// resized on the screen it stands on, moved, resized again
    case sizeFirst(source: String)
    /// parked, hidden or on no screen: moved, then resized
    case positionFirstParked
    /// bigger than the screen it stands on: moved, then resized
    case positionFirst(tooSmallSource: String)
    /// fits the screen it stands on, but not from where it stands: staged
    /// at an origin the size fits, resized, moved, resized again. Not
    /// position-first: no settle, and its readback still teaches sizes
    case stagedInPlace(source: String)

    var description: String {
        switch self {
        case let .sizeFirst(source): return "size-first (fits source \(source))"
        case .positionFirstParked: return "position-first (parked)"
        case let .positionFirst(source): return "position-first (does not fit source \(source))"
        case let .stagedInPlace(source):
            return "staged in place (hangs off source \(source) from where it stands)"
        }
    }

    /// The screen the window stands on.
    struct Source {
        let name: String
        let fullFrame: CGRect
        let usableFrame: CGRect
    }

    static func decide(from original: CGRect, targetSize: CGSize, source: Source?,
                       sizeSlack: CGFloat) -> CrossScreenWriteOrder {
        // a hide-corner sliver counts for the screen it is parked on, so
        // check the frame really stands there before trusting that screen
        guard let source, original.isSubstantiallyVisible(on: source.fullFrame) else {
            return .positionFirstParked
        }
        guard targetSize.width <= source.usableFrame.width + sizeSlack,
              targetSize.height <= source.usableFrame.height + sizeSlack else {
            return .positionFirst(tooSmallSource: source.name)
        }
        return .sizeFirst(source: source.name)
    }

    /// The size a position-first window shrinks to before it moves: the
    /// shorter of its old and target length on each axis, or nil when it is
    /// nowhere longer than its target. It shrinks inside its own frame, so
    /// the screen it stands on can't clamp it, and at its target origin it
    /// stands wholly inside its target.
    static func crossingSize(from original: CGSize, to target: CGSize) -> CGSize? {
        let size = CGSize(width: min(original.width, target.width),
                          height: min(original.height, target.height))
        return size == original ? nil : size
    }

    /// Where a size-first window stands on `source` while it is sized: its
    /// own origin, pulled in just far enough that both its old and its
    /// target size stand inside `source`.
    static func sourceStagingOrigin(from original: CGRect, targetSize: CGSize,
                                    source: CGRect) -> CGPoint {
        func pulledIn(_ origin: CGFloat, length: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
            max(lower, min(origin, upper - length))
        }
        return CGPoint(
            x: pulledIn(original.minX, length: max(original.width, targetSize.width),
                        min: source.minX, max: source.maxX),
            y: pulledIn(original.minY, length: max(original.height, targetSize.height),
                        min: source.minY, max: source.maxY))
    }

    /// The order for a window that stays on its screen, or nil to size it
    /// where it stands, which is the default.
    ///
    /// A size written where the window stands is clamped at the screen's
    /// right and bottom edges when the target, put at the window's current
    /// origin, hangs off them. The resend after the move then has to finish
    /// the job, and not every app takes that. Telegram in a 595 pt right
    /// column at x=1955 on a 2560 pt screen, sent 1265x823: the first size
    /// landed 605 wide, and the resend that widened it to 1265 at the target
    /// origin came back 32 pt shorter with the bottom edge kept, so every
    /// togglesplit back to a stack was refused as a geometry mismatch.
    /// Telegram is off by those 32 pt whenever a size write changes its
    /// width across its layout switch. Moved first to a spot the size fits,
    /// the full width lands in the first size write (1265x791), and the
    /// resend at the target origin only has the height left to fix, which
    /// it does: 1265x823, accepted 20 times out of 20 live.
    ///
    /// The edges checked are the usable frame's. Where AppKit clamps
    /// depends on the Dock: Telegram's width stopped at the full frame's
    /// 2560 with 2550 usable, while on the hub (macOS 15, Dock at the
    /// bottom) a height stopped at 994 against 995 usable and 1080 full.
    /// Checking the usable edge stages both. One more position write is
    /// all a needless staging costs. A target bigger than the screen is
    /// left to the default; nothing here makes it fit.
    static func decideInPlace(from original: CGRect, targetSize: CGSize, source: Source?,
                              sizeSlack: CGFloat) -> CrossScreenWriteOrder? {
        guard let source, original.isSubstantiallyVisible(on: source.fullFrame),
              targetSize.width <= source.fullFrame.width + sizeSlack,
              targetSize.height <= source.fullFrame.height + sizeSlack else { return nil }
        let hangsRight = original.minX + targetSize.width > source.usableFrame.maxX + sizeSlack
        let hangsBelow = original.minY + targetSize.height > source.usableFrame.maxY + sizeSlack
        return hangsRight || hangsBelow ? .stagedInPlace(source: source.name) : nil
    }
}

/// How the windows of one pass that cross onto its screen take their
/// frames. The engine decides it from where each window stands; the
/// transaction carries it out. See `FrameSizingConfiguration`.
struct CrossingWrites: Equatable {
    var positionFirst: Set<CGWindowID> = []
    var staging: [CGWindowID: CGPoint] = [:]
    var crossingSizes: [CGWindowID: CGSize] = [:]
    var inPlaceStaging: [CGWindowID: CGPoint] = [:]

    var isEmpty: Bool { positionFirst.isEmpty && inPlaceStaging.isEmpty }

    mutating func merge(_ other: CrossingWrites) {
        positionFirst.formUnion(other.positionFirst)
        staging.merge(other.staging, uniquingKeysWith: { first, _ in first })
        crossingSizes.merge(other.crossingSizes, uniquingKeysWith: { first, _ in first })
        inPlaceStaging.merge(other.inPlaceStaging, uniquingKeysWith: { first, _ in first })
    }
}
