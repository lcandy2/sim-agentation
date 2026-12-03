#if os(Linux)
import Foundation

// The same device list as the macOS Simulators.swift, over x86Sim's phones
// (see X86Sim.swift): agent-sim boots and shuts them down, and a phone's
// UDID is the one its sim.env gives it.

public struct SimulatorDevice: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case creating = "Creating", shutdown = "Shutdown", booting = "Booting"
        case booted = "Booted", shuttingDown = "Shutting Down"
    }

    public let udid: String
    public let name: String
    public let runtime: String          // "iOS 27.2"
    public let state: State
    public let deviceType: String       // model identifier, "iPhone18,1"
}

public enum SimulatorError: Error, CustomStringConvertible {
    case notFound(String)
    case command(String)

    public var description: String {
        switch self {
        case .notFound(let udid): "no simulator with udid \(udid)"
        case .command(let message): message
        }
    }
}

public final class Simulators: @unchecked Sendable {
    public static let shared = Simulators()

    private init() {}

    public func all() -> [SimulatorDevice] {
        let running = X86Sim.running()
        return X86Sim.phones().map { record($0, running: running) }
    }

    public func find(_ udid: String) -> SimulatorDevice? {
        guard let phone = X86Sim.phone(udid: udid) else { return nil }
        return record(phone, running: X86Sim.running())
    }

    /// The phone behind a UDID, for the screen, input and accessibility.
    public func phone(_ udid: String) throws -> X86SimPhone {
        guard let phone = X86Sim.phone(udid: udid) else { throw SimulatorError.notFound(udid) }
        return phone
    }

    public func boot(_ udid: String) throws {
        try X86Sim.agentSim(["up", "-d", try phone(udid).name])
    }

    public func shutdown(_ udid: String) throws {
        try X86Sim.agentSim(["down", "-d", try phone(udid).name])
    }

    /// Puts text on the phone's pasteboard.
    public func copyToPasteboard(_ udid: String, text: String) throws {
        try X86Sim.agentSim(["clipboard", "-d", try phone(udid).name, text])
    }

    private func record(_ phone: X86SimPhone, running: Set<String>) -> SimulatorDevice {
        SimulatorDevice(
            udid: phone.udid,
            name: phone.name,
            runtime: phone.runtimeVersion.isEmpty ? "iOS" : "iOS \(phone.runtimeVersion)",
            state: running.contains(phone.name) ? .booted : .shutdown,
            deviceType: phone.modelIdentifier
        )
    }
}
#endif
