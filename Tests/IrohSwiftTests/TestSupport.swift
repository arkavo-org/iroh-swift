@testable import IrohSwift

extension IrohError {
    /// Case checks for `#expect(throws:)` results in tests.
    var isNodeClosed: Bool { if case .nodeClosed = self { true } else { false } }
    var isConnectionClosed: Bool { if case .connectionClosed = self { true } else { false } }
    var isTimeout: Bool { if case .timeout = self { true } else { false } }
    var isNotFound: Bool { if case .notFound = self { true } else { false } }
    var isFetchFailed: Bool { if case .fetchFailed = self { true } else { false } }
    var isPushFailed: Bool { if case .pushFailed = self { true } else { false } }
    var isInvalidConfiguration: Bool {
        if case .invalidConfiguration = self { true } else { false }
    }
}
