import Foundation

/// 使用者設定。
///
/// 存在的理由：金鑰位置、帳號標籤、要開哪些來源，這些都是**資料**，
/// 但原本活在 Swift 程式碼裡。搬出來之後別人才可能裝得起來——
/// 否則他 clone 下去第一件事就是要改 source code。
struct AppConfig: Codable {
    var openRouter = OpenRouter()
    var claudeCode = ClaudeCode()
    var codex = Toggle()
    var higgsfield = Higgsfield()

    struct Toggle: Codable {
        var enabled = true
    }

    struct ClaudeCode: Codable {
        var enabled = true
        /// 幫帳號取名字，也決定顯示順序。沒列到的帳號照樣顯示，名稱用 email。
        var accounts: [Account] = []

        struct Account: Codable {
            var label: String
            var email: String
        }

        init() {}

        /// 理由同 Higgsfield：舊設定檔沒有 accounts，不能因此讓整份設定解析失敗。
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            accounts = try values.decodeIfPresent([Account].self, forKey: .accounts) ?? []
        }
    }

    struct OpenRouter: Codable {
        var enabled = true
        /// 讀金鑰的 .env 檔。之所以指向別的檔而不是把金鑰抄進來，
        /// 是為了不要讓同一把金鑰在硬碟上出現兩份。
        var envFile = "~/.config/ai-meter/openrouter.env"
        var accounts: [Account] = [Account(label: "個人", envKey: "OPENROUTER_MGMT_A")]

        struct Account: Codable {
            var label: String
            var envKey: String
        }
    }

    struct Higgsfield: Codable {
        var enabled = true
        var accounts: [Account] = [Account(label: "Credits")]

        struct Account: Codable {
            var label: String
            /// CLI 一次只記一組登入，多帳號靠各自的憑證檔分開。
            /// 不填就用 CLI 的預設位置。
            var credentialsFile: String?
            /// 警戒值。方案大小差很多，共用一組門檻的話小方案會永遠亮紅燈。
            var warning: Double?
            var critical: Double?
        }

        init() {}

        /// 舊設定檔只有 enabled。自動合成的 decoder 遇到缺欄位會讓**整份**設定
        /// 解析失敗、退回預設值，連 OpenRouter 的帳號都會跟著消失。
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            let listed = try values.decodeIfPresent([Account].self, forKey: .accounts) ?? []
            if !listed.isEmpty { accounts = listed }
        }
    }

    // MARK: 位置

    static var path: URL {
        Override.url("AIMETER_CONFIG")
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".config/ai-meter/config.json")
    }

    // MARK: 讀寫

    /// 載入設定並套用到各 provider。
    ///
    /// UI、--setup、--probe 是三個各自獨立的進入點，三邊都得先做這件事——
    /// 少做的那一邊會拿著預設值跑，然後回報一個跟實際不符的結果。
    @discardableResult
    static func bootstrap() -> AppConfig {
        let config = load()
        config.apply()
        return config
    }

    func apply() {
        let config = self
        OpenRouterSource.config = config.openRouter
        HiggsfieldSource.accounts = config.higgsfield.accounts
        ClaudeCodeSource.accounts = config.claudeCode.accounts
    }

    /// 讀不到或壞掉都不是致命錯誤——用偵測到的預設值跑，
    /// 因為「設定檔有問題」不該讓整個工具開不起來。
    static func load() -> AppConfig {
        (try? loadStrict()) ?? detected()
    }

    /// 檔案壞掉時丟錯而不是給預設值。要把設定寫回去之前一定要走這條——
    /// 拿預設值覆寫一個只是少了逗號的檔案，會把使用者的帳號清單整個洗掉。
    static func loadStrict() throws -> AppConfig {
        try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: path))
    }

    static var fileExists: Bool {
        FileManager.default.fileExists(atPath: path.path(percentEncoded: false))
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        let url = Self.path
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(self).write(to: url)
    }

    // MARK: 自動偵測

    /// 首次啟動時依「這台機器上實際裝了什麼」決定預設開哪些。
    ///
    /// 沒裝 ≠ 壞掉。同事沒裝 Higgsfield 卻看到一格紅字錯誤，那是錯的訊息——
    /// 該有的行為是那一格根本不存在。
    static func detected() -> AppConfig {
        var config = AppConfig()
        config.claudeCode.enabled = FileManager.default.fileExists(
            atPath: ClaudeCodeSource.path.path(percentEncoded: false)
        )
        config.codex.enabled = CodexSource.candidatePaths.contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        config.higgsfield.enabled = HiggsfieldSource.candidatePaths.contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        // OpenRouter 沒有「裝了沒」可以偵測，只能看金鑰檔在不在。
        config.openRouter.enabled = FileManager.default.fileExists(
            atPath: (config.openRouter.envFile as NSString).expandingTildeInPath
        )
        return config
    }

    /// 偵測結果的人話版本，給 `make setup` 印出來。
    static func detectionReport() -> [(name: String, found: Bool, where_: String)] {
        let fm = FileManager.default
        let codex = CodexSource.candidatePaths.first { fm.isExecutableFile(atPath: $0) }
        let higgsfield = HiggsfieldSource.candidatePaths.first { fm.isExecutableFile(atPath: $0) }
        let claudePath = ClaudeCodeSource.path.path(percentEncoded: false)
        let envPath = OpenRouterSource.envPath.path(percentEncoded: false)

        return [
            ("Claude Code", fm.fileExists(atPath: claudePath), claudePath),
            ("ChatGPT · Codex", codex != nil, codex ?? CodexSource.candidatePaths[0]),
            ("Higgsfield", higgsfield != nil, higgsfield ?? HiggsfieldSource.candidatePaths[0]),
            ("OpenRouter", fm.fileExists(atPath: envPath), envPath),
        ]
    }
}
