import Cocoa

// MARK: - 核心抽象（Colima / OrbStack / Docker Desktop）

enum CoreBackend: String, CaseIterable {
    case colima
    case orbstack
    case dockerDesktop

    static let defaultsKey = "coreBackend"
    static let bundleId = "com.lsby.DockerBar"

    static var current: CoreBackend {
        get {
            if let raw = UserDefaults.standard.string(forKey: defaultsKey), let core = CoreBackend(rawValue: raw) {
                return core
            }
            return .colima
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    var displayName: String {
        switch self {
        case .colima: return "Colima"
        case .orbstack: return "OrbStack"
        case .dockerDesktop: return "Docker Desktop"
        }
    }

    // MARK: 路径查找

    static func firstExisting(_ candidates: [String], fallback: String) -> String {
        let fm = FileManager.default
        for path in candidates where fm.fileExists(atPath: path) {
            return path
        }
        return fallback
    }

    static let colimaPath: String = {
        return firstExisting([
            NSHomeDirectory() + "/.homebrew/bin/colima",
            "/opt/homebrew/bin/colima",
            "/usr/local/bin/colima",
            "/usr/bin/colima"
        ], fallback: "colima")
    }()

    // orbctl 路径，找不到返回 nil
    static var orbctlPath: String? {
        let found = firstExisting([
            NSHomeDirectory() + "/.orbstack/bin/orbctl",
            "/opt/homebrew/bin/orbctl",
            "/usr/local/bin/orbctl",
            "/Applications/OrbStack.app/Contents/MacOS/bin/orbctl"
        ], fallback: "")
        return found.isEmpty ? nil : found
    }

    private static let genericDockerCandidates = [
        NSHomeDirectory() + "/.homebrew/bin/docker",
        "/opt/homebrew/bin/docker",
        "/usr/local/bin/docker",
        "/usr/bin/docker"
    ]

    // 每次实时查找（不缓存，用户可能在运行期间安装）
    var dockerPath: String {
        switch self {
        case .colima:
            return CoreBackend.firstExisting(CoreBackend.genericDockerCandidates, fallback: "docker")
        case .orbstack:
            return CoreBackend.firstExisting([
                NSHomeDirectory() + "/.orbstack/bin/docker",
                "/Applications/OrbStack.app/Contents/MacOS/xbin/docker"
            ] + CoreBackend.genericDockerCandidates, fallback: "docker")
        case .dockerDesktop:
            return CoreBackend.firstExisting([
                "/Applications/Docker.app/Contents/Resources/bin/docker",
                "/usr/local/bin/docker"
            ] + CoreBackend.genericDockerCandidates, fallback: "docker")
        }
    }

    // 每次实时检测（首次启动前 socket 尚不存在，不能缓存）
    var sock: String {
        switch self {
        case .colima:
            let primary = NSHomeDirectory() + "/.colima/default/docker.sock"
            let fallback = NSHomeDirectory() + "/.colima/docker.sock"
            if FileManager.default.fileExists(atPath: primary) {
                return primary
            }
            return fallback
        case .orbstack:
            return NSHomeDirectory() + "/.orbstack/run/docker.sock"
        case .dockerDesktop:
            // 新版在 ~/.docker/run/docker.sock；很老的版本只有 /var/run/docker.sock。
            // 但 /var/run/docker.sock 是共享路径，OrbStack 等也会把它链接到自己的 socket，
            // 所以只有它最终指向 Docker Desktop 自己的目录时才用，否则会把别的核心当成 Docker Desktop。
            let primary = NSHomeDirectory() + "/.docker/run/docker.sock"
            let legacy = "/var/run/docker.sock"
            if !FileManager.default.fileExists(atPath: primary),
               FileManager.default.fileExists(atPath: legacy),
               CoreBackend.legacySockBelongsToDockerDesktop(legacy) {
                return legacy
            }
            return primary
        }
    }

    // 顺着符号链接找到 socket 的真实位置，只认 Docker Desktop 自己的目录
    static func legacySockBelongsToDockerDesktop(_ path: String) -> Bool {
        let fm = FileManager.default
        var current = path
        var isLink = false
        for _ in 0..<8 {
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: current) else { break }
            isLink = true
            if dest.hasPrefix("/") {
                current = dest
            } else {
                current = ((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent(dest)
            }
        }
        // 不是链接的真实 socket 无法判断归属，宁可不用
        guard isLink else { return false }
        let home = NSHomeDirectory()
        let owned = [
            home + "/Library/Containers/com.docker.docker/",
            home + "/.docker/"
        ]
        return owned.contains { current.hasPrefix($0) }
    }

    var logPath: String {
        switch self {
        case .colima: return NSHomeDirectory() + "/.colima/_lima/colima/ha.stderr.log"
        case .orbstack: return NSHomeDirectory() + "/.orbstack/log/vmgr.log"
        case .dockerDesktop: return NSHomeDirectory() + "/Library/Containers/com.docker.docker/Data/log/host/com.docker.backend.log"
        }
    }

    // 日志文件不存在时改为打开这个文件夹（Colima 保持原样，始终 tail 日志文件）
    var logFallbackFolder: String? {
        switch self {
        case .colima: return nil
        case .orbstack: return NSHomeDirectory() + "/.orbstack/log"
        case .dockerDesktop: return NSHomeDirectory() + "/Library/Containers/com.docker.docker/Data/log/host"
        }
    }

    var isInstalled: Bool {
        let fm = FileManager.default
        switch self {
        case .colima:
            return fm.fileExists(atPath: CoreBackend.colimaPath)
        case .orbstack:
            return fm.fileExists(atPath: "/Applications/OrbStack.app") || CoreBackend.orbctlPath != nil
        case .dockerDesktop:
            return fm.fileExists(atPath: "/Applications/Docker.app")
        }
    }

    // MARK: 运行判断

    // Colima 保持原来的「socket 文件存在」；其余核心真正 ping（停止后 socket 文件可能残留）
    var isRunning: Bool {
        switch self {
        case .colima:
            return FileManager.default.fileExists(atPath: sock)
        case .orbstack, .dockerDesktop:
            return CoreBackend.ping(sock: sock)
        }
    }

    // 核心本身（虚拟机 / 后台进程）是否还活着。和 isRunning 不同：核心正在启动、
    // 或 Docker 引擎卡住导致 /_ping 失败时，isRunning 是 false，但这里仍是 true。
    // 只用于「要不要停、停干净没有」的判断（切换核心、退出回收），不用于状态灯。
    var isActive: Bool {
        if isRunning { return true }
        switch self {
        case .colima:
            if CoreBackend.run(CoreBackend.colimaPath, ["status"], timeout: 15) == 0 { return true }
            return CoreBackend.processAlive("limactl hostagent .*/\\.colima/_lima/colima")
        case .orbstack:
            if let orbctl = CoreBackend.orbctlPath {
                let (code, out) = CoreBackend.runCapture(orbctl, ["status"], timeout: 15)
                if code == 0 && out.trimmingCharacters(in: .whitespacesAndNewlines) != "Stopped" { return true }
            }
            return CoreBackend.processAlive("OrbStack Helper")
        case .dockerDesktop:
            return CoreBackend.processAlive("com\\.docker\\.backend")
        }
    }

    static func processAlive(_ pattern: String) -> Bool {
        return run("/usr/bin/pgrep", ["-f", pattern], timeout: 5) == 0
    }

    // 轮询直到核心本身完全退出，最长 seconds 秒
    func waitUntilInactive(seconds: Int) -> Bool {
        for _ in 0..<seconds {
            if !isActive { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return !isActive
    }

    // 通过 unix socket 发 GET /_ping，收到包含 "OK" 的响应才算运行；带超时，不起子进程
    static func ping(sock: String, timeout: Int = 1) -> Bool {
        guard FileManager.default.fileExists(atPath: sock) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return false }
        defer { close(fd) }

        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        let tvSize = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, tvSize)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, tvSize)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sock.utf8CString)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        if pathBytes.count > capacity { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, addrLen) }
        }
        if rc != 0 { return false }

