import AppKit
import SwiftUI

@main
struct DeepseekWebAPIApp: App {
    @StateObject private var service = ServiceController()
    var body: some Scene {
        MenuBarExtra { MenuPanel(service: service) } label: {
            Image(systemName: service.menuBarSymbol)
        }.menuBarExtraStyle(.window)
    }
}

@MainActor
final class ServiceController: ObservableObject {
    @Published var isRunning = false
    @Published var isReady = false
    @Published var isOwnedProcess = false
    @Published var statusText = "正在检查服务…"
    @Published var logText = ""
    @Published var authInProgress = false
    @Published var authStep = 0
    @Published var authMessage = ""
    @Published var accounts: [AccountFile] = []
    @Published var activeAccountPath = UserDefaults.standard.string(forKey: "activeAccountPath") ?? ""
    @Published var port = UserDefaults.standard.integer(forKey: "servicePort") == 0 ? 9655 : UserDefaults.standard.integer(forKey: "servicePort")
    @Published var autoStart = UserDefaults.standard.bool(forKey: "autoStartService")
    @Published var stopOnQuit = UserDefaults.standard.object(forKey: "stopOnQuit") as? Bool ?? true
    private var process: Process?
    private var authProcess: Process?
    private var authInput: Pipe?
    private var authOutputBuffer = ""
    private var pendingAccountPath = ""
    private var pollTask: Task<Void, Never>?
    private var terminationObserver: NSObjectProtocol?
    let projectRoot: URL
    let nodePath: String

