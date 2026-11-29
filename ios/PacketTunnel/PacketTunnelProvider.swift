import Darwin
import Foundation
import Network
import NetworkExtension
import ObjectiveC
import UIKit
import os.log

#if canImport(Mihomelib)
import Mihomelib
#endif

enum RawIO {
    static func write(_ fd: Int32, _ text: String) {
        guard fd >= 0 else { return }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, base + off, buf.count - off)
                if n > 0 {
                    off += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                break
            }
        }
    }
}

enum TunnelDiag {
    private static let lock = NSLock()
    private static var memory: [String] = []
    private static let maxMemory = 400
    private static let appGroupId = "group.top.moneyfly.app"
    private static let start = Date()

    private static let diagFd = openShared("tunnel.log")
    private static let kernelFd = openShared("kernel.log")

    private static func openShared(_ name: String) -> Int32 {
        guard let container = sharedContainer() else { return -1 }
        return open(container.appendingPathComponent(name).path,
                    O_WRONLY | O_CREAT | O_APPEND, 0o644)
    }

    private static func sharedContainer() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupId)
    }

    static func log(_ message: String) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let line = "[\(ms)ms] \(message)"
        lock.lock()
        memory.append(line)
        if memory.count > maxMemory { memory.removeFirst(memory.count - maxMemory) }
        lock.unlock()
        RawIO.write(diagFd, line + "\n")
    }

    private static var beatsOnDisk = 0

    static func heartbeat(seq: Int, rssMB: Double) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let line = "[\(ms)ms] ♥ 心跳 #\(seq) 进程存活 RSS=\(String(format: "%.1f", rssMB))MB"
        lock.lock()
        memory.append(line)
        if memory.count > maxMemory { memory.removeFirst(memory.count - maxMemory) }
        let onDisk = beatsOnDisk < 20
        if onDisk { beatsOnDisk += 1 }
        lock.unlock()
        if onDisk { RawIO.write(diagFd, line + "\n") }
    }

    static var trace: String {
        lock.lock()
        defer { lock.unlock() }
        var out = memory.joined(separator: "\n")
        if !kernelRing.isEmpty {
            out += "\n[内核日志尾部]\n" + kernelRing.joined(separator: "\n")
        }
        return out
    }

    private static var kernelRing: [String] = []
    private static let maxKernelRing = 120
    private static var kernelBytes = 0
    private static let maxKernelBytes = 1024 * 1024

    static func appendKernel(_ text: String) {
        let lines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        lock.lock()
        kernelRing.append(contentsOf: lines)
        if kernelRing.count > maxKernelRing {
            kernelRing.removeFirst(kernelRing.count - maxKernelRing)
        }
        kernelBytes += text.utf8.count
        let rotate = kernelBytes > maxKernelBytes
        if rotate { kernelBytes = 0 }
        lock.unlock()
        if rotate { _ = ftruncate(kernelFd, 0) }
        RawIO.write(kernelFd, text.hasSuffix("\n") ? text : text + "\n")
    }

    static var appGroupPath: String? { sharedContainer()?.path }

    static var stderrPath: String? {
        sharedContainer()?.appendingPathComponent("go-stderr.log").path
    }

    private static var stdioCaptured = false

    static func captureStdio() {
        guard !stdioCaptured else { return }
        stdioCaptured = true
        guard let container = sharedContainer() else { return }
        let path = container.appendingPathComponent("go-stderr.log").path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? Int, size > 512 * 1024 {
            try? FileManager.default.removeItem(atPath: path)
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        dup2(fd, 1)
        dup2(fd, 2)
        if fd > 2 { close(fd) }
        let stamp = ISO8601DateFormatter().string(from: Date())
        RawIO.write(2, "\n=== 隧道进程启动 pid=\(getpid()) \(stamp) ===\n")
        log("内核 stdout/stderr 已接管 → go-stderr.log（Go 崩溃转储也会落这里）")
    }

    static func stderrTail(lines: Int = 80) -> String {
        guard let path = stderrPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        if all.count <= lines { return text }
        return all.suffix(lines).joined(separator: "\n")
    }
}

final class PacketBridge {
    private let flow: NEPacketTunnelFlow
    let kernelFd: Int32
    private let bridgeFd: Int32
    private var running = true
    private let queue = DispatchQueue(label: "top.moneyfly.tunnel.bridge")
    private var outPackets = 0   // App → 内核
    private var inPackets = 0    // 内核 → App
    private var dropped = 0
    private var gateOpen = false

    func openGate() { gateOpen = true }

