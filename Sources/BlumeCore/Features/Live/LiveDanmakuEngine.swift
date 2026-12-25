import Compression
import Foundation

/// 直播弹幕消息（聊天区的一行）。
struct LiveDanmakuMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        case danmaku
        case gift
        case welcome
        case superChat
    }

    let id: Int
    let kind: Kind
    let user: String
    let text: String
}

/// 直播实时弹幕引擎：连接 B 站弹幕 WebSocket，
/// 订阅直播弹幕 / 礼物 / 进场 / 醒目留言，展示为聊天式实时消息列表。
@MainActor
final class LiveDanmakuEngine: ObservableObject {
    /// 实时消息（新消息追加在末尾，超出上限裁掉最旧的）
    @Published private(set) var messages: [LiveDanmakuMessage] = []
    /// 弹幕服务器连接状态（认证成功后为 true）
    @Published private(set) var connected = false
    /// 连接失败 / 被服务端断开的原因（nil = 正常）
    @Published private(set) var errorText: String?
    /// 正在建立连接（防止并发重复建连）
    private var connecting = false
    /// 连接代数：disconnect 后作废仍在途的 connect，防止旧连接回写
    private var generation = 0
    /// 心跳回复携带的实时在线人数（可能为 0/无）
    @Published private(set) var popularity: Int?

    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempts = 0

    private let roomId: Int
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var heartbeatTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var nextID = 1
    private var lastFlushSecond = Date().timeIntervalSince1970
    private var flushCount = 0
    private var pending: [LiveDanmakuMessage] = []
    private let maxMessages = 400
    /// 高热度直播间每秒最多渲染 80 条，超出丢弃，保证界面流畅
    private let maxPerSecond = 80

    init(roomId: Int) {
        self.roomId = roomId
        session = URLSession(configuration: .ephemeral)
    }

    deinit {
        reconnectTask?.cancel()
        receiveTask?.cancel()
        heartbeatTask?.cancel()
        task?.cancel()
        session.invalidateAndCancel()
    }

    var isConnected: Bool { connected }

    /// 获取弹幕服务器配置并连接。
    /// 幂等：已有连接或正在连接时直接返回，避免页面重复触发。
    func connect() async {
        if task != nil || connecting { return }
        connecting = true
        let gen = generation
        defer {
            if gen == generation {
                connecting = false
            }
        }
        errorText = nil
        do {
            await APIClient.shared.ensureFingerprint()
            let conf = try await LiveService().danmuConf(roomId: roomId)
            guard gen == generation else { return }
            guard let token = conf.token,
                  let host = conf.hostServerList?.first(where: { !($0.host ?? "").isEmpty }) ?? firstHost(from: conf),
                  let hostname = host.host else {
                AppLog.live.error("弹幕服务器配置不可用", metadata: ["roomId": "\(roomId)"])
                errorText = "弹幕服务器配置不可用"
                return
            }
            try await openSocket(hostname: hostname,
                                 port: host.wssPort ?? 443,
                                 token: token,
                                 gen: gen)
        } catch {
            guard gen == generation else { return }
            AppLog.live.error("连接弹幕服务器失败", metadata: ["roomId": "\(roomId)", "error": "\(error)"])
            errorText = error.localizedDescription
        }
    }

    private func firstHost(from conf: LiveDanmuConf) -> LiveDanmuConf.Host? {
        guard let host = conf.host, !host.isEmpty else { return nil }
        return LiveDanmuConf.Host(host: host, port: conf.port, wssPort: conf.port)
    }

    /// 断开连接并清理（页面退出时调用）。
    func disconnect() {
        AppLog.live.info("断开弹幕连接", metadata: ["roomId": "\(roomId)"])
        generation += 1
        connecting = false
        reconnectAttempts = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        task?.cancel()
        task = nil
        connected = false
    }

    /// 清空已收到的消息（进入直播间时重置旧房间的内容）。
    func reset() {
        messages = []
        pending = []
        popularity = nil
    }

