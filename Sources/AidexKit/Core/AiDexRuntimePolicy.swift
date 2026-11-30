import Foundation

/// Pure decisions for the AiDex key-exchange state machine, ported from JugglucoNG.
enum AiDexRuntimePolicy {
    static let bondVectorLength = 17

    enum StartAction: Equatable {
        case freshPair
        case useSavedKey
    }

    enum FailureAction: Equatable {
        case retryCleanGATT
        case restoreSavedKey
        case replaceSavedKey
        case broadcastOnly
    }

    enum ShortBondAction: Equatable {
        case accept
        case reread
        case failKeyExchange
    }

    static func startAction(
        hasSavedKey: Bool,
        savedKeyExhausted: Bool = false,
        explicitPairRequested: Bool = false,
        bonded: Bool = false,
        resetPending: Bool = false
    ) -> StartAction {
        guard hasSavedKey, !resetPending else { return .freshPair }
        if savedKeyExhausted, explicitPairRequested || bonded { return .freshPair }
        return .useSavedKey
    }

    static func failureAction(
        failures: Int,
        maxFailures: Int,
        usedSavedKey: Bool = false,
        bonded: Bool = false,
        freshPairAfterReset: Bool = false
    ) -> FailureAction {
        if failures < maxFailures { return .retryCleanGATT }
        if freshPairAfterReset { return .restoreSavedKey }
        if usedSavedKey, bonded { return .replaceSavedKey }
        return .broadcastOnly
    }

    static func shortBondAction(replyLength: Int, rereads: Int, maxRereads: Int) -> ShortBondAction {
        if replyLength == bondVectorLength { return .accept }
        if rereads < maxRereads { return .reread }
        return .failKeyExchange
    }
}
