import Foundation
#if os(macOS)
import LocalAuthentication
import SystemConfiguration
#endif

actor PairingApproval {
    enum Outcome: Sendable {
        case approved, declined, busy
        case unavailable(String)
    }

    private let owner: uid_t
    private var asking = false

    init(owner: uid_t) {
        self.owner = owner
    }

    func request(reason: String) async -> Outcome {
        #if os(macOS)
        guard !asking else { return .busy }
        asking = true
        defer { asking = false }

        guard ownerIsAtTheMac else { return .approved }

        nonisolated(unsafe) let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            if problem?.code == LAError.passcodeNotSet.rawValue { return .approved }
            return .unavailable(problem?.localizedDescription ?? "unknown reason")
        }
        let deadline = Self.expire(context)
        defer { deadline.cancel() }
        do {
            let approved = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return approved ? .approved : .declined
        } catch let error as LAError where error.code == .notInteractive {
            return .unavailable(error.localizedDescription)
        } catch {
            return .declined
        }
        #else
        return .approved
        #endif
    }

    #if os(macOS)
    enum Signing: Sendable {
        case signed(ApprovalSignature)
        case refused(Outcome)
    }

    func sign(_ message: Data, reason: String) async -> Signing {
        guard !asking else { return .refused(.busy) }
        asking = true
        defer { asking = false }

        guard ownerIsAtTheMac else { return .refused(.unavailable("nobody is signed in at its screen")) }

        nonisolated(unsafe) let context = LAContext()
        context.localizedReason = reason
        let deadline = Self.expire(context)
        defer { deadline.cancel() }
        do {
            return .signed(try await blocking { try ApprovalSignature.byUser(for: message, with: context) })
        } catch let error as ApprovalSignature.Unavailable {
            return .refused(.unavailable(error.description))
        } catch let error as LAError where error.code == .notInteractive || error.code == .passcodeNotSet {
            return .refused(.unavailable(error.localizedDescription))
        } catch {
            return .refused(.declined)
        }
    }

    private var ownerIsAtTheMac: Bool {
        var consoleUser: uid_t = 0
        return SCDynamicStoreCopyConsoleUser(nil, &consoleUser, nil) != nil && consoleUser == owner
    }

    private static func expire(_ context: LAContext) -> Task<Void, any Error> {
        nonisolated(unsafe) let context = context
        return Task {
            try await Task.sleep(for: .seconds(60))
            context.invalidate()
        }
    }
    #endif
}