        let request = Array("GET /_ping HTTP/1.0\r\n\r\n".utf8)
        if write(fd, request, request.count) != request.count { return false }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 512)
        for _ in 0..<8 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            response.append(buf, count: n)
            if let text = String(data: response, encoding: .utf8), text.contains("OK") { return true }
        }
        return false
    }

    // 轮询直到运行状态符合预期，最长 seconds 秒
    func waitUntil(running: Bool, seconds: Int) -> Bool {
        for _ in 0..<seconds {
            if isRunning == running { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return isRunning == running
    }

    // MARK: 执行命令

    // 返回退出码；启动失败返回 -1，超时（被终止）返回 -2
    @discardableResult
    static func run(_ launchPath: String, _ args: [String], timeout: TimeInterval? = nil) -> Int32 {
        let task = Process()
        task.environment = AppDelegate.toolEnvironment
        task.launchPath = launchPath
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do {
            try task.run()
        } catch {
            return -1
        }
        if let timeout = timeout {
            if done.wait(timeout: .now() + timeout) == .timedOut {
                task.terminate()
                _ = done.wait(timeout: .now() + 3)
                return -2
            }
        } else {
            done.wait()
        }
        return task.terminationStatus
    }

    // 同 run，但收集标准输出
    static func runCapture(_ launchPath: String, _ args: [String], timeout: TimeInterval) -> (Int32, String) {
        let task = Process()
        task.environment = AppDelegate.toolEnvironment
        task.launchPath = launchPath
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do {
            try task.run()
        } catch {
            return (-1, "")
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            _ = done.wait(timeout: .now() + 3)
            return (-2, "")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: 启动 / 停止 / 重启（均为阻塞调用，只能在后台线程用）

    func start() -> Bool {
        switch self {
        case .colima:
            AppDelegate.runCleanup()
            return CoreBackend.run(CoreBackend.colimaPath, ["start"]) == 0
        case .orbstack:
            if isRunning { return true }
            let ok: Bool
            if let orbctl = CoreBackend.orbctlPath {
                ok = CoreBackend.run(orbctl, ["start"]) == 0
            } else {
                ok = CoreBackend.run("/usr/bin/open", ["-a", "OrbStack"]) == 0
            }
            return ok && waitUntil(running: true, seconds: 60)
        case .dockerDesktop:
            if isRunning { return true }
            // open 立即返回，需要轮询 ping 等 Docker Desktop 真正就绪
            guard CoreBackend.run("/usr/bin/open", ["-a", "Docker"]) == 0 else { return false }
            return waitUntil(running: true, seconds: 120)
        }
    }

    // forExit: 退出 App / 看门狗场景，Docker Desktop 超时更短并补一刀 SIGTERM（不用 kill -9）
    func stop(forExit: Bool = false) -> Bool {
        switch self {
        case .colima:
            return CoreBackend.run(CoreBackend.colimaPath, ["stop"]) == 0
        case .orbstack:
            if let orbctl = CoreBackend.orbctlPath {
                CoreBackend.run(orbctl, ["stop"])
            } else {
                CoreBackend.run("/usr/bin/osascript", ["-e", "quit app \"OrbStack\""])
            }
            // 等核心自身退出，而不只是 Docker 引擎不再响应
            return waitUntilInactive(seconds: 30)
        case .dockerDesktop:
            if !isActive { return true }
            let limit = forExit ? 30 : 60
            let viaCLI = CoreBackend.run(dockerPath, ["desktop", "stop"], timeout: TimeInterval(limit)) == 0
            if !viaCLI {
                CoreBackend.run("/usr/bin/osascript", ["-e", "quit app \"Docker\""])
            }
            if waitUntilInactive(seconds: limit) { return true }
            if forExit {
                CoreBackend.run("/usr/bin/pkill", ["-TERM", "-f", "com.docker.backend"])
                return waitUntilInactive(seconds: 5)
            }
            return false
        }
    }

    func restart() -> Bool {
        switch self {
        case .colima:
            AppDelegate.runCleanup()
            return CoreBackend.run(CoreBackend.colimaPath, ["restart"]) == 0
        case .orbstack:
            if let orbctl = CoreBackend.orbctlPath {
                return CoreBackend.run(orbctl, ["restart"]) == 0 && waitUntil(running: true, seconds: 60)
            }
            return stop() && start()
        case .dockerDesktop:
            return stop() && start()
        }
    }

    // MARK: 看门狗里「停止该核心」的 shell 片段

    var watchdogStopScript: String {
        switch self {
        case .colima:
            return """
            # 先让 colima 正常关闭；20 秒内没关掉再强杀，避免留下孤儿进程
            HA_PID=$(cat "$HOME/.colima/_lima/colima/ha.pid" 2>/dev/null)
            VZ_PID=$(cat "$HOME/.colima/_lima/colima/vz.pid" 2>/dev/null)
            colima stop 2>/dev/null &
            STOP_PID=$!
            for i in $(seq 1 20); do kill -0 "$STOP_PID" 2>/dev/null || break; sleep 1; done
            if kill -0 "$STOP_PID" 2>/dev/null; then
                kill "$STOP_PID" 2>/dev/null
                [ -n "$HA_PID" ] && kill -TERM "$HA_PID" 2>/dev/null
                [ -n "$VZ_PID" ] && kill -TERM "$VZ_PID" 2>/dev/null
                sleep 2
                [ -n "$HA_PID" ] && kill -9 "$HA_PID" 2>/dev/null
                [ -n "$VZ_PID" ] && kill -9 "$VZ_PID" 2>/dev/null
            fi
            \(AppDelegate.cleanupScript)
            """
        case .orbstack:
            if let orbctl = CoreBackend.orbctlPath {
                return "\"\(orbctl)\" stop >/dev/null 2>&1"
            }
            return "osascript -e 'quit app \"OrbStack\"' >/dev/null 2>&1"
        case .dockerDesktop:
            // pgrep 里写 [c]om 是为了不匹配到脚本自身的命令行
            return """
            ( "\(dockerPath)" desktop stop >/dev/null 2>&1 || osascript -e 'quit app "Docker"' >/dev/null 2>&1 ) &
            for i in $(seq 1 30); do pgrep -f '[c]om.docker.backend' >/dev/null 2>&1 || break; sleep 1; done
            if pgrep -f '[c]om.docker.backend' >/dev/null 2>&1; then
                pkill -TERM -f '[c]om.docker.backend' 2>/dev/null
            fi
            """
        }
    }

    // 看门狗完整脚本：管道关闭后读 UserDefaults 里的当前核心，再决定怎么停
    static var watchdogScript: String {
        return """
        cat > /dev/null
        # 管道被操作系统内核关闭（主程序正常退出、闪退或被强杀）
        # 核心可能在运行期间被切换，所以这里读当前核心；读不到就当 colima
        CORE=$(defaults read \(bundleId) \(defaultsKey) 2>/dev/null)
        case "$CORE" in
        orbstack)
        \(CoreBackend.orbstack.watchdogStopScript)
        ;;
        dockerDesktop)
        \(CoreBackend.dockerDesktop.watchdogStopScript)
        ;;
        *)
        \(CoreBackend.colima.watchdogStopScript)
        ;;
        esac
        """
    }
}

// MARK: - 字符串转义小工具

func shellQuote(_ s: String) -> String {
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func appleScriptEscape(_ s: String) -> String {
    return s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
}

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var statusMenuItem: NSMenuItem!
    var coreMenuItem: NSMenuItem!
    var coreSubMenu: NSMenu!
    var startMenuItem: NSMenuItem!
    var stopMenuItem: NSMenuItem!
    var restartMenuItem: NSMenuItem!
    var toggleContainersMenuItem: NSMenuItem!
    var terminalMenuItem: NSMenuItem!
    var logsMenuItem: NSMenuItem!
    var quitMenuItem: NSMenuItem!
    var timer: Timer?
    var isBusy: Bool = false
    var watchdogPipe: Pipe?
    var watchdogProcess: Process?

    // 记录由 DockerBar 主动挂起的容器 ID，确保恢复时只恢复这批容器
    var pausedByDockerBarIds: Set<String> = []

    // 当前核心（Colima / OrbStack / Docker Desktop），路径与 socket 都由核心自己决定
    var core: CoreBackend { return CoreBackend.current }

    // 清理上次异常退出残留的 SSH 复用连接、网络进程和 socket，否则下次 colima start 会卡死
    static let cleanupScript = """
    if ! colima status >/dev/null 2>&1; then
        L="$HOME/.colima/_lima"
        pkill -f "ssh: $L/colima/ssh.sock" 2>/dev/null
        pkill -f "limactl hostagent .*$L/colima/" 2>/dev/null
        pkill -f "limactl usernet .*$L/_networks/" 2>/dev/null
        rm -f "$L/colima/ssh.sock" "$L/colima/ha.sock" "$L/colima/ha.pid" "$L/colima/vz.pid"
        rm -f "$L"/_networks/*/*.pid "$L"/_networks/*/*.sock
    fi
    """

    static func runCleanup() {
        let task = Process()
        task.environment = AppDelegate.toolEnvironment
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", AppDelegate.cleanupScript]
        try? task.run()
        task.waitUntilExit()
    }

    // GUI 应用继承的 PATH 不含 Homebrew，colima 需要找到 limactl / docker
    static let toolEnvironment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.homebrew/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        // DOCKER_CONTEXT 优先级高于 DOCKER_HOST，继承下来会让容器命令连到别的 Docker 环境
        env.removeValue(forKey: "DOCKER_CONTEXT")
        return env
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 启动内核管道看门狗子进程（强进程生命周期绑定）
        startWatchdog()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusDisplay(status: "starting")

        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem = NSMenuItem(title: "Docker 状态: 正在检测...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        coreMenuItem = NSMenuItem(title: "核心", action: nil, keyEquivalent: "")
        coreSubMenu = NSMenu()
        coreSubMenu.autoenablesItems = false
        coreMenuItem.submenu = coreSubMenu
        menu.addItem(coreMenuItem)
        updateCoreMenu()

        menu.addItem(NSMenuItem.separator())

        startMenuItem = NSMenuItem(title: "启动 Docker (Start)", action: #selector(startDocker), keyEquivalent: "s")
        startMenuItem.target = self
        menu.addItem(startMenuItem)

        stopMenuItem = NSMenuItem(title: "停止 Docker (Stop)", action: #selector(stopDocker), keyEquivalent: "t")
        stopMenuItem.target = self
        menu.addItem(stopMenuItem)

        restartMenuItem = NSMenuItem(title: "重启 Docker (Restart)", action: #selector(restartDocker), keyEquivalent: "r")
        restartMenuItem.target = self
        menu.addItem(restartMenuItem)

        menu.addItem(NSMenuItem.separator())

        toggleContainersMenuItem = NSMenuItem(title: "暂停所有容器 (Pause All)", action: #selector(toggleContainersPauseState), keyEquivalent: "p")
        toggleContainersMenuItem.target = self
        toggleContainersMenuItem.isEnabled = false
        menu.addItem(toggleContainersMenuItem)

        menu.addItem(NSMenuItem.separator())

        terminalMenuItem = NSMenuItem(title: "打开终端命令行 (Terminal)", action: #selector(openTerminal), keyEquivalent: "o")
        terminalMenuItem.target = self
        menu.addItem(terminalMenuItem)

        logsMenuItem = NSMenuItem(title: "查看实时日志 (Logs)", action: #selector(openLogs), keyEquivalent: "l")
        logsMenuItem.target = self
        menu.addItem(logsMenuItem)

        menu.addItem(NSMenuItem.separator())

        let aboutMenuItem = NSMenuItem(title: "关于 DockerBar (About)", action: #selector(showAbout), keyEquivalent: "a")
        aboutMenuItem.target = self
        menu.addItem(aboutMenuItem)

        quitMenuItem = NSMenuItem(title: "退出并停止 Docker (Quit)", action: #selector(quitApp), keyEquivalent: "q")
        quitMenuItem.target = self
        menu.addItem(quitMenuItem)

        statusItem.menu = menu

        // 启动时自动检查，若未运行则自动拉起 Docker
        DispatchQueue.global(qos: .userInitiated).async {
            let running = CoreBackend.current.isRunning
            DispatchQueue.main.async {
                if running {
                    self.checkStatus()
                } else {
                    self.startDocker()
                }
            }
        }

        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.checkStatus()
        }

        // 注册 POSIX 退出信号
        signal(SIGINT) { _ in AppDelegate.handleSignalExit() }
        signal(SIGTERM) { _ in AppDelegate.handleSignalExit() }
    }

    static func handleSignalExit() {
        // 核心可能在运行期间被切换，按当前核心停
        _ = CoreBackend.current.stop(forExit: true)
        exit(0)
    }

    func startWatchdog() {
        let pipe = Pipe()
        self.watchdogPipe = pipe

        let process = Process()
        process.environment = AppDelegate.toolEnvironment
        process.launchPath = "/bin/sh"
        let script = CoreBackend.watchdogScript
        process.arguments = ["-c", script]
        process.standardInput = pipe
        try? process.run()
        self.watchdogProcess = process
    }

    func applicationWillTerminate(_ notification: Notification) {
        reclaimDockerProcesses()
    }

    func reclaimDockerProcesses() {
        self.pausedByDockerBarIds.removeAll()
        let core = CoreBackend.current
        // 用 isActive：引擎卡住时 ping 失败，但虚拟机还在，也要回收
        if core.isActive {
            _ = core.stop(forExit: true)
        }
    }

    func updateStatusDisplay(status: String, core displayCore: CoreBackend? = nil) {
        DispatchQueue.main.async {
            let name = (displayCore ?? CoreBackend.current).displayName
            if let button = self.statusItem.button {
                switch status {
                case "running":
                    button.title = "🐳 🟢"
                    self.statusMenuItem.title = "Docker 状态: 🟢 运行中 (\(name))"
                    self.startMenuItem.isEnabled = false
                    self.stopMenuItem.isEnabled = true
                    self.restartMenuItem.isEnabled = true
                    if !self.pausedByDockerBarIds.isEmpty {
                        self.toggleContainersMenuItem.title = "恢复暂停的容器 (Resume) [\(self.pausedByDockerBarIds.count)]"
                        self.toggleContainersMenuItem.isEnabled = true
                    } else {
                        self.toggleContainersMenuItem.title = "暂停所有容器 (Pause All)"
                        self.toggleContainersMenuItem.isEnabled = true
                    }
                    self.quitMenuItem.title = "退出并停止 Docker (Quit)"
                case "stopped":
                    button.title = "🐳 ⚪️"
                    self.statusMenuItem.title = "Docker 状态: ⚪️ 已停止 (0占用) (\(name))"
                    self.startMenuItem.isEnabled = true
                    self.stopMenuItem.isEnabled = false
                    self.restartMenuItem.isEnabled = false
                    self.pausedByDockerBarIds.removeAll()
                    self.toggleContainersMenuItem.title = "暂停所有容器 (Pause All)"
                    self.toggleContainersMenuItem.isEnabled = false
                    self.quitMenuItem.title = "退出托盘 (Quit)"
                case "starting":
                    button.title = "🐳 🟡"
                    self.statusMenuItem.title = "Docker 状态: 🟡 正在启动... (\(name))"
                    self.startMenuItem.isEnabled = false
                    self.stopMenuItem.isEnabled = false
                    self.restartMenuItem.isEnabled = false
                    self.pausedByDockerBarIds.removeAll()
                    self.toggleContainersMenuItem.title = "暂停所有容器 (Pause All)"
                    self.toggleContainersMenuItem.isEnabled = false
                    self.quitMenuItem.title = "退出托盘 (Quit)"
                case "switching":
                    button.title = "🐳 🟡"
                    self.statusMenuItem.title = "Docker 状态: 🟡 正在切换核心... (\(name))"
                    self.startMenuItem.isEnabled = false
                    self.stopMenuItem.isEnabled = false
                    self.restartMenuItem.isEnabled = false
                    self.pausedByDockerBarIds.removeAll()
                    self.toggleContainersMenuItem.title = "暂停所有容器 (Pause All)"
                    self.toggleContainersMenuItem.isEnabled = false
                    self.quitMenuItem.title = "退出托盘 (Quit)"
                case "stopping":
                    button.title = "🐳 🟡"
                    self.statusMenuItem.title = "Docker 状态: 🟡 正在停止并回收资源... (\(name))"
                    self.startMenuItem.isEnabled = false
                    self.stopMenuItem.isEnabled = false
                    self.restartMenuItem.isEnabled = false
                    self.pausedByDockerBarIds.removeAll()
                    self.toggleContainersMenuItem.title = "暂停所有容器 (Pause All)"
                    self.toggleContainersMenuItem.isEnabled = false
                    self.quitMenuItem.title = "正在退出..."
                default:
                    button.title = "🐳 ⚪️"
                    self.statusMenuItem.title = "Docker 状态: ⚪️ 检查中 (\(name))"
                    self.toggleContainersMenuItem.isEnabled = false
                }
            }
        }
    }

    func checkStatus() {
        if isBusy { return }
        DispatchQueue.global(qos: .background).async {
            let core = CoreBackend.current
            if core.isRunning {
                self.updateStatusDisplay(status: "running", core: core)
            } else {
                self.updateStatusDisplay(status: "stopped", core: core)
            }
        }
    }

    // 启动 / 重启失败：状态回到 ⚪️（由 checkStatus 负责）并弹窗说明
    func showStartFailedAlert(_ core: CoreBackend, action: String = "启动") {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "\(core.displayName) \(action)失败"
            alert.informativeText = "命令执行出错或等待超时。请确认 \(core.displayName) 已正确安装，并可在终端或其自带界面中手动启动；也可以通过「查看实时日志」排查原因。"
            alert.addButton(withTitle: "确定")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc func startDocker() {
        if isBusy { return }
        isBusy = true
        updateStatusDisplay(status: "starting")
        DispatchQueue.global(qos: .userInitiated).async {
            let core = CoreBackend.current
            let ok = core.start()
            self.isBusy = false
            self.checkStatus()
            if !ok { self.showStartFailedAlert(core) }
        }
    }

    @objc func stopDocker() {
        if isBusy { return }
        isBusy = true
        updateStatusDisplay(status: "stopping")
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CoreBackend.current.stop()
            self.isBusy = false
            self.checkStatus()
        }
    }

    @objc func restartDocker() {
        if isBusy { return }
        isBusy = true
        updateStatusDisplay(status: "starting")
        DispatchQueue.global(qos: .userInitiated).async {
            let core = CoreBackend.current
            let ok = core.restart()
            self.isBusy = false
            self.checkStatus()
            if !ok { self.showStartFailedAlert(core, action: "重启") }
        }
    }

    // MARK: - 切换核心

    // 菜单上的「核心: xxx ▸」子菜单：当前核心打勾，没安装的置灰并标「(未安装)」
    func updateCoreMenu() {
        let current = CoreBackend.current
        coreMenuItem.title = "核心: \(current.displayName)"
        coreSubMenu.removeAllItems()
        for core in CoreBackend.allCases {
            let installed = core.isInstalled
            let item = NSMenuItem(title: installed ? core.displayName : "\(core.displayName) (未安装)",
                                  action: #selector(selectCore(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = core.rawValue
            item.state = (core == current) ? .on : .off
            item.isEnabled = installed
            coreSubMenu.addItem(item)
        }
    }

    @objc func selectCore(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let target = CoreBackend(rawValue: raw) else { return }
        let old = CoreBackend.current
        if target == old || isBusy || !target.isInstalled { return }
        isBusy = true  // 先占住，防止确认弹窗期间被别的操作重入

        DispatchQueue.global(qos: .userInitiated).async {
            // 按核心自身状态判断，而不只看 Docker 引擎：启动中或引擎卡住时 ping 会失败，但虚拟机还在
            let oldActive = old.isActive  // 可能耗时，放后台
            DispatchQueue.main.async {
                if oldActive {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "切换到 \(target.displayName)"
                    alert.informativeText = "切换会停止当前核心里正在运行的所有容器，确定吗？"
                    alert.addButton(withTitle: "确定切换")
                    alert.addButton(withTitle: "取消")
                    NSApp.activate(ignoringOtherApps: true)
                    if alert.runModal() != .alertFirstButtonReturn {
                        self.isBusy = false
                        return
                    }
                }
                self.performSwitch(from: old, to: target)
            }
        }
    }

    // 调用时 isBusy 已为 true；先停旧核心并确认它自身已退出，再切换并启动新核心
    func performSwitch(from old: CoreBackend, to target: CoreBackend) {
        updateStatusDisplay(status: "switching", core: old)
        DispatchQueue.global(qos: .userInitiated).async {
            if old.isActive {
                _ = old.stop()
                if !old.waitUntilInactive(seconds: 10) {
                    // 旧核心没停掉，不切换，避免两个核心同时占用资源
                    self.isBusy = false
                    self.checkStatus()
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "切换失败"
                        alert.informativeText = "\(old.displayName) 未能停止，已保持当前核心不变。"
                        alert.addButton(withTitle: "确定")
                        NSApp.activate(ignoringOtherApps: true)
                        alert.runModal()
                    }
                    return
                }
            }
            CoreBackend.current = target
            DispatchQueue.main.async { self.updateCoreMenu() }
            self.updateStatusDisplay(status: "starting", core: target)
            let ok = target.start()
            self.isBusy = false
            self.checkStatus()
            if !ok { self.showStartFailedAlert(target) }
        }
    }

    // MARK: - 容器级别智能挂起与专属恢复 (Toggle Pause / Resume)

    func menuWillOpen(_ menu: NSMenu) {
        updateCoreMenu()
        if !isBusy {
            refreshContainersCount()
        }
    }

    func refreshContainersCount() {
        DispatchQueue.global(qos: .userInitiated).async {
            let core = CoreBackend.current
            guard core.isRunning else {
                DispatchQueue.main.async {
                    self.pausedByDockerBarIds.removeAll()
                    self.toggleContainersMenuItem?.title = "暂停所有容器 (Pause All)"
                    self.toggleContainersMenuItem?.isEnabled = false
                }
                return
            }
            let script = """
            export PATH="$HOME/.homebrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
            export DOCKER_HOST="unix://\(core.sock)"
            RUNNING=$(\(core.dockerPath) ps -q --filter "status=running" 2>/dev/null | grep -c . || true)
            PAUSED_IDS=$(\(core.dockerPath) ps -q --filter "status=paused" 2>/dev/null)
            echo "---SEP---"
            echo "$RUNNING"
            echo "---SEP---"
            echo "$PAUSED_IDS"
            """
            let task = Process()
            task.environment = AppDelegate.toolEnvironment
            task.launchPath = "/bin/sh"
            task.arguments = ["-c", script]
            let pipe = Pipe()
            task.standardOutput = pipe
            do {
                try task.run()
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8) {
                    let parts = output.components(separatedBy: "---SEP---")
                    if parts.count >= 3 {
                        let runningCount = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                        let pausedList = parts[2].components(separatedBy: .newlines)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        let currentPausedSet = Set(pausedList)

                        DispatchQueue.main.async {
                            if !self.pausedByDockerBarIds.isEmpty {
                                // 已经处于由 DockerBar 暂停的状态，校验哪些容器仍然处于 paused 状态
                                let validPaused = self.pausedByDockerBarIds.intersection(currentPausedSet)
                                if validPaused.isEmpty {
                                    // 之前暂停的容器已经被外部恢复或停止了，自动回到初始状态
                                    self.pausedByDockerBarIds.removeAll()
                                    self.toggleContainersMenuItem?.title = "暂停所有容器 (Pause All) [\(runningCount)]"
                                    self.toggleContainersMenuItem?.isEnabled = (runningCount > 0)
                                } else {
                                    self.pausedByDockerBarIds = validPaused
                                    self.toggleContainersMenuItem?.title = "恢复暂停的容器 (Resume) [\(validPaused.count)]"
                                    self.toggleContainersMenuItem?.isEnabled = true
                                }
                            } else {
                                // 当前处于未暂停状态
                                self.toggleContainersMenuItem?.title = "暂停所有容器 (Pause All) [\(runningCount)]"
                                self.toggleContainersMenuItem?.isEnabled = (runningCount > 0)
                            }
                        }
                    }
                }
            } catch {
                NSLog("[DockerBar] 检测容器状态失败: \(error)")
            }
        }
    }

    @objc func toggleContainersPauseState() {
        if isBusy { return }
        if !pausedByDockerBarIds.isEmpty {
            resumePreviouslyPausedContainers()
        } else {
            pauseAllRunningContainers()
        }
    }

    func pauseAllRunningContainers() {
        NSLog("[DockerBar] 触发一键挂起所有运行中容器...")
        DispatchQueue.global(qos: .userInitiated).async {
            let core = CoreBackend.current
            let script = """
            export PATH="$HOME/.homebrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
            export DOCKER_HOST="unix://\(core.sock)"
            \(core.dockerPath) ps -q --filter "status=running" 2>/dev/null
            """
            let task = Process()
            task.environment = AppDelegate.toolEnvironment
            task.launchPath = "/bin/sh"
            task.arguments = ["-c", script]
            let pipe = Pipe()
            task.standardOutput = pipe
            do {
                try task.run()
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let ids = output.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                if !ids.isEmpty {
                    let pauseScript = """
                    export PATH="$HOME/.homebrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
                    export DOCKER_HOST="unix://\(core.sock)"
                    echo "\(ids.joined(separator: " "))" | xargs \(core.dockerPath) pause 2>/dev/null
                    """
                    let pauseTask = Process()
                    pauseTask.environment = AppDelegate.toolEnvironment
                    pauseTask.launchPath = "/bin/sh"
                    pauseTask.arguments = ["-c", pauseScript]
                    try pauseTask.run()
                    pauseTask.waitUntilExit()

                    DispatchQueue.main.async {
                        self.pausedByDockerBarIds = Set(ids)
                        self.toggleContainersMenuItem?.title = "恢复暂停的容器 (Resume) [\(ids.count)]"
                        self.toggleContainersMenuItem?.isEnabled = true
                        NSLog("[DockerBar] 成功挂起 \(ids.count) 个容器，已记录专属恢复 ID: \(self.pausedByDockerBarIds)")
                    }
                }
            } catch {
                NSLog("[DockerBar] 执行暂停容器出错: \(error)")
            }
            self.refreshContainersCount()
        }
    }

    func resumePreviouslyPausedContainers() {
        let targets = self.pausedByDockerBarIds
        NSLog("[DockerBar] 准备恢复由 DockerBar 暂停的容器，记录目标: \(targets)")
        DispatchQueue.global(qos: .userInitiated).async {
            // 先获取当前确实还处于 paused 状态的容器，取交集，确保绝不误恢复其它容器
            let core = CoreBackend.current
            let script = """
            export PATH="$HOME/.homebrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
            export DOCKER_HOST="unix://\(core.sock)"
            \(core.dockerPath) ps -q --filter "status=paused" 2>/dev/null
            """
            let task = Process()
            task.environment = AppDelegate.toolEnvironment
            task.launchPath = "/bin/sh"
            task.arguments = ["-c", script]
            let pipe = Pipe()
            task.standardOutput = pipe
            do {
                try task.run()
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let currentPaused = Set(output.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty })

                let toResume = targets.intersection(currentPaused)
                if !toResume.isEmpty {
                    let unpauseScript = """
                    export PATH="$HOME/.homebrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
                    export DOCKER_HOST="unix://\(core.sock)"
                    echo "\(Array(toResume).joined(separator: " "))" | xargs \(core.dockerPath) unpause 2>/dev/null
                    """
                    let unpauseTask = Process()
                    unpauseTask.environment = AppDelegate.toolEnvironment
                    unpauseTask.launchPath = "/bin/sh"
                    unpauseTask.arguments = ["-c", unpauseScript]
                    try unpauseTask.run()
                    unpauseTask.waitUntilExit()
                    NSLog("[DockerBar] 成功恢复专属容器: \(toResume)")
                }
            } catch {
                NSLog("[DockerBar] 执行恢复容器出错: \(error)")
            }

            DispatchQueue.main.async {
                self.pausedByDockerBarIds.removeAll()
                self.toggleContainersMenuItem?.title = "暂停所有容器 (Pause All)"
            }
            self.refreshContainersCount()
        }
    }

    // 在 Terminal 里执行一条 shell 命令（shell 命令里的反斜杠和双引号要为 AppleScript 转义）
    func runInTerminal(_ shellCommand: String) {
        let task = Process()
        task.environment = AppDelegate.toolEnvironment
        task.launchPath = "/usr/bin/osascript"
        task.arguments = [
            "-e", "tell application \"Terminal\" to activate",
            "-e", "tell application \"Terminal\" to do script \"" + appleScriptEscape(shellCommand) + "\""
        ]
        try? task.run()
    }

    @objc func openTerminal() {
        let core = CoreBackend.current
        // 先清掉 shell 配置里可能设置的 DOCKER_CONTEXT（它优先级高于 DOCKER_HOST）
        runInTerminal("unset DOCKER_CONTEXT; export DOCKER_HOST=" + shellQuote("unix://" + core.sock) + "; " + shellQuote(core.dockerPath) + " ps")
    }

    @objc func openLogs() {
        let core = CoreBackend.current
        if let folder = core.logFallbackFolder, !FileManager.default.fileExists(atPath: core.logPath) {
            // 日志文件还没生成，改为打开日志文件夹
            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = [folder]
            try? task.run()
            return
        }
        runInTerminal("tail -n 50 -f " + shellQuote(core.logPath))
    }

    @objc func showAbout() {
        let alert = NSAlert()
        alert.messageText = "DockerBar v1.1.0"
        alert.informativeText = "极轻量、原生的 macOS 状态栏 Docker 容器生命周期管理工具。\n\n特点：\n• 进程强生命周期绑定（退出即彻底释放资源）\n• 内核管道看门狗防孤儿进程\n• 一键冻结与秒级唤醒容器 (Pause / Resume)\n• 支持切换核心：Colima / OrbStack / Docker Desktop\n• 极低内存常驻 (~15MB)\n\n开源协议: MIT License"
        alert.addButton(withTitle: "确定")
        alert.runModal()
    }

    @objc func quitApp() {
        isBusy = true
        updateStatusDisplay(status: "stopping")
        DispatchQueue.global(qos: .userInitiated).async {
            self.reclaimDockerProcesses()
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
