import Foundation

/// 一個 Claude 帳號的用量。
struct ClaudeAccountUsage {
    /// organizationUuid——跟 plan-usage-history.json 的 `org` 是同一個值。
    var id: String
    /// 使用者取的名字；沒取就是 email。單帳號且不知道是誰時為 nil。
    var label: String?
    var email: String?
    var result: Result<ClaudeUsage, Error>
}

/// statusline wrapper 寫的「每帳號一檔」快照。
///
/// 為什麼不用各設定資料夾裡的 rate-limits.json 來分帳號：那個檔不知道自己是誰的。
/// 實測舊版 wrapper 讓所有帳號寫進同一個 ~/.claude/rate-limits.json 互相覆蓋，
/// Orca 又把它複製進每個 profile，結果個人帳號的資料夾裡躺著公司帳號的數字。
/// 所以 wrapper 在寫的當下就把登入身分一起記下來，檔名用 organizationUuid。
/// 同一個帳號從好幾個設定資料夾使用時，也自然會合併成一份。
struct ClaudeSnapshot: Decodable {
    var org: String
    var email: String?
    var rateLimits: RateLimitMirror

    private enum CodingKeys: String, CodingKey { case org, email }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        org = try values.decode(String.self, forKey: .org)
        email = try? values.decodeIfPresent(String.self, forKey: .email)
        rateLimits = try RateLimitMirror(from: decoder)
    }

    static var directory: URL {
        Override.url("AIMETER_CLAUDE_ACCOUNTS")
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/ai-meter/claude")
    }

    /// 壞掉的檔直接略過，不要讓一個帳號的壞檔拖垮其他帳號。
    static func readAll() -> [ClaudeSnapshot] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ClaudeSnapshot.self, from: $0) }
        }
    }
}

extension ClaudeCodeSource {
    /// 名稱與順序，來自設定檔，由 AppConfig.bootstrap() 填入。
    static var accounts: [AppConfig.ClaudeCode.Account] = []

    /// 每個帳號取「快照」與「桌面 App 歷史檔」之中較新的一份。
    static func readAll() -> [ClaudeAccountUsage] {
        let snapshots = ClaudeSnapshot.readAll()

        // 還沒有任何帳號快照（wrapper 沒裝或還是舊版）：維持單帳號的行為。
        guard !snapshots.isEmpty else {
            return [ClaudeAccountUsage(id: "default", label: nil, email: nil, result: Result { try readLegacy() })]
        }

        let history = (try? historyByOrg()) ?? [:]
        var found = snapshots.map { snapshot -> ClaudeAccountUsage in
            var usage = ClaudeUsage(
                fiveHour: snapshot.rateLimits.fiveHour,
                sevenDay: snapshot.rateLimits.sevenDay,
                extraUsage: nil,
                sampledAt: snapshot.rateLimits.capturedAt
            )
            if let sample = history[snapshot.org] {
                usage.extraUsage = sample.extraUsage
                if sample.sampledAt > usage.sampledAt {
                    usage.sampledAt = sample.sampledAt
                    usage.fiveHour.usedPercentage = sample.fiveHour.usedPercentage
                    usage.sevenDay.usedPercentage = sample.sevenDay.usedPercentage
                }
            }
            return ClaudeAccountUsage(
                id: snapshot.org, label: snapshot.email ?? "未命名",
                email: snapshot.email, result: .success(usage)
            )
        }
        .sorted { ($0.label ?? "") < ($1.label ?? "") }

        // 取過名字的排前面、照設定檔的順序；沒取名的用 email 接在後面，
        // 不要因為使用者還沒取名就把帳號藏起來。
        let named = accounts.map { account -> ClaudeAccountUsage in
            if let index = found.firstIndex(where: { $0.email?.lowercased() == account.email.lowercased() }) {
                var match = found.remove(at: index)
                match.label = account.label
                return match
            }
            return ClaudeAccountUsage(
                id: account.email, label: account.label, email: account.email,
                result: .failure(Failure.noSnapshot)
            )
        }
        return named + found
    }
}
