import Foundation

struct FinderCopySettings: Codable, Equatable {
    var copyAsPath = true
    var copyAsURL = true

    static var storageURL: URL? {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "C2ST85FPYU.com.pulsebar.PulseBar")
        return container?.appendingPathComponent("FinderCopySettings.plist")
    }

    static func load(from url: URL?) -> Self {
        guard let url, let data = try? Data(contentsOf: url),
              let settings = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    func save(to url: URL) throws {
        try PropertyListEncoder().encode(self).write(to: url, options: .atomic)
    }
}
