import Cocoa

/// The kind of AX call an error answered. The same code can mean different
/// things on a read and on a write.
enum AXCallKind {
    case read, write, action, subscribe
}

/// What an `AXError` means. The one place that decides it; every rule that
/// branches on stale, busy, denied, unsupported or refused asks here.
/// Failure payloads keep the raw code for the logs.
///
/// The cells are narrow on purpose: everything no rule singles out is
/// `other`. Table and the three rules that stay raw: `docs/architecture.md`,
/// "AX errors".
enum AXFault: Equatable {
    case none
    /// the handle is dead: the window closed or its element was re-created
    case stale
    /// the app did not answer within the messaging timeout
    case busy
    /// Accessibility is off for HyprMac
    case denied
    /// on a read, the attribute is not there or is empty
    case unsupported
    /// on a write, the window turned it down (-25205, Dia's answer)
    case refused
    case other

    static func classify(_ error: AXError, _ kind: AXCallKind) -> AXFault {
        switch (error, kind) {
        case (.success, _): return .none
        case (.invalidUIElement, _): return .stale
        case (.cannotComplete, _): return .busy
        case (.apiDisabled, _): return .denied
        case (.attributeUnsupported, .read), (.noValue, .read): return .unsupported
        case (.attributeUnsupported, .write): return .refused
        case (.actionUnsupported, .action): return .unsupported
        case (.notificationUnsupported, .subscribe): return .unsupported
        case (.notificationAlreadyRegistered, .subscribe): return .none
        default: return .other
        }
    }
}