    // MARK: - WebSocket

    private func openSocket(hostname: String, port: Int, token: String, gen: Int) async throws {
        guard gen == generation else { return }
        guard let url = URL(string: "wss://\(hostname):\(port)/sub") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://live.bilibili.com", forHTTPHeaderField: "Origin")
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        AppLog.live.info("已建立弹幕连接", metadata: ["host": "\(hostname)", "port": "\(port)"])

        let auth = Self.packet(op: 7, protover: 1,
                               body: Data(authBody(roomId: roomId, token: token).utf8))
        do {
            try await task.send(.data(auth))
        } catch {
            // 发送认证包失败时必须清理 self.task，否则重连按钮会永远卡在 `if task != nil` 守卫上
            task.cancel()
            if self.task === task {
                self.task = nil
            }
            throw error
        }
        guard gen == generation, self.task === task else {
            task.cancel()
            return
        }
        startReceiveLoop(task)
        startHeartbeat(task)
    }

    private func startReceiveLoop(_ task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled, task === self?.task {
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled, task === self?.task else { break }
                    switch message {
                    case .data(let data):
                        self?.handleBinary(data)
                    case .string(let text):
                        if let data = text.data(using: .utf8) {
                            self?.handleBinary(data)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    AppLog.live.info("接收循环结束", metadata: ["error": "\(error)"])
                    break
                }
            }
            if task === self?.task {
                self?.connected = false
                self?.task = nil
                self?.scheduleReconnect()
            }
        }
    }

    /// 连接意外断开后延迟重连（3 秒后最多再试 3 次，手动断开不触发）。
    private func scheduleReconnect() {
        guard reconnectTask == nil, reconnectAttempts < 3 else { return }
        reconnectAttempts += 1
        AppLog.live.notice("弹幕连接断开，准备重连", metadata: ["attempt": "\(reconnectAttempts)"])
        errorText = "弹幕连接已断开，正在重连…"
        reconnectTask = Task { [weak self] in
            await Task.biliSleep(seconds: 3)
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            await self.connect()
        }
    }

