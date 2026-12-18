import Foundation

struct HiggsfieldStatus {
    /// 後端會回小數（實測 3028.12）。宣告成 Int 的話整份 JSON 解不開，
    /// 而失敗長得跟憑證過期一樣——請不要為了「反正顯示成整數」再改回去。
    var credits: Double
    var plan: String
    var email: String
}

/// Higgsfield credits。
///
/// 官方 API docs 只有送件 / 查狀態 / 取消，沒有餘額端點；但本機裝的 CLI
/// (@higgsfield/cli) 有 `account status --json`，直接吐 {credits, email, subscription_plan_type}。
///
/// 用絕對路徑而不是靠 PATH：從 LaunchAgent 啟動時 PATH 只有系統預設值，找不到 Homebrew。
enum HiggsfieldSource {
    typealias Account = AppConfig.Higgsfield.Account

    /// 來自設定檔，由 AppConfig.bootstrap() 填入。
    static var accounts: [Account] = AppConfig.Higgsfield().accounts

    static var candidatePaths: [String] {
        if let override = Override.path("AIMETER_HIGGSFIELD_BIN") { return [override] }
        return [
            "/opt/homebrew/bin/higgsfield",
            "/usr/local/bin/higgsfield",
        ] + nvmPaths
    }

    /// nvm 把每個 node 版本裝進自己的目錄，全域 npm 套件也跟著版本走
    ///（`~/.nvm/versions/node/<版本>/bin`）。所以升一次 node 或重裝一次 CLI，
    /// 絕對路徑就換了一個——寫死路徑會在每次升版後再壞一次，
    /// 而且症狀是「找不到 CLI」，看起來像沒裝，於是被叫去重裝一個明明還在的東西。
    ///
    /// 這裡改成掃目錄，版本號由新到舊排序（先試最可能正在用的那一個）。
    private static var nvmPaths: [String] {
        let root = "\(NSHomeDirectory())/.nvm/versions/node"
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: root) else { return [] }
        return versions
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(root)/\($0)/bin/higgsfield" }
    }

    enum Failure: LocalizedError {
        case notInstalled
        /// PATH 上找不到 node。這支 CLI 是 Node 腳本，沒有 node 就跑不起來——
        /// 跟憑證過期同樣必須分開講，不然使用者會去重登一個根本沒壞的帳號。
        case missingRuntime
        /// 服務層沒回應。實測這支 CLI 大約每五次會抖一次，
        /// 跟憑證過期必須分開講——不然使用者會被叫去重登一個根本沒壞的帳號。
        case unreachable
        case commandFailed(status: Int32, output: String, login: String)
        /// 這個帳號的憑證檔不存在。CLI 對「沒登入」印的訊息跟網路抖動一模一樣
        ///（`request failed (no response received)`），只看文字分不出來。
        case notLoggedIn(login: String)
        /// 登入了但沒選 workspace，或選到別的帳號的 workspace。
        case noWorkspace(command: String)
        /// CLI 正常結束（exit 0）卻吐出解不開的東西——那是輸出格式變了，不是憑證問題。
        /// 帶上實際輸出，下次格式再變時看訊息就知道變成什麼樣，不用再翻一次原始碼。
        case badOutput(output: String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "找不到 higgsfield CLI"
            case .missingRuntime:
                return "執行 higgsfield 需要的 node 找不到"
            case .unreachable:
                return "Higgsfield 服務暫時無回應"
            case .notLoggedIn:
                return "這個帳號還沒登入"
            case .noWorkspace:
                return "這個帳號還沒選 workspace"
            case .commandFailed(let status, let output, _):
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "CLI 以狀態碼 \(status) 結束" : String(trimmed.prefix(160))
            case .badOutput(let output):
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty
                    ? "CLI 沒有輸出"
                    : "CLI 輸出不是預期的 JSON：\(String(trimmed.prefix(120)))"
            }
        }

        /// 憑證過期跟餘額歸零在畫面上長得一樣，但意思完全相反——
        /// 所以失敗時一定要給出可執行的下一步，不能只顯示 0。
        var hint: String? {
            switch self {
            case .notInstalled:
                return "npm i -g @higgsfield/cli"
            case .missingRuntime:
                return "把 node 所在的 bin 目錄加進 PATH，或重裝 CLI 讓它與 node 同目錄"
            case .unreachable:
                return nil          // 自己會好，不要叫人去做任何事
            case .commandFailed(_, _, let login):
                return "憑證可能過期了，跑 \(login)"
            case .notLoggedIn(let login):
                return login
            case .noWorkspace(let command):
                return command
            case .badOutput:
                // 這裡曾經也叫人去重登。但 exit 0 代表 CLI 跟後端談成了，
                // 憑證是好的——把人送去 auth login 只會浪費一輪。
                return "CLI 的輸出格式變了，需要更新這支工具"
            }
        }

        /// 這種錯誤下次再試就好，不值得驚動使用者。
        var isTransient: Bool {
            if case .unreachable = self { return true }
            return false
        }
    }

    /// 這支 CLI 是 Node 腳本（shebang `#!/usr/bin/env node`），所以跑它需要 PATH 上有 node。
    ///
    /// 從終端機執行沒問題，但 app 由 Finder 或 LaunchAgent 啟動時 PATH 只有系統最小預設值，
    /// `env node` 就會失敗。這也是為什麼 `make probe` 過了不代表 app 沒事——
    /// probe 繼承的是你 shell 的 PATH，app 沒有。
    ///
    /// 解法：沿著符號連結一層一層走，把每一層所在的目錄都加進 PATH。
    /// npm 安裝的 CLI 幾乎都跟執行它的 node 放在同一個 bin 目錄
    ///（這台機器上 higgsfield 與 node 都在 ~/.nvm/versions/node/<版本>/bin）。
    private static func searchPath(for executable: String) -> String {
        var dirs: [String] = []
        var current = executable

        for _ in 0..<8 {                       // 上限只是避免壞掉的循環連結
            let dir = (current as NSString).deletingLastPathComponent
            if !dir.isEmpty, !dirs.contains(dir) { dirs.append(dir) }

            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current)
            else { break }
            current = target.hasPrefix("/")
                ? target
                : (dir as NSString).appendingPathComponent(target)
        }

        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        if let inherited = ProcessInfo.processInfo.environment["PATH"] { dirs.append(inherited) }
        return dirs.joined(separator: ":")
    }

    /// `env: node: No such file or directory`
    private static let runtimeMarkers = [
        "env: node",
        "node: No such file",
        "env: node:",
    ]

    private static let workspaceMarkers = [
        "No workspace selected",
        "workspace_membership_required",
    ]

    /// 實測看到的抖動訊息長這樣：`Error: request failed (no response received)`
    private static let transientMarkers = [
        "no response received",
        "request failed",
        "timeout",
        "connection reset",
        "EAI_AGAIN",
    ]

    private struct Payload: Decodable {
        var credits: Double
        var email: String
        var subscription_plan_type: String
    }

    /// CLI 對後端的呼叫會偶發失敗（實測 5 次中 1 次），所以短時間內重試幾次，
    /// 免得一次抖動就讓面板上的數字消失。
    static func fetch(_ account: Account, attempts: Int = 3) async throws -> HiggsfieldStatus {
        var lastError: Error = Failure.unreachable
        for attempt in 1...max(attempts, 1) {
            do {
                return try runOnce(account)
            } catch let error as Failure where error.isTransient {
                lastError = error
                if attempt < attempts { try? await Task.sleep(for: .seconds(2)) }
            }
        }
        throw lastError
    }

    /// 一個帳號掛掉不該把另一個也拖下水，所以逐帳號回傳成敗。順序照設定檔。
    /// 同時跑：一個帳號在重試時，另一個不必跟著等。
    ///
    /// ⚠️ 不要改成 withTaskGroup 回傳 (index, result)。實測 Swift 6.4.4 的 release
    /// 最佳化會讓成功路徑的 index 錯掉（debug 正常），兩個帳號的餘額會隨機對調。
    /// 現在帳號跟它的 Task 成對留在外面，配對完全不經過並行工作。
    static func fetchAll() async -> [(account: Account, result: Result<HiggsfieldStatus, Error>)] {
        let running = accounts.map { account in
            (account: account, task: Task { try await fetch(account) })
        }
        var out: [(account: Account, result: Result<HiggsfieldStatus, Error>)] = []
        for entry in running {
            out.append((entry.account, await entry.task.result))
        }
        return out
    }

    // MARK: 帳號切換

    /// 讓 CLI 改用這個帳號的登入。
    ///
    /// 兩個變數要一起換：config.json 存著目前選的 workspace，共用的話
    /// 第二個帳號會拿第一個帳號的 workspace 去查，被 `workspace_membership_required` 擋下。
    private static func environment(for account: Account) -> [String: String] {
        guard let file = account.credentialsFile else { return [:] }
        let path = (file as NSString).expandingTildeInPath
        let dir = (path as NSString).deletingLastPathComponent
        return [
            "HIGGSFIELD_CREDENTIALS_PATH": path,
            "HIGGSFIELD_CONFIG_PATH": (dir as NSString).appendingPathComponent("config.json"),
        ]
    }

    /// 給使用者照抄的指令。一定要帶上帳號的環境變數——少了它，
    /// 照著登入會蓋掉預設帳號的憑證。
    private static func command(_ arguments: String, for account: Account) -> String {
        let prefix = environment(for: account).sorted { $0.key > $1.key }
            .map { "\($0.key)='\($0.value)' " }
            .joined()
        return "\(prefix)higgsfield \(arguments)"
    }

    private static func hasCredentials(_ account: Account) -> Bool {
        let path = environment(for: account)["HIGGSFIELD_CREDENTIALS_PATH"]
            ?? Override.path("HIGGSFIELD_CREDENTIALS_PATH")
            ?? "\(NSHomeDirectory())/.config/higgsfield/credentials.json"
        return FileManager.default.fileExists(atPath: path)
    }

    private static func runOnce(_ account: Account) throws -> HiggsfieldStatus {
        guard let executable = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw Failure.notInstalled
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["account", "status", "--json"]
        process.environment = ProcessInfo.processInfo.environment
            .merging(["PATH": searchPath(for: executable)]) { _, new in new }
            .merging(environment(for: account)) { _, new in new }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()

        // 先讀完再 wait，避免 pipe 緩衝滿了互相卡死。
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            // 這支 CLI 把錯誤印在哪一條管線並不固定，兩條都看。
            let stderrText = String(data: errData, encoding: .utf8) ?? ""
            let stdoutText = String(data: outData, encoding: .utf8) ?? ""
            let combined = stderrText.isEmpty ? stdoutText : stderrText

            if Self.runtimeMarkers.contains(where: { combined.localizedCaseInsensitiveContains($0) }) {
                throw Failure.missingRuntime
            }
            if !hasCredentials(account) {
                throw Failure.notLoggedIn(login: command("auth login", for: account))
            }
            if Self.workspaceMarkers.contains(where: { combined.localizedCaseInsensitiveContains($0) }) {
                throw Failure.noWorkspace(
                    command: "先跑 \(command("workspace list", for: account))，再用 workspace set <id> 選一個"
                )
            }
            if Self.transientMarkers.contains(where: { combined.localizedCaseInsensitiveContains($0) }) {
                throw Failure.unreachable
            }
            throw Failure.commandFailed(
                status: process.terminationStatus, output: combined,
                login: command("auth login", for: account)
            )
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: outData) else {
            throw Failure.badOutput(output: String(data: outData, encoding: .utf8) ?? "")
        }

        return HiggsfieldStatus(
            credits: payload.credits,
            plan: payload.subscription_plan_type,
            email: payload.email
        )
    }
}
