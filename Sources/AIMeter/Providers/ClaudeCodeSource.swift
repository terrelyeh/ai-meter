import Foundation

/// Claude 訂閱額度。
///
/// 資料來自 Claude 桌面 App 寫的 plan-usage-history.json，格式：
///   { version: 2, samples: [ { t: <epoch ms>, org: <uuid>, u: { fh, sd, xu } } ] }
/// fh = 五小時窗用量 %、sd = 七天用量 %、xu = 超額用量 %（沒超額時通常整個欄位不存在）。
///
/// 刻意不去解析 ~/.claude/projects 底下那 1.3 GB 的 jsonl：那條路要做增量 tail
/// 加上依 message.id 去重（同一次回應會重複寫約 3.2 倍），換來的只是花費推估，
/// 而訂閱制真正可行動的數字是這裡的百分比。
struct ClaudeUsage {
    var fiveHour: RateLimitWindow
    var sevenDay: RateLimitWindow
    var extraUsage: Int?
    var sampledAt: Date

    /// 這個檔只在 Claude 桌面 App 執行時才更新，所以「檔案有讀到」不等於「數字是現在的」。
    var age: TimeInterval { Date().timeIntervalSince(sampledAt) }
    var isStale: Bool { age > 15 * 60 }

    /// 取樣之後額度已經重置過了：手上的百分比屬於上一個視窗，不能再當現況顯示。
    func isOutdated(_ window: RateLimitWindow) -> Bool {
        guard let resetsAt = window.resetsAt else { return false }
        return resetsAt <= Date() && sampledAt < resetsAt
    }
}

enum ClaudeCodeSource {
    /// 可用 AIMETER_CLAUDE_HISTORY 覆寫，方便測壞掉的情況而不用去動真的檔案。
    static var path: URL {
        Override.url("AIMETER_CLAUDE_HISTORY")
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/Claude/plan-usage-history.json")
    }

    enum Failure: LocalizedError {
        case missingFile
        case malformed
        case empty
        case noSnapshot

        var errorDescription: String? {
            switch self {
            case .missingFile:
                return "找不到 plan-usage-history.json"
            case .malformed:
                return "plan-usage-history.json 格式不符預期"
            case .empty:
                return "檔案裡沒有任何用量樣本"
            case .noSnapshot:
                return "還沒有這個帳號的用量資料"
            }
        }

        var hint: String? {
            switch self {
            case .missingFile:
                return "這個檔由 Claude 桌面 App 產生，先開一次 Claude.app"
            case .malformed:
                // 這個檔的格式是 Claude 桌面 App 的內部實作，沒有相容性承諾，
                // 改版改掉是完全可能的事。講清楚比讓人以為自己弄壞了好。
                return "可能是 Claude.app 改了格式，需要更新這支工具"
            case .empty:
                return nil
            case .noSnapshot:
                return "在終端機用這個帳號開 Claude Code 講一句話就會出現"
            }
        }
    }

    private struct Payload: Decodable {
        struct Sample: Decodable {
            struct Usage: Decodable {
                var fh: Int?
                var sd: Int?
                var xu: Int?
            }
            var t: Double
            var org: String?
            var u: Usage
        }
        var samples: [Sample]
    }

    /// 只在檔案 mtime 變動時重新解析——檔案 412 KB、每 5 分鐘才多一筆，
    /// 每 60 秒重解一次是白費力氣。
    private static var cache: (mtime: Date, byOrg: [String: ClaudeUsage])?

    /// 每個 org 最新的一筆樣本。這個檔只有桌面 App 登入過的帳號。
    static func historyByOrg() throws -> [String: ClaudeUsage] {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path.path(percentEncoded: false))
        guard let attrs, let mtime = attrs[.modificationDate] as? Date else {
            throw Failure.missingFile
        }
        if let cache, cache.mtime == mtime { return cache.byOrg }

        guard let data = try? Data(contentsOf: path),
              let payload = try? JSONDecoder().decode(Payload.self, from: data)
        else {
            throw Failure.malformed
        }

        var byOrg: [String: ClaudeUsage] = [:]
        for sample in payload.samples {
            let org = sample.org ?? ""
            let sampledAt = Date(timeIntervalSince1970: sample.t / 1000)
            // 理論上是時序寫入的，但拿最大的 t 比拿最後一筆穩。
            if let seen = byOrg[org], seen.sampledAt >= sampledAt { continue }
            byOrg[org] = ClaudeUsage(
                fiveHour: RateLimitWindow(usedPercentage: Double(sample.u.fh ?? 0)),
                sevenDay: RateLimitWindow(usedPercentage: Double(sample.u.sd ?? 0)),
                extraUsage: sample.u.xu,
                sampledAt: sampledAt
            )
        }
        cache = (mtime, byOrg)
        return byOrg
    }

    /// 沒有帳號快照時的讀法：歷史檔最新一筆的百分比，加上共用鏡射檔的重置時間。
    static func readLegacy() throws -> ClaudeUsage {
        guard var usage = try historyByOrg().values.max(by: { $0.sampledAt < $1.sampledAt })
        else { throw Failure.empty }
        let mirror = ClaudeRateLimitMirror.read()
        usage.fiveHour.resetsAt = mirror?.fiveHour.resetsAt
        usage.sevenDay.resetsAt = mirror?.sevenDay.resetsAt
        return usage
    }
}