    init() {
        guard let root = Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String else { fatalError("Missing project path") }
        projectRoot = URL(fileURLWithPath: root, isDirectory: true)
        let bundledNode = Bundle.main.object(forInfoDictionaryKey: "NodePath") as? String ?? ""
        nodePath = Self.resolveNodePath(preferred: bundledNode)
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownManagedServerSynchronously() }
        }
        refreshAccounts()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        if autoStart { start() }
    }
    deinit {
        pollTask?.cancel()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }
    var menuBarSymbol: String { isReady ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle" }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private static func resolveNodePath(preferred: String) -> String {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: preferred) { return preferred }
        var candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        let nvm = fm.homeDirectoryForCurrentUser.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil) {
            candidates = versions.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
                .map { $0.appendingPathComponent("bin/node").path } + candidates
        }
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) }) ?? preferred
    }

    func refreshAccounts() {
        let fm = FileManager.default
        var found: [AccountFile] = []
        let legacy = projectRoot.appendingPathComponent("deepseek-auth.json")
        if fm.fileExists(atPath: legacy.path) {
            let valid = hasValidAuthFile(legacy.path)
            found.append(AccountFile(name: valid ? "DeepSeek 一号账号" : "DeepSeek 一号账号（需重新登录）", path: legacy.path, isValid: valid))
        }
        let directory = projectRoot.appendingPathComponent("data/accounts", isDirectory: true)
        if let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files.filter({ $0.pathExtension.lowercased() == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let valid = hasValidAuthFile(file.path)
                let baseName = file.deletingPathExtension().lastPathComponent
                found.append(AccountFile(name: valid ? baseName : "\(baseName)（需重新登录）", path: file.path, isValid: valid))
            }
        }
        accounts = found
        if !accounts.contains(where: { $0.path == activeAccountPath }) {
            activeAccountPath = accounts.first?.path ?? ""
            UserDefaults.standard.set(activeAccountPath, forKey: "activeAccountPath")
        }
    }

    func selectAccount(_ path: String) {
        activeAccountPath = path
        UserDefaults.standard.set(path, forKey: "activeAccountPath")
        if isOwnedProcess { restart() }
        else if isRunning { statusText = "账号已选定；当前 API 由其他进程管理，请先停止原进程，再从此菜单启动以应用切换。" }
    }

    func deleteSelectedAccount() {
        guard !authInProgress,
              let account = accounts.first(where: { $0.path == activeAccountPath }) else { return }
        let legacyPath = projectRoot.appendingPathComponent("deepseek-auth.json").standardizedFileURL.path
        let accountsDirectory = projectRoot.appendingPathComponent("data/accounts", isDirectory: true).standardizedFileURL.path
        let target = URL(fileURLWithPath: account.path).standardizedFileURL
        let isManagedPath = target.path == legacyPath ||
            (target.deletingLastPathComponent().path == accountsDirectory && target.pathExtension.lowercased() == "json")
        guard isManagedPath else { statusText = "拒绝删除项目账号目录以外的文件"; return }
        if isRunning && !isOwnedProcess {
            statusText = "当前 API 由其他进程管理。请先停止该服务，再删除当前账号，避免进程继续使用内存中的旧凭据。"
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除 DeepSeek 账号？"
        alert.informativeText = "将永久删除“\(account.name)”对应的本地认证文件（Token 和 Cookie）。如果它是当前使用的账号，API 会切换到其他账号并重启；没有其他账号时 API 会停止。此操作无法撤销。"
        alert.addButton(withTitle: "删除账号")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let wasSelected = account.path == activeAccountPath
        let nextAccount = accounts.first(where: { $0.path != account.path })
        do {
            try FileManager.default.removeItem(at: target)
            if wasSelected {
                activeAccountPath = nextAccount?.path ?? ""
                UserDefaults.standard.set(activeAccountPath, forKey: "activeAccountPath")
            }
            refreshAccounts()
            if wasSelected && isOwnedProcess {
                if activeAccountPath.isEmpty {
                    stop()
                    statusText = "账号已删除；没有剩余账号，API 已停止。"
                } else {
                    restart()
                    statusText = "账号已删除，正在切换到其他账号并重启 API。"
                }
            } else {
                statusText = "账号及其本地认证文件已删除。"
            }
            authMessage = ""
        } catch {
            statusText = "删除账号失败：\(error.localizedDescription)"
        }
    }

    func start() {
        guard process?.isRunning != true else { return }
        guard !activeAccountPath.isEmpty, FileManager.default.fileExists(atPath: activeAccountPath) else {
            statusText = "没有可用账号，请先登录 DeepSeek"; return
        }
        guard hasValidAuthFile(activeAccountPath) else {
            statusText = "当前账号不是 DeepSeek 网页会话凭据，请重新登录 DeepSeek"; return
        }
        Task {
            terminateOrphanedManagedServerIfNeeded()
            if await endpointResponds() {
                isRunning = true; isReady = await endpointReady(); isOwnedProcess = false
                statusText = "服务已由其他进程启动"; return
            }
            launchServer()
        }
    }

    private func launchServer() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: nodePath)
        task.arguments = ["server.js"]
        task.currentDirectoryURL = projectRoot
        var env = ProcessInfo.processInfo.environment
        env["NON_INTERACTIVE"] = "1"; env["SKIP_ACCOUNT_MENU"] = "1"
        env["HOST"] = "127.0.0.1"; env["PORT"] = String(port)
        env["DEEPSEEK_AUTH_DIR"] = ""; env["DEEPSEEK_AUTH_PATH"] = activeAccountPath
        let ownerToken = UUID().uuidString
        env["FREEDEEPSEEK_GUI_OWNER_TOKEN"] = ownerToken
        task.environment = env
        let pipe = Pipe()
        task.standardOutput = pipe; task.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                self?.logText += line
                if (self?.logText.count ?? 0) > 12000 { self?.logText = String(self?.logText.suffix(10000) ?? "") }
            }
        }
        task.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self else { return }
                if self.process?.processIdentifier == terminated.processIdentifier { self.process = nil }
                if UserDefaults.standard.integer(forKey: "managedServerPID") == Int(terminated.processIdentifier) {
                    UserDefaults.standard.removeObject(forKey: "managedServerPID")
                    UserDefaults.standard.removeObject(forKey: "managedServerOwnerToken")
                }
                self.isRunning = false; self.isReady = false; self.isOwnedProcess = false
                self.statusText = "服务已停止"; pipe.fileHandleForReading.readabilityHandler = nil
            }
        }
        do {
            try task.run()
            process = task
            UserDefaults.standard.set(Int(task.processIdentifier), forKey: "managedServerPID")
            UserDefaults.standard.set(ownerToken, forKey: "managedServerOwnerToken")
            isRunning = true; isOwnedProcess = true; statusText = "正在启动服务…"
        } catch { statusText = "启动失败：\(error.localizedDescription)" }
    }

    // Recover only a server previously launched by this GUI. A matching PID by
    // itself is not sufficient: the per-launch environment token prevents us
    // from terminating a reused PID or a server started manually in Terminal.
    private func terminateOrphanedManagedServerIfNeeded() {
        let defaults = UserDefaults.standard
        let pid = defaults.integer(forKey: "managedServerPID")
        let token = defaults.string(forKey: "managedServerOwnerToken") ?? ""
        guard pid > 0, !token.isEmpty else { return }
        func commandLine() -> String {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/bin/ps")
            probe.arguments = ["eww", "-p", String(pid)]
            let output = Pipe(); probe.standardOutput = output; probe.standardError = Pipe()
            do { try probe.run() } catch { return "" }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        }
        let original = commandLine()
        guard original.contains(token), original.contains(projectRoot.path), original.contains("server.js") else {
            defaults.removeObject(forKey: "managedServerPID")
            defaults.removeObject(forKey: "managedServerOwnerToken")
            return
        }
        let signal = Process(); signal.executableURL = URL(fileURLWithPath: "/bin/kill")
        signal.arguments = ["-TERM", String(pid)]
        try? signal.run(); signal.waitUntilExit()
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.1)
            if !commandLine().contains(token) { break }
        }
        if commandLine().contains(token) {
            let force = Process(); force.executableURL = URL(fileURLWithPath: "/bin/kill")
            force.arguments = ["-KILL", String(pid)]
            try? force.run(); force.waitUntilExit()
        }
        defaults.removeObject(forKey: "managedServerPID")
        defaults.removeObject(forKey: "managedServerOwnerToken")
    }

    func stop() {
        guard let process, process.isRunning else {
            statusText = isRunning ? "服务由其他进程管理，不能从此处停止" : "服务已停止"; return
        }
        process.terminate(); statusText = "正在停止服务…"
    }
    func restart() {
        guard let process, process.isRunning else { start(); return }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.process = nil; self?.isRunning = false; self?.isReady = false; self?.launchServer() }
        }
        process.terminate()
    }
    func refreshStatus() async {
        let responded = await endpointResponds()
        let ready = responded ? await endpointReady() : false
        if responded { isRunning = true; isReady = ready; statusText = ready ? "运行正常" : "服务已启动，但账号尚未就绪" }
        else if process?.isRunning != true { isRunning = false; isReady = false; isOwnedProcess = false; statusText = "服务未运行" }
    }
    private func endpointResponds() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("health")); request.timeoutInterval = 1.5
        do { let (_, response) = try await URLSession.shared.data(for: request); return (response as? HTTPURLResponse)?.statusCode == 200 }
        catch { return false }
    }
    private func endpointReady() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("readyz")); request.timeoutInterval = 1.5
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (response as? HTTPURLResponse)?.statusCode == 200 && body?["ready"] as? Bool == true
        } catch { return false }
    }
    func saveSettings() {
        port = min(max(port, 1024), 65535)
        UserDefaults.standard.set(port, forKey: "servicePort")
        UserDefaults.standard.set(autoStart, forKey: "autoStartService")
        UserDefaults.standard.set(stopOnQuit, forKey: "stopOnQuit")
        if isOwnedProcess { restart() }
    }
    func beginLogin() {
        let alert = NSAlert()
        alert.messageText = "添加 DeepSeek 账号"
        alert.informativeText = "设置账号名称。随后将复用当前已打开的 Google Chrome 和其中的 DeepSeek 网页登录状态；不会安装扩展，也不会启动独立浏览器。"
        alert.addButton(withTitle: "继续登录"); alert.addButton(withTitle: "取消")
        let directory = projectRoot.appendingPathComponent("data/accounts", isDirectory: true)
        let existingFiles = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var nextNumber = existingFiles.filter { $0.pathExtension.lowercased() == "json" }.count + 1
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent("DeepSeek-账号\(nextNumber).json").path) { nextNumber += 1 }
        let field = NSTextField(string: "DeepSeek-账号\(nextNumber)")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24); alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}_-]", with: "-", options: .regularExpression)
        guard !name.isEmpty else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("\(name).json")
        guard !FileManager.default.fileExists(atPath: destination.path) else { statusText = "账号名称已存在，请更换名称"; return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: nodePath)
        task.arguments = ["scripts/deepseek_chrome_auth.js", "--output", destination.path]
        task.currentDirectoryURL = projectRoot
        var env = ProcessInfo.processInfo.environment
        env["DEEPSEEK_AUTH_DIR"] = ""
        task.environment = env
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = output
        pendingAccountPath = destination.path
        authInput = input
        authInProgress = true
        authStep = 0
        authOutputBuffer = ""
        authMessage = "正在打开 Chrome 远程调试设置…"
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.authOutputBuffer += chunk
                if self.authOutputBuffer.count > 12000 { self.authOutputBuffer = String(self.authOutputBuffer.suffix(8000)) }
                if self.authOutputBuffer.contains("After enabling it, press Enter") {
                    self.authStep = 1
                    self.authMessage = "请在 Chrome 的远程调试页面开启 Allow remote debugging for this browser instance。完成后点击下方继续。"
                }
                if self.authOutputBuffer.contains("Requesting permission") {
                    self.authStep = 0
                    self.authMessage = "请切换到 Chrome，允许 DeepseekWebAPI 连接当前浏览器。"
                }
                if self.authOutputBuffer.contains("Connected to the existing Chrome session") {
                    self.authStep = 0
                    self.authMessage = "已连接现有 Chrome。正在准备 DeepSeek 页面…"
                }
                if self.authOutputBuffer.contains("When the page is ready, press Enter") {
                    self.authStep = 2
                    self.authMessage = "请确认 Chrome 当前登录的是要添加的第二个账号；如果仍是第一个账号，请先退出并登录第二个账号。发送一条简短消息后，点击下方保存账号。"
                }
                if self.authOutputBuffer.contains("[auth] Saved securely:") {
                    self.authMessage = "认证信息已保存，正在完成授权收尾…"
                }
            }
        }
        task.terminationHandler = { [weak self] process in
            output.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.authInProgress = false
                self.authStep = 0
                self.authInput = nil
                self.authProcess = nil
                if self.hasValidAuthFile(self.pendingAccountPath) {
                    self.refreshAccounts()
                    self.activeAccountPath = self.pendingAccountPath
                    UserDefaults.standard.set(self.activeAccountPath, forKey: "activeAccountPath")
                    self.authMessage = "账号已安全保存并设为当前账号。第一个账号文件未被修改。"
                    if self.isOwnedProcess { self.restart() }
                    else if self.isRunning { self.statusText = "新账号已保存；当前 API 由其他进程管理，请先停止原进程，再从此菜单启动。" }
                } else {
                    self.authMessage = "授权未完成或失败。原有账号未被覆盖；可以重新尝试。"
                }
            }
        }
        do {
            try task.run()
            authProcess = task
            statusText = "正在添加 DeepSeek 账号…"
        } catch {
            authInProgress = false
            authMessage = "无法启动授权流程：\(error.localizedDescription)"
        }
    }

    private func hasValidAuthFile(_ path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["token"] as? String, !token.isEmpty,
              let cookie = object["cookie"] as? String, !cookie.isEmpty else { return false }
        return true
    }

    func continueAuth() {
        guard authInProgress, let authInput else { return }
        let step = authStep
        authInput.fileHandleForWriting.write(Data("\n".utf8))
        authStep = 0
        authMessage = step == 1
            ? "正在连接现有 Chrome 会话…请留意 Chrome 是否弹出连接授权。"
            : "正在读取当前 DeepSeek 会话并保存独立账号文件…"
    }

    func cancelAuth() {
        authProcess?.terminate()
        authInput?.fileHandleForWriting.closeFile()
        authProcess = nil
        authInput = nil
        authInProgress = false
        authStep = 0
        authMessage = "已取消授权；已有账号不受影响。"
    }
    func quit() {
        if stopOnQuit { shutdownManagedServerSynchronously() }
        NSApp.terminate(nil)
    }

    private func shutdownManagedServerSynchronously() {
        guard let process, process.isRunning else { return }
        process.terminate()
        // server.js drains in-flight requests and has a 10-second hard stop.
        // Wait here so an app update/relaunch cannot leave the old listener
        // occupying the configured port.
        process.waitUntilExit()
        self.process = nil
        isRunning = false; isReady = false; isOwnedProcess = false
        UserDefaults.standard.removeObject(forKey: "managedServerPID")
        UserDefaults.standard.removeObject(forKey: "managedServerOwnerToken")
    }
}

