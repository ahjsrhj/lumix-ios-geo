import Combine
import Foundation

struct EventLogEntry: Identifiable, Codable, Equatable {
    enum Level: String, Codable, CaseIterable {
        case debug
        case info
        case warning
        case error

        var displayName: String {
            switch self {
            case .debug:
                return "调试"
            case .info:
                return "信息"
            case .warning:
                return "警告"
            case .error:
                return "错误"
            }
        }
    }

    let id: UUID
    let date: Date
    let level: Level
    let category: String
    let message: String
}

@MainActor
final class EventLogStore: ObservableObject {
    static let maximumEntries = 200

    @Published private(set) var entries: [EventLogEntry] = []

    private let defaults: UserDefaults
    private let storageKey = "lumixgeo.eventLog"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    func log(
        _ message: String,
        level: EventLogEntry.Level = .info,
        category: String = "App"
    ) {
        let entry = EventLogEntry(
            id: UUID(),
            date: Date(),
            level: level,
            category: category,
            message: message
        )
        entries.append(entry)
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
        persist()
    }

    func clear() {
        entries.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    var exportText: String {
        let header = "Lumix Geo 诊断日志\n导出时间: \(Self.formatter.string(from: Date()))\n"
        let lines = entries.map { entry in
            [
                Self.formatter.string(from: entry.date),
                entry.level.displayName,
                entry.category,
                entry.message
            ].joined(separator: " | ")
        }
        return ([header] + lines).joined(separator: "\n")
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode([EventLogEntry].self, from: data) else {
            return
        }
        entries = Array(stored.suffix(Self.maximumEntries))
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else {
            return
        }
        defaults.set(data, forKey: storageKey)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}
