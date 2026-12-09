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

    /// 出现过的全部日志分类（用于诊断页筛选）。
    var categories: [String] {
        Array(Set(entries.map(\.category))).sorted()
    }

    /// 按分类 / 级别筛选（`nil` 表示不过滤）。
    func filtered(
        category: String? = nil,
        minimumLevel: EventLogEntry.Level? = nil
    ) -> [EventLogEntry] {
        entries.filter { entry in
            if let category, entry.category != category {
                return false
            }
            if let minimumLevel {
                let order: [EventLogEntry.Level] = [.debug, .info, .warning, .error]
                guard let entryIndex = order.firstIndex(of: entry.level),
                      let minimumIndex = order.firstIndex(of: minimumLevel) else {
                    return true
                }
                return entryIndex >= minimumIndex
            }
            return true
        }
    }

    var exportText: String {
        let header = """
        Lumix Geo 诊断日志
        版本: \(Self.appVersionText)
        导出时间: \(Self.formatter.string(from: Date()))
        条目数: \(entries.count)/\(Self.maximumEntries)
        分类: \(categories.joined(separator: ", "))
        时间格式: yyyy-MM-dd HH:mm:ss.SSS（本地时区）
        字段: 时间 | 级别 | 分类 | 内容
        """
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

    /// 导出头部使用的版本标识：`营销版本 (构建号)`。
    ///
    /// 排查真机问题时必须先确认跑的是哪个包，否则日志里的行为对不上代码，
    /// 很容易把「旧包的表现」误判成「修复无效」。
    private static var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = info?["CFBundleVersion"] as? String ?? "未知"
        return "\(marketing) (\(build))"
    }
}
