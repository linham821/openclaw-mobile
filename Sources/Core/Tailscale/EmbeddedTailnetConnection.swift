import Foundation

#if OPENCLAW_EMBEDDED_TAILSCALE
import Network
#endif

/// 内嵌 Tailscale 驱动。
///
/// 通过 libtailscale（tailscale.h 的 C API）把 App 自身变成 tailnet 节点：
/// 1. `tailscale_new` → 配置目录 / hostname / authkey → `tailscale_up`
/// 2. 用 `tailscale_dial` 拨号到 `100.69.121.57:18789`
/// 3. 因为 URLSession 无法直接使用 fd，本地起一个仅监听 127.0.0.1 的 HTTP 转发代理，
///    把请求经 `tailscale_dial` 送到 tailnet，再回填给 URLSession
///
/// 该文件只在链接了 libtailscale 并打开 `OPENCLAW_EMBEDDED_TAILSCALE` 编译标志时生效，
/// 见 Scripts/build-libtailscale.sh。未打开时自动回退到系统 Tailscale App 隧道。
final class EmbeddedTailnetConnection: TailnetConnection {
    let kind: TailnetKind = .embedded

    static var isLinked: Bool {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        return true
        #else
        return false
        #endif
    }

    #if OPENCLAW_EMBEDDED_TAILSCALE
    private var proxy: EmbeddedHTTPProxy?
    #else
    private var proxy: AnyObject?
    #endif
    private var session: URLSession?
    private let stateDirectory: URL
    private let hostname: String
    private let authKey: String?

    init(authKey: String? = nil, hostname: String = "openclaw-ios") {
        self.authKey = authKey
        self.hostname = hostname
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("tailnet-state", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateDirectory = dir
    }

    var urlSession: URLSession {
        if let session { return session }
        let created = SessionFactory.make()
        session = created
        return created
    }

    func activate() async throws {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        if proxy != nil { return }
        let sd = LibtailscaleRuntime.shared.start(
            stateDirectory: stateDirectory.path,
            hostname: hostname,
            authKey: authKey
        )
        guard sd >= 0 else {
            throw TailnetError.activationFailed(LibtailscaleRuntime.shared.lastError ?? "tailscale_up 失败")
        }
        let proxy = EmbeddedHTTPProxy(tailscaleHandle: sd)
        try proxy.start()
        self.proxy = proxy

        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 600
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(proxy.port),
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": Int(proxy.port),
        ]
        session = URLSession(configuration: configuration)
        #else
        throw TailnetError.driverUnavailable("未链接 libtailscale，请改用「系统 Tailscale App」方式")
        #endif
    }

    func deactivate() {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        proxy?.stop()
        LibtailscaleRuntime.shared.stop()
        #endif
        proxy = nil
        session?.invalidateAndCancel()
        session = nil
    }
}

#if OPENCLAW_EMBEDDED_TAILSCALE

// MARK: - C API 绑定（符号来自 libtailscale.a）

