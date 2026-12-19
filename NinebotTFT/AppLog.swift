import Foundation
import Combine

@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()

    struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
        let isError: Bool
    }

    @Published private(set) var entries: [Entry] = []

    private static let df: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ text: String, isError: Bool = false) {
        let stamp = AppLog.df.string(from: Date())
        entries.append(Entry(time: Date(), text: "[\(stamp)] \(text)", isError: isError))
        if entries.count > 800 {
            entries.removeFirst(entries.count - 800)
        }
    }

    func clear() {
        entries.removeAll()
    }

    var joinedText: String {
        entries.map { $0.text }.joined(separator: "\n")
    }
}

func nbLog(_ text: String, isError: Bool = false) {
    Task { @MainActor in
        AppLog.shared.add(text, isError: isError)
    }
}
