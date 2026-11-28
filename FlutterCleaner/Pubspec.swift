import Foundation
import Yams

struct Pubspec {
    private let document: Node

    init(at url: URL) throws {
        let yaml = try String(contentsOf: url, encoding: .utf8)
        guard let document = try Yams.compose(yaml: yaml), document.mapping != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.document = document
    }

    var usesFlutter: Bool {
        for key in ["dependencies", "dev_dependencies", "dependency_overrides"] {
            if let dependencies = document[key]?.mapping,
               dependencies.contains(where: { $0.value["sdk"]?.string == "flutter" }) {
                return true
            }
        }
        return false
    }

    func matchesHostedDirectory(_ folder: String) -> Bool {
        let parts = folder.split(separator: "-", maxSplits: 1)
        return parts.count == 2 && document["name"]?.string == String(parts[0])
            && document["version"]?.string == String(parts[1])
    }
}