    init?(flow: NEPacketTunnelFlow) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            TunnelDiag.log("✗ socketpair 创建失败 errno=\(errno)")
            return nil
        }
        self.flow = flow
        self.bridgeFd = fds[0]
        self.kernelFd = fds[1]
        // 桥这侧用 poll 等数据，非阻塞写；内核侧由 sing-tun 自己 SetNonblock(false)
        _ = fcntl(bridgeFd, F_SETFL, O_NONBLOCK)
        TunnelDiag.log("✓ 用户态桥就绪：内核 fd=\(kernelFd) 桥 fd=\(bridgeFd)")
    }

    func start() {
        queue.async { [weak self] in self?.bridgeLoop() }
        pumpFromFlow()
    }

    func stop() {
        running = false
        close(bridgeFd)
        close(kernelFd)
    }

    var stats: String {
        "桥统计：App→内核 \(outPackets) 包 / 内核→App \(inPackets) 包 / 丢弃 \(dropped)"
    }

    private func bridgeLoop() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        while running {
            var pfd = pollfd(fd: bridgeFd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
            if ready <= 0 { continue }
            let n = recv(bridgeFd, &buf, buf.count, 0)
            if n > PacketBridge.headerLength {
                let af = Int32(buf[3])
                let packet = Data(buf[PacketBridge.headerLength..<Int(n)])
                inPackets += 1
                flow.writePackets([packet], withProtocols: [NSNumber(value: af)])
                if inPackets % 50 == 0 { TunnelDiag.log(stats) }
            } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                TunnelDiag.log("✗ 桥 recv 失败 errno=\(errno)")
                break
            }
        }
    }

    private func pumpFromFlow() {
        flow.readPackets { [weak self] packets, protocols in
            guard let self, self.running else { return }
            for (i, packet) in packets.enumerated() {
                // 内核还没起来：照样把 flow 排空（不排空会让隧道看起来僵死），
                // 但不投喂内核 —— 见 gateOpen 的说明
                if !self.gateOpen {
                    self.dropped += 1
                    continue
                }
                let af: Int32 = i < protocols.count ? protocols[i].int32Value : AF_INET
                var framed = Data([0, 0, 0, UInt8(truncatingIfNeeded: af)])
                framed.append(packet)
                let sent = framed.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return send(self.bridgeFd, base, framed.count, 0)
                }
                if sent < 0 { self.dropped += 1 } else { self.outPackets += 1 }
                if self.outPackets % 50 == 0 { TunnelDiag.log(self.stats) }
            }
            if self.running { self.pumpFromFlow() }
        }
    }

    static let headerLength = 4
}

class PacketTunnelProvider: NEPacketTunnelProvider {

    private let log = OSLog(subsystem: "top.moneyfly.app.tunnel", category: "tunnel")

    private var bridge: PacketBridge?
    private let appGroupId = "group.top.moneyfly.app"

    private var logPump: DispatchSourceTimer?
    private let logQueue = DispatchQueue(label: "top.moneyfly.tunnel.logpump")

    private var pathMonitor: NWPathMonitor?
    private var boundInterface: String?
    private var apiPort = 9090
    private var apiSecret = ""

