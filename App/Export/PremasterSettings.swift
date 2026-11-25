import Foundation
import TapeCore

extension PremasterOptions {
    private static let key = "premasterOptions"
    private static let folderKey = "premasterFolder"

    /// The options of the last pre-master export, or the defaults.
    static var remembered: PremasterOptions {
        guard let data = UserDefaults.standard.data(forKey: key),
              let options = try? JSONDecoder().decode(PremasterOptions.self, from: data) else { return PremasterOptions() }
        return options
    }

    func remember() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Where the last pre-master export went.
    static var rememberedFolder: URL? {
        get { UserDefaults.standard.string(forKey: folderKey).map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: folderKey) }
    }
}