struct AccountFile: Identifiable, Hashable { var id: String { path }; let name: String; let path: String; let isValid: Bool }

struct MenuPanel: View {
    @ObservedObject var service: ServiceController
    @State private var showingSettings = false
    @State private var showingLogs = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "bolt.horizontal.circle.fill").font(.title2)
                Text("DeepseekWebAPI").font(.headline); Spacer()
                Circle().fill(service.isReady ? .green : (service.isRunning ? .orange : .gray)).frame(width: 8, height: 8)
                Text(service.isReady ? "运行正常" : (service.isRunning ? "未就绪" : "已停止")).font(.caption).foregroundStyle(.secondary)
            }
            Text(service.statusText).font(.caption).foregroundStyle(.secondary)
            HStack { Label("127.0.0.1:\(service.port)", systemImage: "network"); Spacer(); Text("deepseek-reasoner").font(.caption.monospaced()).foregroundStyle(.secondary) }
            HStack(spacing: 8) {
                Button { service.start() } label: { Label("启动", systemImage: "play.fill").frame(maxWidth: .infinity) }.disabled(service.isRunning)
                Button { service.stop() } label: { Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity) }.disabled(!service.isOwnedProcess)
                Button { service.restart() } label: { Label("重启", systemImage: "arrow.clockwise").frame(maxWidth: .infinity) }.disabled(!service.isOwnedProcess)
            }
            Divider()
            HStack { Text("DeepSeek 账号").font(.subheadline.weight(.semibold)); Spacer(); Button { service.refreshAccounts() } label: { Image(systemName: "arrow.clockwise") }.help("刷新账号列表") }
            if service.accounts.isEmpty { Text("尚未找到账号，请添加或登录。").font(.caption).foregroundStyle(.secondary) }
            else {
                Picker("当前账号", selection: Binding(get: { service.activeAccountPath }, set: { service.selectAccount($0) })) {
                    ForEach(service.accounts) { account in Text(account.name).tag(account.path) }
                }.labelsHidden().frame(maxWidth: .infinity)
                if let selected = service.accounts.first(where: { $0.path == service.activeAccountPath }), !selected.isValid {
                    Text("该文件不是 DeepSeek 网页版 Token + Cookie 凭据，不能用于 API。文件已保留；请重新登录，或确认后手动删除。")
                        .font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button { service.beginLogin() } label: { Label("重新登录 / 添加账号", systemImage: "person.badge.key") }
            Button(role: .destructive) { service.deleteSelectedAccount() } label: {
                Label("删除当前账号", systemImage: "trash")
            }
            .disabled(service.accounts.isEmpty || service.authInProgress)
            if service.authInProgress || !service.authMessage.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(service.authMessage).font(.caption).fixedSize(horizontal: false, vertical: true)
                    if service.authStep > 0 {
                        Button(service.authStep == 1 ? "已开启远程调试，继续" : "已登录并发送测试消息，保存账号") { service.continueAuth() }
                            .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                    }
                    if service.authInProgress { Button("取消授权") { service.cancelAuth() }.font(.caption) }
                }
                .padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            Text("切换账号会重启 API 服务；Codex 的地址和模型配置保持不变。").font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("服务配置…") { showingSettings.toggle() }; Spacer()
                Button("运行日志…") { showingLogs.toggle() }; Spacer()
                Button("退出") { service.quit() }
            }
        }
        .padding(14).frame(width: 340)
        .sheet(isPresented: $showingSettings) { SettingsPanel(service: service) }
        .sheet(isPresented: $showingLogs) {
            VStack(alignment: .leading) {
                Text("运行日志").font(.headline)
                ScrollView { Text(service.logText.isEmpty ? "暂无日志" : service.logText).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                HStack { Spacer(); Button("关闭") { showingLogs = false } }
            }.padding().frame(width: 600, height: 360)
        }
    }
}

struct SettingsPanel: View {
    @ObservedObject var service: ServiceController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            Section("服务") {
                TextField("本地端口", value: $service.port, format: .number).frame(width: 120)
                Toggle("应用启动时自动启动 API", isOn: $service.autoStart)
                Toggle("退出菜单栏应用时停止 API", isOn: $service.stopOnQuit)
            }
            Section("安全与兼容") {
                LabeledContent("监听地址", value: "127.0.0.1（仅本机）")
                LabeledContent("默认模型", value: "deepseek-reasoner")
                LabeledContent("推理模式", value: "DeepThink")
            }
            HStack { Spacer(); Button("取消") { dismiss() }; Button("保存") { service.saveSettings(); dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 420)
    }
}