    // MARK: - 生命周期

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        // 第一件事：接管 stdout/stderr。Go 的致命错误/崩溃转储全在 fd 2 上，
        // 扩展进程里没人接就永远查不到（真机「内核静默暴毙」只有这一条取证路）。
        TunnelDiag.captureStdio()
        TunnelDiag.log("=== startTunnel 进入 ===")
        TunnelDiag.log("系统=\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            + " 机型=\(Self.hardwareModel())")
        TunnelDiag.log("App Group 容器: \(TunnelDiag.appGroupPath ?? "<不可用>")")
        TunnelDiag.log("启动前 RSS=\(Self.rssText())")
        TunnelDiag.log("系统物理路径: status=\(defaultPath?.status.rawValue ?? -1)")
        TunnelDiag.log("物理接口候选: \(Self.interfaceCandidates().joined(separator: ","))")
        startHeartbeat()

        // 立刻把「扩展已被系统拉起」这件事写进共享文件：即使后面任何一步失败，
        // App 侧也能凭这条区分「扩展根本没起来」和「扩展起来了但某步失败」。
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol else {
            TunnelDiag.log("✗ protocolConfiguration 类型不对")
            completionHandler(tunnelError("缺少隧道配置（protocolConfiguration）"))
            return
        }
        let conf = proto.providerConfiguration ?? [:]
        TunnelDiag.log("providerConfiguration keys: \(conf.keys.sorted())")
        let apiPortValue = (conf["apiPort"] as? NSNumber)?.intValue ?? 9090
        TunnelDiag.log("apiPort=\(apiPortValue)")

        // 配置正文：优先 App Group 共享文件（订阅可能很大，不适合塞进
        // providerConfiguration），回退内联字符串。
        var configText: String?
        var configSource = "none"
        if let path = conf["configPath"] as? String, !path.isEmpty {
            if let s = try? String(contentsOfFile: path, encoding: .utf8), !s.isEmpty {
                configText = s
                configSource = "file:\(path)"
            } else {
                TunnelDiag.log("✗ 共享配置文件不可读: \(path)")
            }
        }
        if configText == nil, let inline = conf["configInline"] as? String, !inline.isEmpty {
            configText = inline
            configSource = "inline"
        }
        guard let yaml = configText, !yaml.isEmpty else {
            TunnelDiag.log("✗ 没有可用配置（App Group 与内联都为空）")
            completionHandler(tunnelError("缺少内核配置（config.yaml 不可读）"))
            return
        }
        TunnelDiag.log("配置来源=\(configSource) 字节=\(yaml.utf8.count)")

        // 关键修复：把内核出站流量**钉在物理接口上**。
        //
        // iOS 上隧道一起来，系统的默认路由就指向我们自己的隧道；mihomo 的
        // `auto-detect-interface` 会探到「默认接口 = 我们的隧道」，于是把自己
        // 的出站 socket 绑到隧道上 → 出站包被自己的隧道抓回来 → 内核再把它们
        // 转出去 → 无限自环。真机表现：内核刚起就静默死亡（内存/CPU 爆掉被系统
        // 杀掉），没有任何日志。
        //
        // 而 mihomo 里「同名才拦」的自环守卫（default interface == tun name）
        // 在 fd 注入场景下永远不会命中：socketpair 没有 utun 名字，tunName 只能
        // 是兜底值 "Meta"，和真实的隧道接口名对不上。
        //
        //        `interface-name` 的优先级高于 auto-detect（dialer.go：先看
        // DefaultInterface，为空才问 finder），所以这里显式写入物理接口名即可。
        apiPort = apiPortValue
        // 端口对齐：真机日志里出现过 App 连 127.0.0.1:60234（Connection refused）
        // 而内核实际监听 9090 —— 两边端口不一致时「切换模式 / 测速 / 流量」全部
        // 失败。这里直接把配置里的 external-controller 改写成 App 传来的端口，
        // 保证内核监听的端口就是 App 会去连的端口。
        var controllerFixed = yaml
        if let rewritten = Self.rewritingControllerPort(yaml, port: apiPortValue) {
            controllerFixed = rewritten
            TunnelDiag.log("external-controller 已对齐到 127.0.0.1:\(apiPortValue)")
        } else {
            TunnelDiag.log("⚠ 配置里没找到 external-controller，内核端口可能不等于 \(apiPortValue)")
        }
        apiSecret = Self.extractSecret(from: controllerFixed)
        var effectiveYaml = controllerFixed
        if let iface = Self.pickPhysicalInterface() {
            effectiveYaml = Self.injectingInterfaceName(controllerFixed, iface)
            boundInterface = iface
            TunnelDiag.log("内核出站绑定 interface-name=\(iface)（防自环）")
        } else {
            TunnelDiag.log("⚠ 取不到物理接口名（defaultPath.availableInterfaces 为空）"
                + " → 内核出站不绑定接口，存在自环风险")
        }
        TunnelDiag.log("内核关键配置: \(Self.summarizeConfig(effectiveYaml))")

        // 工作目录（可写）：扩展自己的 Application Support。
        let home = ensureHomeDir()
        TunnelDiag.log("homeDir=\(home)")
        seedGeoFiles(into: home)

        // 下发 tunnel 网络参数。
        // IPv4 用 fake-ip 网段 198.18.0.0/16（与生成配置里的
        // fake-ip-range 198.18.0.1/16 一致）；DNS 指向 198.18.0.2，
        // 内核用 dns-hijack any:53 接管。
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        ipv4.excludedRoutes = Self.localExcludedRoutes
        settings.ipv4Settings = ipv4
        settings.dnsSettings = NEDNSSettings(servers: ["198.18.0.2"])
        settings.mtu = 1500

        TunnelDiag.log("调用 setTunnelNetworkSettings …")
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                TunnelDiag.log("✗ setTunnelNetworkSettings 失败: \(error.localizedDescription)")
                os_log("setTunnelNetworkSettings 失败: %{public}@", log: self.log,
                       type: .error, error.localizedDescription)
                completionHandler(error)
                return
            }
            TunnelDiag.log("setTunnelNetworkSettings 成功")
            // 关键设计：**隧道参数下发成功即报告就绪**，内核随后异步启动。
            //
            // 之前是在内核 Start 返回后才 completionHandler —— 一旦 Start 卡住或
            // 失败，NE 会话会一直停在 connecting：App 既拿不到「已连接」，也无法用
            // sendProviderMessage 向扩展索取诊断（会话未就绪时该调用不可用），
            // 现场就变成「20 秒后内核启动超时」且**没有任何线索**（真机实测）。
            //
            // 现在语义清晰分层：
            //  - NE 状态 connected = 隧道接口与路由就绪（这是系统关心的）
            //  - App 侧「已连接」= Clash API 可达（由 Dart 就绪探测决定，逻辑不变）
            // 内核启动失败时用 cancelTunnelWithError 主动拿下隧道，并把原因写进轨迹。
            completionHandler(nil)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                do {
                    let acquired = try self.acquireKernelFd()
                    let fd = acquired.fd
                    self.bridge = acquired.bridge
                    TunnelDiag.log("取得隧道 fd=\(fd)"
                        + (acquired.bridge == nil ? "（直连）" : "（用户态桥）"))
                    // 先起日志抽取：mihomo 的 Logs() 用的是独立锁，
                    // Start 卡住/失败期间也能读到启动日志（含它卡在哪一步）
                    self.startLogPump()
                    TunnelDiag.log("调用内核前 RSS=\(Self.rssText())")
                    let t0 = Date()
                    try self.startEngine(home: home, yaml: effectiveYaml, fd: fd)
                    TunnelDiag.log("✓ 内核启动完成（耗时 "
                        + "\(Int(Date().timeIntervalSince(t0) * 1000))ms）RSS=\(Self.rssText())")
                    // 内核已按配置起好（出站绑定已在解析阶段生效）→ 放行数据包
                    self.bridge?.openGate()
                    self.probeApi(port: apiPortValue)
                    self.startPathWatch()
                } catch {
                    TunnelDiag.log("✗ 内核启动失败: \(error.localizedDescription)")
                    self.attachCrashContext()
                    // 拿掉隧道，让 App 侧立刻看到 disconnected + 本次轨迹
                    self.cancelTunnelWithError(error)
                }
            }
        }
    }

    private func attachCrashContext() {
        TunnelDiag.log("失败时 RSS=\(Self.rssText())")
        let tail = TunnelDiag.stderrTail(lines: 80)
        if tail.isEmpty {
            TunnelDiag.log("内核 stderr: 空（内核没来得及输出任何东西 —— "
                + "更像进程被系统直接杀掉，而不是内核自己报错）")
        } else {
            TunnelDiag.log("内核 stderr 尾部（含 Go 崩溃转储）:\n\(tail)")
        }
    }

    // MARK: - 进程自检（内存 / 心跳 / 物理接口）

    static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / (1024 * 1024)
    }

    static func rssText() -> String {
        String(format: "%.1fMB", residentMB())
    }

    private var heartbeatThread: Thread?
    private var heartbeatStop = false

    private func startHeartbeat() {
        guard heartbeatThread == nil else { return }
        heartbeatStop = false
        let t = Thread { [weak self] in
            var seq = 0
            while let self, !self.heartbeatStop {
                seq += 1
                let rss = Self.residentMB()
                if seq % 2 == 0 { TunnelDiag.heartbeat(seq: seq / 2, rssMB: rss) }
                // 每 10 拍（约 5s）校验一次内核是否还在跑：进程活着但内核已死
                // 是最隐蔽的「假连接」—— App 侧 /version 走回环也可能失败，但
                // NEVPNStatus 仍是 connected。这里主动拿下隧道，交给按需规则重建。
                if seq % 10 == 0 {
                    #if canImport(Mihomelib)
                    if !MihomelibRunning() {
                        TunnelDiag.log("heartbeat: 内核已停止 → cancelTunnelWithError")
                        DispatchQueue.main.async {
                            self.cancelTunnelWithError(
                                self.tunnelError("内核已停止运行（heartbeat 检测）"))
                        }
                        break
                    }
                    #endif
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        t.name = "moneyfly-heartbeat"
        t.stackSize = 256 * 1024
        heartbeatThread = t
        t.start()
    }

    private func stopHeartbeat() {
        heartbeatStop = true
        heartbeatThread = nil
    }

    static func interfaceCandidates() -> [String] {
        var names: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return names }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = cur.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            guard !Self.isVirtualInterface(name), !names.contains(name) else { continue }
            names.append(name)
        }
        let en = names.filter { $0.hasPrefix("en") }.sorted()
        let cell = names.filter { $0.hasPrefix("pdp_ip") }.sorted()
        let rest = names.filter { !en.contains($0) && !cell.contains($0) }.sorted()
        return en + cell + rest
    }

    static func isVirtualInterface(_ name: String) -> Bool {
        let banned = ["utun", "ipsec", "lo", "gif", "stf", "awdl", "llw",
                      "bridge", "nan", "p2p", "vmenet"]
        return banned.contains { name.hasPrefix($0) }
    }

    static func pickPhysicalInterface(timeout: TimeInterval = 1.5) -> String? {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "moneyfly.path.pick")
        monitor.start(queue: queue)
        defer { monitor.cancel() }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let path = monitor.currentPath
            if path.status == .satisfied {
                let candidates = path.availableInterfaces.filter { !isVirtualInterface($0.name) }
                let wanted: NWInterface.InterfaceType? =
                    path.usesInterfaceType(.wifi) ? .wifi
                    : path.usesInterfaceType(.cellular) ? .cellular
                    : path.usesInterfaceType(.wiredEthernet) ? .wiredEthernet
                    : nil
                if let wanted, let hit = candidates.first(where: { $0.type == wanted }) {
                    TunnelDiag.log("物理出口接口=\(hit.name)（path: wifi=\(path.usesInterfaceType(.wifi)) cellular=\(path.usesInterfaceType(.cellular))）")
                    return hit.name
                }
                if let first = candidates.first {
                    TunnelDiag.log("物理出口接口=\(first.name)（按候选顺序）")
                    return first.name
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let fallback = interfaceCandidates().first
        TunnelDiag.log("⚠ 没等到 satisfied path，退回候选表第一个: \(fallback ?? "无")")
        return fallback
    }

    static func rewritingControllerPort(_ yaml: String, port: Int) -> String? {
        var lines = yaml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let idx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("external-controller:")
        }) else { return nil }
        let indent = lines[idx].prefix { $0 == " " || $0 == "-" }
        lines[idx] = "\(indent)external-controller: 127.0.0.1:\(port)"
        return lines.joined(separator: "\n")
    }

    static func injectingInterfaceName(_ yaml: String, _ name: String) -> String {
        var lines = yaml.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        // 同时把 tun.auto-detect-interface 关掉：否则内核的 monitor 会覆盖我们
        // 注入的 interface-name（真机日志里它就改成了 pdp_ip0）。
        lines = lines.map { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("auto-detect-interface:") { return "" }
            if t.hasPrefix("interface-name:") { return "" }
            return line
        }.filter { !$0.isEmpty }
        lines.append("interface-name: \(name)")
        return lines.joined(separator: "\n")
    }

    static func summarizeConfig(_ yaml: String) -> String {
        let keys = ["mode:", "log-level:", "log-level:", "interface-name:",
                    "auto-detect-interface:", "recvmsgx:", "mtu:", "stack:",
                    "file-descriptor:", "enable:", "auto-route:"]
        var picked: [String] = []
        var inTun = false
        for raw in yaml.split(separator: "\n") {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("tun:") { inTun = true; picked.append("tun:"); continue }
            if !line.hasPrefix(" ") { inTun = false }
            if keys.contains(where: { trimmed.hasPrefix($0) }) {
                if line.hasPrefix(" ") && !inTun { continue }
                picked.append(trimmed)
            }
            if picked.count > 24 { break }
        }
        return picked.joined(separator: " ")
    }

    static func extractSecret(from yaml: String) -> String {
        for raw in yaml.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("secret:") else { continue }
            return line.dropFirst("secret:".count)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        }
        return ""
    }

    private func startPathWatch() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            guard self.pathMonitor != nil else { return }
            let next = path.availableInterfaces
                .map(\.name)
                .first { !Self.isVirtualInterface($0) }
                ?? Self.interfaceCandidates().first
            guard let next, next != self.boundInterface else { return }
            TunnelDiag.log("网络切换：物理接口 \(self.boundInterface ?? "-") → \(next)，热更新内核出站绑定")
            self.boundInterface = next
            self.patchInterfaceName(next)
        }
        monitor.start(queue: DispatchQueue(label: "top.moneyfly.tunnel.pathwatch"))
        pathMonitor = monitor
        TunnelDiag.log("网络路径监控已启动（当前绑定 \(boundInterface ?? "-")）")
    }

    private func stopPathWatch() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func patchInterfaceName(_ name: String) {
        guard let url = URL(string: "http://127.0.0.1:\(apiPort)/configs") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PATCH"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiSecret.isEmpty {
            req.setValue("Bearer \(apiSecret)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["interface-name": name])
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if let err {
                TunnelDiag.log("接口热更新失败: \(err.localizedDescription)")
            } else {
                TunnelDiag.log("接口热更新 → \(name) HTTP "
                    + "\((resp as? HTTPURLResponse)?.statusCode ?? -1)")
            }
        }.resume()
    }

    private func probeApi(port: Int) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/version") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err {
                TunnelDiag.log("API 自检(扩展内) 失败: \(err.localizedDescription)")
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            TunnelDiag.log("API 自检(扩展内) HTTP \(code) \(body.prefix(80))")
        }.resume()
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        TunnelDiag.log("=== stopTunnel reason=\(reason.rawValue) === RSS=\(Self.rssText())")
        os_log("stopTunnel reason=%d", log: log, type: .info, reason.rawValue)
        stopHeartbeat()
        stopPathWatch()
        stopLogPump()
        #if canImport(Mihomelib)
        MihomelibStop()
        #endif
        // 用户态桥必须显式关掉：否则 socketpair 的两个 fd 会留在扩展进程里
        if let bridge {
            TunnelDiag.log(bridge.stats)
            bridge.stop()
            self.bridge = nil
        }
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data,
                                  completionHandler: ((Data?) -> Void)?) {
        let cmd = String(data: messageData, encoding: .utf8) ?? ""
        switch cmd {
        case "status":
            var running = false
            #if canImport(Mihomelib)
            running = MihomelibRunning()
            #endif
            TunnelDiag.log("handleAppMessage(status) → \(running ? "running" : "stopped")")
            completionHandler?(running ? Data("running".utf8) : Data("stopped".utf8))
        case "version":
            #if canImport(Mihomelib)
            completionHandler?(Data(MihomelibVersion().utf8))
            #else
            completionHandler?(Data("unknown".utf8))
            #endif
        case "diag":
            // 关键诊断通道：App 侧连接失败时拉取本扩展的启动轨迹
            TunnelDiag.log("handleAppMessage(diag) 被调用")
            completionHandler?(Data(TunnelDiag.trace.utf8))
        default:
            completionHandler?(nil)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        TunnelDiag.log("sleep")
        completionHandler()
    }

    override func wake() {
        TunnelDiag.log("wake")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            #if canImport(Mihomelib)
            if !MihomelibRunning() {
                TunnelDiag.log("wake: 内核已停止 → cancelTunnelWithError")
                self.cancelTunnelWithError(self.tunnelError("唤醒后内核未运行"))
                return
            }
            #endif
            // 唤醒后物理出口可能已变（Wi-Fi↔蜂窝）：重新挑接口并热更新内核绑定，
            // 否则内核仍绑在旧网卡上 → 所有出站 i/o timeout（假连接）。
            if let iface = Self.pickPhysicalInterface() {
                self.boundInterface = iface
                self.patchInterfaceName(iface)
            }
        }
    }

    // MARK: - 内核

    private func startEngine(home: String, yaml: String, fd: Int32) throws {
        #if canImport(Mihomelib)
        let data = Data(yaml.utf8)
        TunnelDiag.log("调用 MihomelibStart（内核版本 \(MihomelibVersion())）…")
        let began = Date()
        // gomobile 生成的是 C 函数 `BOOL MihomelibStart(..., NSError**)`，
        // Swift 不会自动转成 throws，需显式传 error 指针。
        var err: NSError?
        let ok = MihomelibStart(home, data, fd, &err)
        let cost = Int(Date().timeIntervalSince(began) * 1000)
        if !ok {
            let why = err?.localizedDescription ?? "未知错误"
            TunnelDiag.log("✗ MihomelibStart 返回失败（\(cost)ms）: \(why)")
            throw tunnelError("内核启动失败：\(why)")
        }
        TunnelDiag.log("✓ MihomelibStart 成功（\(cost)ms）")
        #else
        TunnelDiag.log("✗ 此构建未链接 Mihomelib.xcframework")
        throw tunnelError("此构建未包含内核（Mihomelib.xcframework 缺失）")
        #endif
    }

    private struct FdHit {
        let fd: Int32
        let source: String
    }

    private static let flowFdPaths = [
        "socket.fileDescriptor",
        "socket.fd",
        "socket._fileDescriptor",
        "socket.fileDescriptor.fileDescriptor",
        "_socket.fileDescriptor",
        "_socket.fd",
        "socket.socket.fileDescriptor",
        "tunnelFlow.socket.fileDescriptor",
        "socket.fileDescriptor.fileDescriptor.fileDescriptor",
    ]

    private static let providerFdPaths = [
        "tunnelFileDescriptor",
        "_tunnelFileDescriptor",
        "socket.fileDescriptor",
        "packetFlow.socket.fileDescriptor",
    ]

    private func acquireKernelFd() throws -> (fd: Int32, bridge: PacketBridge?) {
        // 直连只做一次短探测（0.5s）：真机实测 iOS 16.6.1 上 `_socket` 恒为 nil，
        // 等久了只是白拖慢连接；但其它 iOS 版本上它可能一次就成（省掉一次用户态拷贝）
        if let fd = try? tunnelFileDescriptor(timeout: 0.5) {
            return (fd, nil)
        }
        TunnelDiag.log("直连 fd 不可得 → 改用 socketpair 用户态桥（只用文档 API）")
        guard let bridge = PacketBridge(flow: packetFlow) else {
            throw tunnelError("无法建立隧道 fd，且用户态桥创建失败")
        }
        bridge.start()
        return (bridge.kernelFd, bridge)
    }

    private func tunnelFileDescriptor(timeout: TimeInterval = 6) throws -> Int32 {
        let started = Date()
        var attempt = 0
        var kicked = false
        while Date().timeIntervalSince(started) < timeout {
            attempt += 1
            if let hit = probeTunnelFd() {
                TunnelDiag.log("取得隧道 fd=\(hit.fd)（来源=\(hit.source)，第 \(attempt) 次尝试，"
                    + "耗时 \(Int(Date().timeIntervalSince(started) * 1000))ms）")
                return hit.fd
            }
            if !kicked && attempt >= 3 {
                kicked = true
                TunnelDiag.log("fd 仍为空 → kick packetFlow.readPackets 强制建立内部 socket")
                kickPacketFlow()
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        dumpTunnelStructure()
        throw tunnelError("无法获取隧道 fd（已轮询 \(attempt) 次 / \(Int(timeout))s；"
            + "packetFlow 与 provider 的真实结构已写入诊断轨迹）")
    }

    private func probeTunnelFd() -> FdHit? {
        for p in Self.flowFdPaths {
            if let fd = Self.intValue(of: packetFlow, keyPath: p), fd > 2 {
                return FdHit(fd: fd, source: "packetFlow.\(p)")
            }
        }
        for p in Self.providerFdPaths {
            if let fd = Self.intValue(of: self, keyPath: p), fd > 2 {
                return FdHit(fd: fd, source: "provider.\(p)")
            }
        }
        if let fd = Self.runtimeFindFd(in: packetFlow, depth: 0) {
            return FdHit(fd: fd, source: "runtime(packetFlow)")
        }
        if let fd = Self.runtimeFindFd(in: self, depth: 0) {
            return FdHit(fd: fd, source: "runtime(provider)")
        }
        return nil
    }

    private func kickPacketFlow() {
        packetFlow.readPackets { _, _ in
            TunnelDiag.log("kick 完成（readPackets 返回，socket 应已建立）")
        }
    }

    // MARK: - 安全取属性（绝不因为 key 不存在而崩扩展）

    private static func isKvcSafeIvar(_ ivar: Ivar) -> Bool {
        guard let encPtr = ivar_getTypeEncoding(ivar),
              let first = String(cString: encPtr).first else { return false }
        return "@cislqCISLQfdB".contains(first)
    }

    private static func hasIvar(_ obj: AnyObject, _ name: String) -> Bool {
        var cls: AnyClass? = object_getClass(obj)
        while let c = cls {
            var count: UInt32 = 0
            if let ivars = class_copyIvarList(c, &count) {
                for i in 0..<Int(count) {
                    if let n = ivar_getName(ivars[i]), String(cString: n) == name {
                        free(ivars)
                        return true
                    }
                }
                free(ivars)
            }
            cls = class_getSuperclass(c)
        }
        return false
    }

    private static func safeGet(_ obj: AnyObject, _ segment: String) -> Any? {
        if obj.responds(to: NSSelectorFromString(segment)) {
            return obj.value(forKey: segment)
        }
        let candidates = ["_\(segment)", segment]
        if candidates.contains(where: { hasIvar(obj, $0) }) {
            return obj.value(forKey: segment)
        }
        return nil
    }

    private static func intValue(of obj: AnyObject, keyPath: String) -> Int32? {
        var current: AnyObject? = obj
        for seg in keyPath.split(separator: ".") {
            guard let cur = current else { return nil }
            guard let next = safeGet(cur, String(seg)) else { return nil }
            current = next as AnyObject
        }
        guard let v = current else { return nil }
        if let n = v as? NSNumber { return n.int32Value }
        if let i = v as? Int { return Int32(i) }
        if let i = v as? Int32 { return i }
        if let i = v as? Int64 { return Int32(i) }
        if let i = v as? UInt32 { return Int32(i) }
        return nil
    }

    private static func runtimeFindFd(in obj: AnyObject, depth: Int) -> Int32? {
        guard depth <= 3 else { return nil }
        var cls: AnyClass? = object_getClass(obj)
        var visited = 0
        while let c = cls, visited < 6 {
            visited += 1
            var count: UInt32 = 0
            if let ivars = class_copyIvarList(c, &count) {
                for i in 0..<Int(count) {
                    guard let namePtr = ivar_getName(ivars[i]) else { continue }
                    let name = String(cString: namePtr)
                    let lower = name.lowercased()
                    let looksLikeFd = lower.contains("fd") || lower.contains("filedescriptor")
                        || lower.contains("socket") || lower.contains("tunnel")
                    guard looksLikeFd, isKvcSafeIvar(ivars[i]) else { continue }
                    if let v = safeGet(obj, name.hasPrefix("_") ? String(name.dropFirst()) : name) {
                        if let n = v as? NSNumber, n.int32Value > 2 { free(ivars); return n.int32Value }
                        if let n = v as? Int, n > 2 { free(ivars); return Int32(n) }
                        let child = v as AnyObject
                        if String(describing: type(of: child)).hasPrefix("NS") == false
                            || String(describing: type(of: child)).hasPrefix("NE") {
                            if let fd = runtimeFindFd(in: child, depth: depth + 1) {
                                free(ivars)
                                return fd
                            }
                        }
                    }
                }
                free(ivars)
            }
            cls = class_getSuperclass(c)
        }
        return nil
    }

    private func dumpTunnelStructure() {
        TunnelDiag.log("—— packetFlow 结构（取不到 fd 时供定位）——")
        TunnelDiag.log(Self.describe(packetFlow, depth: 0))
        TunnelDiag.log("—— provider 结构 ——")
        TunnelDiag.log(Self.describe(self, depth: 0))
    }

    private static func describe(_ obj: AnyObject, depth: Int) -> String {
        guard depth <= 2 else { return "…" }
        let indent = String(repeating: "  ", count: depth)
        var lines = ["\(indent)\(type(of: obj)) {"]
        var cls: AnyClass? = object_getClass(obj)
        var visited = 0
        while let c = cls, visited < 4 {
            visited += 1
            var count: UInt32 = 0
            if let ivars = class_copyIvarList(c, &count) {
                for i in 0..<Int(count) {
                    guard let namePtr = ivar_getName(ivars[i]) else { continue }
                    let name = String(cString: namePtr)
                    let type = ivar_getTypeEncoding(ivars[i]).map { String(cString: $0) } ?? "?"
                    let plain = name.hasPrefix("_") ? String(name.dropFirst()) : name
                    var valueDesc = "<非 KVC 类型，跳过取值>"
                    if isKvcSafeIvar(ivars[i]), let v = safeGet(obj, plain) {
                        valueDesc = "<取不到>"
                        if let n = v as? NSNumber {
                            valueDesc = "\(n)"
                        } else {
                            valueDesc = String(describing: v)
                            if valueDesc.count > 80 { valueDesc = String(valueDesc.prefix(80)) + "…" }
                            lines.append("\(indent)  \(name): \(type) = \(valueDesc)")
                            lines.append(describe(v as AnyObject, depth: depth + 1))
                            continue
                        }
                    } else if isKvcSafeIvar(ivars[i]) {
                        valueDesc = "<取不到>"
                    }
                    lines.append("\(indent)  \(name): \(type) = \(valueDesc)")
                }
                free(ivars)
            }
            cls = class_getSuperclass(c)
        }
        lines.append("\(indent)}")
        return lines.joined(separator: "\n")
    }

    private static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        return mirror.children.reduce(into: "") { acc, el in
            if let v = el.value as? Int8, v != 0 { acc.append(Character(UnicodeScalar(UInt8(v)))) }
        }
    }

    private static var localExcludedRoutes: [NEIPv4Route] {
        [
            NEIPv4Route(destinationAddress: "127.0.0.0", subnetMask: "255.0.0.0"),
            NEIPv4Route(destinationAddress: "10.0.0.0", subnetMask: "255.0.0.0"),
            NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
            NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
        ]
    }

    // MARK: - 目录与 geo

    private func ensureHomeDir() -> String {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("mihomo", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.path
    }

    private func seedGeoFiles(into home: String) {
        let fm = FileManager.default
        for name in ["country.mmdb", "geosite.dat", "cn.mrs"] {
            let dest = (home as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: dest),
               let attrs = try? fm.attributesOfItem(atPath: dest),
               let size = attrs[.size] as? Int, size > 0 {
                let srcSize = Bundle.main.path(forResource: name, ofType: nil)
                    .flatMap { (try? fm.attributesOfItem(atPath: $0))?[.size] as? Int }
                if srcSize == nil || srcSize == size {
                    TunnelDiag.log("geo \(name) 已在位（\(size)B）")
                    continue
                }
                TunnelDiag.log("geo \(name) 版本变化（\(size)B → \(srcSize!)B），覆盖")
            }
            guard let src = Bundle.main.path(forResource: name, ofType: nil) else {
                TunnelDiag.log("✗ geo 缺失于扩展 bundle: \(name)（规则将降级）")
                continue
            }
            try? fm.removeItem(atPath: dest)
            do {
                try fm.copyItem(atPath: src, toPath: dest)
                let size = ((try? fm.attributesOfItem(atPath: dest))?[.size] as? Int) ?? 0
                TunnelDiag.log("geo \(name) 已复制（\(size)B）")
            } catch {
                TunnelDiag.log("✗ geo 复制失败 \(name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 内核日志抽取

    private func startLogPump() {
        stopLogPump()
        if TunnelDiag.appGroupPath == nil {
            TunnelDiag.log("App Group 不可用：内核日志只保留在内存轨迹里")
        }
        let timer = DispatchSource.makeTimerSource(queue: logQueue)
        // 500ms：内核启动期一旦被系统杀掉，抽得越勤，留下的内核日志越完整
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler {
            #if canImport(Mihomelib)
            let delta = MihomelibLogs()
            guard !delta.isEmpty else { return }
            // appendKernel 自己同步写 kernel.log（+ 内存环），别再写第二遍
            TunnelDiag.appendKernel(delta)
            #endif
        }
        timer.resume()
        logPump = timer
    }

    private func stopLogPump() {
        logPump?.cancel()
        logPump = nil
    }

    // MARK: - 错误

    private func tunnelError(_ message: String) -> NSError {
        NSError(domain: "top.moneyfly.tunnel", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
