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

    func request() async -> Outcome {
        #if os(macOS)
        guard !asking else { return .busy }
        asking = true
        defer { asking = false }

        var consoleUser: uid_t = 0
        let ownerIsAtTheMac = SCDynamicStoreCopyConsoleUser(nil, &consoleUser, nil) != nil && consoleUser == owner
        guard ownerIsAtTheMac else { return .approved }

        nonisolated(unsafe) let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            if problem?.code == LAError.passcodeNotSet.rawValue { return .approved }
            return .unavailable(problem?.localizedDescription ?? "unknown reason")
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(60))
            context.invalidate()
        }
        defer { deadline.cancel() }
        do {
            let approved = try await context.evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: "show the password that signs in to its page"
            )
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
}