@_silgen_name("tailscale_new")
private func ts_new() -> Int32
@_silgen_name("tailscale_up")
private func ts_up(_ sd: Int32) -> Int32
@_silgen_name("tailscale_close")
private func ts_close(_ sd: Int32) -> Int32
@_silgen_name("tailscale_set_dir")
private func ts_set_dir(_ sd: Int32, _ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("tailscale_set_hostname")
private func ts_set_hostname(_ sd: Int32, _ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("tailscale_set_authkey")
private func ts_set_authkey(_ sd: Int32, _ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("tailscale_set_logfd")
private func ts_set_logfd(_ sd: Int32, _ fd: Int32) -> Int32
@_silgen_name("tailscale_getips")
private func ts_getips(_ sd: Int32, _ buffer: UnsafeMutablePointer<CChar>?, _ length: Int) -> Int32
@_silgen_name("tailscale_dial")
private func ts_dial(
    _ sd: Int32,
    _ network: UnsafePointer<CChar>?,
    _ address: UnsafePointer<CChar>?,
    _ connectionOut: UnsafeMutablePointer<Int32>?
) -> Int32
@_silgen_name("tailscale_errmsg")
private func ts_errmsg(_ sd: Int32, _ buffer: UnsafeMutablePointer<CChar>?, _ length: Int) -> Int32

/// 管理 libtailscale 节点生命周期（进程内单例）
final class LibtailscaleRuntime {
    static let shared = LibtailscaleRuntime()

    private var handle: Int32 = -1
    private let lock = NSLock()
    private(set) var lastError: String?

    private init() {}

    func start(stateDirectory: String, hostname: String, authKey: String?) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if handle >= 0 { return handle }

        let sd = ts_new()
        guard sd >= 0 else {
            lastError = "tailscale_new 失败"
            return -1
        }
        _ = ts_set_logfd(sd, -1)
        _ = ts_set_dir(sd, stateDirectory)
        _ = ts_set_hostname(sd, hostname)
        if let authKey, !authKey.isEmpty {
            _ = ts_set_authkey(sd, authKey)
        }
        let result = ts_up(sd)
        guard result == 0 else {
            lastError = Self.readError(sd)
            _ = ts_close(sd)
            return -1
        }
        handle = sd
        return sd
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0 else { return }
        _ = ts_close(handle)
        handle = -1
    }

    var currentHandle: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return handle
    }

    private static func readError(_ sd: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        _ = ts_errmsg(sd, &buffer, buffer.count)
        return String(cString: buffer)
    }
}

// MARK: - 本地 HTTP 转发代理

/// 仅监听 127.0.0.1 的极简 HTTP 代理：把请求通过 tailscale_dial 送到 tailnet。
/// 只服务于本 App 自己的 URLSession（非并发多路复用），因此实现刻意保持简单：
/// 解析完请求头后建立连接并双向透传，直到任一端关闭。
final class EmbeddedHTTPProxy {
    private let tailscaleHandle: Int32
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.openclaw.mobile.tailnet-proxy", attributes: .concurrent)
    private(set) var port: UInt16 = 0
    private var connections: Set<ObjectIdentifier> = []
    private var retained: [ObjectIdentifier: ProxyConnection] = [:]
    private let lock = NSLock()

    init(tailscaleHandle: Int32) {
        self.tailscaleHandle = tailscaleHandle
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let boundPort = listener.port?.rawValue else {
            throw TailnetError.activationFailed("本地代理端口绑定失败")
        }
        port = boundPort
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let all = Array(retained.values)
        retained.removeAll()
        connections.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        let proxyConnection = ProxyConnection(connection: connection, tailscaleHandle: tailscaleHandle) { [weak self] id in
            guard let self else { return }
            self.lock.lock()
            self.retained[id] = nil
            self.connections.remove(id)
            self.lock.unlock()
        }
        let id = ObjectIdentifier(proxyConnection)
        lock.lock()
        retained[id] = proxyConnection
        connections.insert(id)
        lock.unlock()
        proxyConnection.start(on: queue)
    }
}

/// 单个客户端连接的透传状态机
private final class ProxyConnection {
    private let connection: NWConnection
    private let tailscaleHandle: Int32
    private let teardown: (ObjectIdentifier) -> Void
    private var remoteFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var didOpenRemote = false
    private var closed = false

    init(connection: NWConnection, tailscaleHandle: Int32, teardown: @escaping (ObjectIdentifier) -> Void) {
        self.connection = connection
        self.tailscaleHandle = tailscaleHandle
        self.teardown = teardown
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.cancel() }
            if case .cancelled = state { self?.cancel() }
        }
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        readSource?.cancel()
        readSource = nil
        if remoteFD >= 0 {
            close(remoteFD)
            remoteFD = -1
        }
        connection.cancel()
        teardown(ObjectIdentifier(self))
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                if self.didOpenRemote {
                    self.writeToRemote(data)
                } else {
                    self.buffer.append(data)
                    self.parseHeadIfPossible()
                }
            }
            if error != nil || isComplete {
                self.cancel()
                return
            }
            self.receive()
        }
    }

    /// 解析请求头，决定目标地址；支持绝对 URI（HTTP 代理模式）与 CONNECT
    private func parseHeadIfPossible() {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 64 * 1024 { cancel() }
            return
        }
        let headData = buffer.subdata(in: 0..<range.lowerBound)
        var rest = buffer.subdata(in: range.upperBound..<buffer.count)
        guard let head = String(data: headData, encoding: .utf8) else {
            cancel()
            return
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { cancel(); return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { cancel(); return }
        let method = String(parts[0])
        let target = String(parts[1])

        var destinationHost: String?
        var destinationPort: Int = 80
        var rewrittenHead: String

        if method.uppercased() == "CONNECT" {
            let comps = target.split(separator: ":")
            destinationHost = comps.first.map(String.init)
            if comps.count > 1 { destinationPort = Int(comps[1]) ?? 443 }
            rewrittenHead = requestLine
        } else if let url = URL(string: target), let host = url.host {
            destinationHost = host
            destinationPort = url.port ?? (url.scheme == "https" ? 443 : 80)
            let path = url.path.isEmpty ? "/" : url.path
            let query = url.query.map { "?\($0)" } ?? ""
            var mutableLines = lines
            mutableLines[0] = "\(method) \(path)\(query) HTTP/1.1"
            rewrittenHead = mutableLines.joined(separator: "\r\n")
        } else {
            destinationHost = lines.first(where: { $0.lowercased().hasPrefix("host:") })
                .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
            if let host = destinationHost, host.contains(":") {
                let comps = host.split(separator: ":")
                destinationHost = comps.first.map(String.init)
                destinationPort = Int(comps.last ?? "80") ?? 80
            }
            rewrittenHead = head
        }

        guard let host = destinationHost, !host.isEmpty else { cancel(); return }

        // 强制短连接，避免实现 keep-alive 复用
        if !rewrittenHead.lowercased().contains("connection:") {
            rewrittenHead += "\r\nConnection: close"
        }

        var connectionOut: Int32 = -1
        let address = "\(host):\(destinationPort)"
        let result = address.withCString { addr in
            "tcp".withCString { network in
                ts_dial(tailscaleHandle, network, addr, &connectionOut)
            }
        }
        guard result == 0, connectionOut >= 0 else {
            sendError(reason: "tailnet dial failed")
            return
        }
        remoteFD = connectionOut
        didOpenRemote = true

        if method.uppercased() == "CONNECT" {
            let ok = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
            connection.send(content: ok, completion: .contentProcessed { _ in })
        } else {
            var payload = Data(rewrittenHead.utf8)
            payload.append(Data("\r\n\r\n".utf8))
            payload.append(rest)
            rest = Data()
            writeToRemote(payload)
        }

        startReadingRemote()
    }

    private func startReadingRemote() {
        let source = DispatchSource.makeReadSource(fileDescriptor: remoteFD, queue: DispatchQueue.global())
        source.setEventHandler { [weak self] in
            guard let self, self.remoteFD >= 0 else { return }
            var chunk = [UInt8](repeating: 0, count: 32 * 1024)
            let count = read(self.remoteFD, &chunk, chunk.count)
            if count <= 0 {
                self.cancel()
                return
            }
            let data = Data(chunk[0..<count])
            self.connection.send(content: data, completion: .contentProcessed { _ in })
        }
        source.setCancelHandler { [weak self] in
            guard let self, self.remoteFD >= 0 else { return }
            close(self.remoteFD)
            self.remoteFD = -1
        }
        readSource = source
        source.resume()
    }

    private func writeToRemote(_ data: Data) {
        guard remoteFD >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(remoteFD, base.advanced(by: offset), data.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    private func sendError(reason: String) {
        let body = "tailnet proxy error: \(reason)"
        let response = """
        HTTP/1.1 502 Bad Gateway\r
        Content-Type: text/plain; charset=utf-8\r
        Content-Length: \(body.utf8.count)\r
        Connection: close\r
        \r
        \(body)
        """
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            self?.cancel()
        })
    }
}

#endif