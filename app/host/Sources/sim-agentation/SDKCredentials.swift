import Foundation
import SimBridge

struct SDKCredentials {
    let request: String
    let response: String

    static var directories: [String] {
        #if os(Linux)
        X86Sim.phones().map { Path.join($0.directory, "data/Library/Caches/sim-agentation/sdk") }
        #else
        [Path.join(Config.cacheDirectory, "sdk")]
        #endif
    }

    static func newest(port: Int, in directories: [String]) -> SDKCredentials? {
        let published = directories.compactMap { directory -> (file: String, date: Date)? in
            let file = Path.join(directory, "\(port).json")
            let attributes = try? FileManager.default.attributesOfItem(atPath: file)
            return (attributes?[.modificationDate] as? Date).map { (file, $0) }
        }
        guard let file = published.max(by: { $0.date < $1.date })?.file,
              let data = FileManager.default.contents(atPath: file),
              let json = try? JSON.parse(data),
              let request = json["request"]?.stringValue, let response = json["response"]?.stringValue
        else { return nil }
        return SDKCredentials(request: request, response: response)
    }
}