    private func startHeartbeat(_ task: URLSessionWebSocketTask) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                await Task.biliSleep(seconds: 25)
                guard !Task.isCancelled, let self, self.task === task else { break }
                try? await task.send(.data(Self.packet(op: 2, protover: 1, body: Data())))
            }
        }
    }

    // MARK: - 协议解析

    private func handleBinary(_ data: Data) {
        parsePackets(data)
        // 每批消息统一冲刷一次 UI，控制每秒渲染条数
        flushPending()
    }

    /// 解析数据包流（头部 4 字节总长 + 2 字节头长 16 + 2 字节协议版本
    /// + 4 字节 op + 4 字节序号；压缩包解压后递归解析内层包）。
    private func parsePackets(_ data: Data) {
        var offset = 0
        while offset + 16 <= data.count {
            let total = Self.readUInt32(data, at: offset)
            guard total >= 16, offset + total <= data.count else { break }
            // 头部：4B 总长 + 2B 头长(16) + 2B 协议版本(offset+6) + 4B op + 4B 序号
            let proto = Self.readUInt16(data, at: offset + 6)
            let op = Self.readUInt32(data, at: offset + 8)
            let body = data.subdata(in: (offset + 16)..<(offset + total))
            handlePacket(op: op, proto: proto, body: body)
            offset += total
        }
        // 兜底：个别批次解压后是多条 JSON 直接拼接（无包头的场景）
        if offset < data.count, data[data.index(data.startIndex, offsetBy: offset)] == 0x7B {
            handlePacket(op: 5, proto: 0, body: data.subdata(in: offset..<data.count))
        }
    }

    private func handlePacket(op: Int, proto: UInt16, body: Data) {
        switch op {
        case 7: // 认证请求（服务器收到后的回执在 op=8）
            break
        case 8: // 认证回复
            let code = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            if code?["code"] as? Int == 0 {
                AppLog.live.info("弹幕认证通过", metadata: ["roomId": "\(roomId)"])
                connected = true
                reconnectAttempts = 0
                errorText = nil
            } else {
                AppLog.live.error("弹幕认证失败", metadata: ["roomId": "\(roomId)", "code": "\(code?["code"] ?? "nil")"])
                connected = false
                errorText = "弹幕连接认证失败"
                task?.cancel()
                task = nil
            }
        case 3: // 心跳回复：body 为热度数值或 JSON
            parsePopularity(body)
        case 5: // 业务消息（弹幕等）
            switch proto {
            case 0, 1:
                parseMessages(body)
            case 2:
                if let inflated = Self.decompress(body, algorithm: COMPRESSION_ZLIB) {
                    parsePackets(inflated)
                } else {
                    AppLog.live.error("弹幕 zlib 解压失败", metadata: ["bytes": "\(body.count)"])
                }
            case 3:
                if let inflated = Self.decompress(body, algorithm: COMPRESSION_BROTLI) {
                    parsePackets(inflated)
                } else {
                    AppLog.live.error("弹幕 Brotli 解压失败", metadata: ["bytes": "\(body.count)"])
                }
            default:
                AppLog.live.debug("忽略未知协议版本", metadata: ["proto": "\(proto)", "op": "\(op)"])
            }
        default:
            AppLog.live.debug("忽略未知 opcode", metadata: ["op": "\(op)"])
        }
    }

    /// B 站直播心跳回复（op == 3）的 body 是 4 字节大端无符号整数（人气值）。
    private func parsePopularity(_ body: Data) {
        if body.count == 4 {
            let value = body.withUnsafeBytes { raw -> UInt32 in
                var big: UInt32 = 0
                withUnsafeMutableBytes(of: &big) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: raw.baseAddress, count: 4))
                }
                return UInt32(bigEndian: big)
            }
            popularity = Int(value)
            return
        }
        if let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let value = Int(text) {
                popularity = value
                return
            }
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let data = json["data"] as? [String: Any],
               let value = data["popularity"] as? NSNumber {
                popularity = value.intValue
            }
        }
    }

    private func parseMessages(_ body: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let cmd = json["cmd"] as? String else { return }
        if cmd.hasPrefix("DANMU_MSG") {
            guard let info = json["info"] as? [Any], info.count > 2,
                  let text = info[1] as? String else { return }
            let userInfo = info[2] as? [Any]
            let user = (userInfo?.count ?? 0) > 1 ? String(describing: userInfo?[1] ?? "") : ""
            append(.init(id: nextID, kind: .danmaku, user: user, text: text))
        } else if cmd == "SEND_GIFT" {
            guard let data = json["data"] as? [String: Any],
                  let user = data["uname"] as? String,
                  let gift = data["giftName"] as? String else { return }
            let num = (data["num"] as? NSNumber)?.intValue ?? 1
            append(.init(id: nextID, kind: .gift, user: user,
                         text: "投喂了 \(gift) ×\(num)"))
        } else if cmd == "INTERACT_WORD" {
            guard let data = json["data"] as? [String: Any],
                  let user = data["uname"] as? String else { return }
            append(.init(id: nextID, kind: .welcome, user: user,
                         text: "进入了直播间"))
        } else if cmd.hasPrefix("SUPER_CHAT_MESSAGE") {
            guard let data = json["data"] as? [String: Any],
                  let text = data["message"] as? String else { return }
            var user = ""
            if let userInfo = data["user_info"] as? [String: Any],
               let uname = userInfo["uname"] as? String {
                user = uname
            }
            append(.init(id: nextID, kind: .superChat, user: user, text: text))
        }
    }

    /// 加入缓冲并节流冲刷：单秒超过上限后丢弃后续消息，UI 始终流畅。
    private func append(_ message: LiveDanmakuMessage) {
        nextID += 1
        pending.append(message)
    }

    private func flushPending() {
        let now = Date().timeIntervalSince1970
        if now - lastFlushSecond >= 1 {
            lastFlushSecond = now
            flushCount = 0
        }
        guard !pending.isEmpty else { return }
        let room = maxPerSecond - flushCount
        guard room > 0 else {
            AppLog.live.debug("弹幕超过每秒上限，丢弃本批", metadata: ["dropped": "\(pending.count)"])
            pending.removeAll(keepingCapacity: true)
            return
        }
        let accepted = Array(pending.prefix(room))
        pending.removeFirst(accepted.count)
        flushCount += accepted.count
        messages.append(contentsOf: accepted)
        if messages.count > maxMessages {
            messages.removeFirst(messages.count - maxMessages)
        }
    }

    // MARK: - 包构造

    private func authBody(roomId: Int, token: String) -> String {
        // 弹幕 token 与账号绑定：登录后须用真实 uid 认证，否则服务端会直接断开
        // （uid=0 仅对匿名 token 有效）。
        let uid = Int(APIClient.shared.cookies.dedeUserID ?? "") ?? 0
        var dict: [String: Any] = [
            "uid": uid,
            "roomid": roomId,
            "protover": 3,
            "platform": "web",
            "type": 2,
            "key": token,
        ]
        if let buvid3 = UserDefaults.standard.string(forKey: "device.buvid3"), !buvid3.isEmpty {
            dict["buvid"] = buvid3
        }
        let data = try? JSONSerialization.data(withJSONObject: dict, options: [])
        return String(data: data ?? Data(), encoding: .utf8) ?? ""
    }

    /// 构造 B 站弹幕协议数据包（大端）。
    static func packet(op: UInt32, protover: UInt16, body: Data) -> Data {
        var data = Data()
        data.append(Self.uint32BE(UInt32(16 + body.count)))
        data.append(Self.uint16BE(16))
        data.append(Self.uint16BE(protover))
        data.append(Self.uint32BE(op))
        data.append(Self.uint32BE(1))
        data.append(body)
        return data
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> Int {
        guard offset + 4 <= data.count else { return 0 }
        return data.subdata(in: offset..<(offset + 4)).reduce(0) { ($0 << 8) | Int($1) }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private static func uint32BE(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    private static func uint16BE(_ value: UInt16) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    /// 使用 Apple 原生 Compression 框架解压直播弹幕批量包（protover=2 zlib / protover=3 Brotli）。
    private static func decompress(_ data: Data, algorithm: compression_algorithm) -> Data? {
        var payload = data
        // Apple COMPRESSION_ZLIB 接收原始 RFC 1951 deflate 流；
        // 若为标准 RFC 1950 zlib 封装（首字节低 4 位为 CM=8），剥离 2 字节头（带 FDICT 则 6 字节）。
        if algorithm == COMPRESSION_ZLIB, payload.count > 2,
           (payload[payload.startIndex] & 0x0F) == 8 {
            let flg = payload[payload.index(payload.startIndex, offsetBy: 1)]
            let headerLen = (flg & 0x20) != 0 ? 6 : 2
            guard payload.count > headerLen else { return nil }
            payload = payload.dropFirst(headerLen)
        }
        guard !payload.isEmpty else { return nil }

        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(stream) }

        let chunkSize = 32_768
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuf.deallocate() }

        let maxDecompressedBytes = 8 * 1024 * 1024
        var output = Data()
        let ok = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = payload.count
            while true {
                stream.pointee.dst_ptr = dstBuf
                stream.pointee.dst_size = chunkSize
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.pointee.dst_size
                if produced > 0 {
                    if output.count + produced > maxDecompressedBytes { return false }
                    output.append(dstBuf, count: produced)
                }
                if status == COMPRESSION_STATUS_END { return true }
                if status == COMPRESSION_STATUS_ERROR { return false }
                if produced == 0 && stream.pointee.src_size == 0 { return !output.isEmpty }
            }
        }
        return ok && !output.isEmpty ? output : nil
    }
}
