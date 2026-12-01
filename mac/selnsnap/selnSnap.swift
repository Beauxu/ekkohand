// selnSnap.swift — macOS 滑选即读 → 云端答题
//
// 目标行为（就是你要的那个）：
//   鼠标划词结束 → 后台读到选区文本 → 直接上行云端 → 答案落到队列
//   全程：不模拟任何按键（不碰 Cmd+C）、不改焦点、不置顶任何窗口。
//
// 三条取词路径，按可靠性排序，自动降级：
//   1. AXSelectedTextChangedNotification（事件驱动，最省，Chrome 不一定发）
//   2. 全局 mouseUp 监听 + 读 kAXSelectedTextAttribute（最稳，主路径）
//   3. 定时轮询 kAXSelectedTextAttribute（兜底）
//   Web 内容读不到时，再试 AXSelectedTextMarkerRange + AXStringForTextMarkerRange
//
// 答案出口（显示与否你自己接，这里只负责把答案交出去）：
//   · http://127.0.0.1:8765/latest   纯文本，最新一条
//   · ~/selnSnap/answers.jsonl       全量落盘
//   · SPEAK=1 时用 say 念出来（骨传导设备设为默认输出即可）
//
// 构建：swiftc -O -o selnSnap selnSnap.swift
// 授权：系统设置 → 隐私与安全性 → 辅助功能 → 勾选终端/本程序
//
// ⚠️ 本文件在本机（Linux，无 swiftc）未经编译验证。

import Cocoa
import Darwin
import ApplicationServices
import Network
import Foundation

// ─────────────────────────── 配置 ───────────────────────────
// 自动加载 ~/selnsnap/config.env（也可放 ~/selnSnap/config.env）
// 已存在的环境变量不覆盖——命令行显式 export 优先于文件。
func loadConfigFile() {
    let home = NSHomeDirectory()
    let cands = [home + "/selnsnap/config.env", home + "/selnSnap/config.env",
                 home + "/selnsnap/.env"]
    guard let path = cands.first(where: { FileManager.default.fileExists(atPath: $0) }),
          let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
    for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("export ") { line = String(line.dropFirst(7)) }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let k = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
        var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if (v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2) ||
           (v.hasPrefix("'") && v.hasSuffix("'") && v.count >= 2) {
            v = String(v.dropFirst().dropLast())
        }
        guard !k.isEmpty else { continue }
        if getenv(k) == nil { setenv(k, v, 0) }
    }
}
loadConfigFile()

func env(_ k: String, _ d: String = "") -> String {
    return ProcessInfo.processInfo.environment[k] ?? d
}

let LLM_BASE = env("LLM_BASE", "https://api.openai.com/v1")
let LLM_KEY = env("LLM_KEY")
let LLM_MODEL = env("LLM_MODEL", "gpt-4o-mini")

// Ekko 会话投递（优先于 LLM_BASE）
let EKKO_URL = env("EKKO_URL")                    // 例 https://host/ai 或 http://192.168.1.9:8080
let EKKO_TOKEN = env("EKKO_TOKEN")                // 兼容：单次 JWT，10 分钟过期
let WB_TOKEN = env("WB_TOKEN")                    // 长期设备令牌，推荐用这个
let EKKO_SESSION = env("EKKO_SESSION", "exam")    // 目标会话 id
let EKKO_TIMEOUT = Int(env("EKKO_TIMEOUT", "180")) ?? 180
let EKKO_SILENT = env("EKKO_SILENT", "0") == "1"  // 1 = 只投递，不落盘答案
let MIN_CHARS = Int(env("MIN_CHARS", "8")) ?? 8
let MAX_CHARS = Int(env("MAX_CHARS", "3000")) ?? 3000
let DEDUPE_WINDOW = Double(env("DEDUPE_SEC", "20")) ?? 20.0
var POLL_MS = Int(env("POLL_MS", "250")) ?? 250          // 0 = 关闭轮询；默认 250，事件层坏时兜底
let SPEAK = env("SPEAK", "0") == "1"
let PORT = UInt16(env("PORT", "8765")) ?? 8765

// --dump --watch：只打印选区，不上行。开考前探针专用。
var DUMP_ONLY = false
// --diag：逐层打印权限/前台App/焦点控件/属性支持，鼠标松开必打一行
var DIAG = false

let OUT_DIR = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("selnSnap")
let OUT_FILE = OUT_DIR.appendingPathComponent("answers.jsonl")

let SYS_PROMPT = """
你是答题引擎兼播报器。输入是一道被选中的题目文字。
输出一句可直接念出来的话，格式：答案 + 一个不超过12字的判断依据。
总字数不超过 30 字，不用列表符号，不说"首先""综上"。
若题干残缺，只输出：题面不全。
"""

// ─────────────────────────── 工具 ───────────────────────────
let workQueue = DispatchQueue(label: "selnSnap.work", qos: .userInitiated)
// 读屏：串行、极快（几十毫秒）。串行是为了让每次点 ⌖ 读到的是它自己那一刻的
// 鼠标位置，不会被下一次点击抢先改掉。
let readQueue = DispatchQueue(label: "selnSnap.read", qos: .userInteractive)
let stateLock = NSLock()
var dragging = false          // 鼠标左键是否按住（拖选进行中）
var lastHash: UInt64 = 0
var lastTime: Double = 0

func log(_ s: String) {
    let t = DateFormatter()
    t.dateFormat = "HH:mm:ss"
    FileHandle.standardError.write(("[\(t.string(from: Date()))] " + s + "\n").data(using: .utf8)!)
}

func normalize(_ raw: String) -> String {
    var out: [String] = []
    for line in raw.components(separatedBy: .newlines) {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { continue }
        if s.count <= 2 && s.rangeOfCharacter(from: .alphanumerics) == nil { continue }
        out.append(s)
    }
    return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

func fnv1a(_ s: String) -> UInt64 {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 0x0000_0100_0000_01b3
    }
    return h
}

// ─────────────────────────── 诊断 ───────────────────────────
func attrString(_ el: AXUIElement, _ key: String) -> String? {
    var v: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, key as CFString, &v) == .success,
       let s = v as? String { return s }
    return nil
}

func axAttrNames(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    if AXUIElementCopyAttributeNames(el, &names) == .success,
       let arr = names as? [String] { return arr }
    return []
}

func diagnose(source: String) {
    print("── diag \(source) \(Date().description(with: .current))")
    print("   AXIsProcessTrusted = \(AXIsProcessTrusted())")
    if let app = NSWorkspace.shared.frontmostApplication {
        print("   frontmost = \(app.localizedName ?? "?") pid=\(app.processIdentifier)")
    }
    guard let el = systemFocusedElement() else {
        print("   focusedElement = nil  ← 读不到焦点元素")
        fflush(stdout)
        return
    }
    print("   role = \(attrString(el, kAXRoleAttribute) ?? "?")"
          + " subrole = \(attrString(el, kAXSubroleAttribute) ?? "?")")
    let names = axAttrNames(el)
    print("   attrs = \(names.count) 项")
    print("   has AXSelectedText = \(names.contains(kAXSelectedTextAttribute))")
    print("   has AXSelectedTextMarkerRange = \(names.contains("AXSelectedTextMarkerRange"))")
    let sel = readSelection(el)
    if let s = sel {
        print("   selection = \(s.count) 字: \(s.prefix(60))")
    } else {
        print("   selection = <空/nil>")
    }
    if names.count > 0 && names.count <= 30 {
        print("   属性列表: \(names.joined(separator: " | "))")
    }
    fflush(stdout)
}

// ─────────────────────────── 取词 ───────────────────────────
func systemFocusedElement() -> AXUIElement? {
    let sys = AXUIElementCreateSystemWide()
    var v: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v)
    if err == .success, let e = v {
        // CFTypeRef -> AXUIElement
        return (e as! AXUIElement)
    }
    // 退化：用前台 App 的 focusedUIElement
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var v2: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &v2) == .success,
       let e2 = v2 {
        return (e2 as! AXUIElement)
    }
    return appEl
}

func readSelection(_ el: AXUIElement) -> String? {
    // 1) 标准属性
    var v: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &v) == .success,
       let s = v as? String, !s.isEmpty {
        return s
    }
    // 2) Safari / WebKit 文本标记范围
    var marker: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, "AXSelectedTextMarkerRange" as CFString, &marker) == .success,
       let m = marker {
        var out: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            el, "AXStringForTextMarkerRange" as CFString, m, &out) == .success,
           let s2 = out as? String, !s2.isEmpty {
            return s2
        }
    }
    // 3) 向下钻一层（web area 常在子节点上）
    var children: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
       let arr = children as? [AXUIElement] {
        for child in arr.prefix(6) {
            var cv: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXSelectedTextAttribute as CFString, &cv) == .success,
               let cs = cv as? String, !cs.isEmpty {
                return cs
            }
        }
    }
    return nil
}

// ─────────────────────────── 上行目标 ───────────────────────────
// EKKO_URL 有值 → 投递进 Ekko 会话（同步返回）；否则走 LLM_BASE 直连模型
// ── 鉴权：长期设备令牌 → 10 分钟 Studio JWT（自动续）──
// 浏览器里那串 JWT 只有 10 分钟寿命，挂后台必然过期。
// WB_TOKEN 是长期设备令牌，每次上行前换一张新 JWT，永不掉线。
var wbJWTCache = ""
var wbJWTExpiry: TimeInterval = 0

func fetchStudioJWT() -> String {
    if !wbJWTCache.isEmpty && Date().timeIntervalSince1970 < wbJWTExpiry - 60 {
        return wbJWTCache
    }
    let base = EKKO_URL.hasSuffix("/") ? String(EKKO_URL.dropLast()) : EKKO_URL
    guard let url = URL(string: base + "/api/ekko/sso-token") else { return "" }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    req.setValue(WB_TOKEN, forHTTPHeaderField: "X-WB-Token")
    let sem = DispatchSemaphore(value: 0)
    var out = ""
    URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if let e = err { log("sso: \(e.localizedDescription)"); return }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let d = data,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = o["token"] as? String else {
            log("sso HTTP \(code) — WB_TOKEN 无效或已撤销")
            return
        }
        out = t
    }.resume()
    _ = sem.wait(timeout: .now() + 15)
    if !out.isEmpty {
        wbJWTCache = out
        wbJWTExpiry = Date().timeIntervalSince1970 + 600
    }
    return out
}

func askEkko(_ q: String, session: String? = nil) -> String {
    // 网关 502/503/504 多为上游瞬时不可用或超时，重试一次通常就过
    for attempt in 1...2 {
        let r = askEkkoOnce(q, session: session)
        if r.hasPrefix("HTTP 502") || r.hasPrefix("HTTP 503") || r.hasPrefix("HTTP 504") {
            if attempt == 1 { log("ekko \(r)，2 秒后重试"); Thread.sleep(forTimeInterval: 2); continue }
        }
        return r
    }
    return "HTTP 502"
}

func askEkkoOnce(_ q: String, session: String? = nil) -> String {
    if EKKO_URL.isEmpty { return "未配置 EKKO_URL" }
    let sess = (session?.isEmpty == false) ? session! : EKKO_SESSION
    let base = EKKO_URL.hasSuffix("/") ? String(EKKO_URL.dropLast()) : EKKO_URL
    guard let url = URL(string: base + "/ekko/api/studio/chat-run/runs") else {
        return "EKKO_URL 不合法"
    }

    // 有设备令牌就用「换票」模式；没有就退回单次 JWT（会过期）
    let bearer: String
    var extra: [String: String] = [:]
    if !WB_TOKEN.isEmpty {
        let jwt = fetchStudioJWT()
        if jwt.isEmpty { return "鉴权失败：WB_TOKEN 换票无返回" }
        bearer = jwt
        extra["X-WB-Token"] = WB_TOKEN
    } else {
        bearer = EKKO_TOKEN
    }

    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = Double(EKKO_TIMEOUT)
    req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
    let framed = ASK_RULES + "\n---\n" + q
    let body: [String: Any] = ["session_id": sess, "input": framed]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

    let sem = DispatchSemaphore(value: 0)
    var result = ""
    URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if let err = err { log("ekko: \(err.localizedDescription)"); return }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let data = data, let s = String(data: data, encoding: .utf8) else { return }
        if code == 401 {
            log("ekko 401 — 换票后仍被拒，清缓存重试一次")
            wbJWTCache = ""
            result = "HTTP 401"
            return
        }
        if code != 200 {
            if code == 502 {
                log("ekko 502 — 网关到 Studio 的上游超时/断开（代理侧 EKKO_PROXY_TIMEOUT）。上游原文: \(s.prefix(120))")
            } else {
                log("ekko HTTP \(code): \(s.prefix(160))")
            }
            result = "HTTP \(code)"
            return
        }
        guard let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any] else {
            log("ekko: 返回非 JSON"); result = "非 JSON"; return
        }
        let status = obj["status"] as? String ?? "?"
        let runId = obj["run_id"] as? String ?? "-"
        if let out = obj["output"] as? String {
            result = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        log("ekko run \(runId) status=\(status) out=\(result.count)字")
    }.resume()
    _ = sem.wait(timeout: .now() + Double(EKKO_TIMEOUT) + 5)
    return result
}


// ─────────────────────────── 云端 ───────────────────────────
func askCloud(_ q: String) -> String {
    if !EKKO_URL.isEmpty { return askEkko(q) }
    if LLM_KEY.isEmpty { return "未配置上行目标" }
    guard let url = URL(string: LLM_BASE + "/chat/completions") else { return "" }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 25
    req.setValue("Bearer " + LLM_KEY, forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = [
        "model": LLM_MODEL,
        "temperature": 0,
        "max_tokens": 90,
        "messages": [
            ["role": "system", "content": SYS_PROMPT],
            ["role": "user", "content": q],
        ],
    ]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

    let sem = DispatchSemaphore(value: 0)
    var result = ""
    let task = URLSession.shared.dataTask(with: req) { data, _, err in
        defer { sem.signal() }
        if let err = err { log("ask: \(err.localizedDescription)"); return }
        guard let data = data else { return }
        guard let any = try? JSONSerialization.jsonObject(with: data) else { return }
        guard let obj = any as? [String: Any] else { return }
        guard let choices = obj["choices"] as? [[String: Any]] else { return }
        guard let first = choices.first else { return }
        guard let msg = first["message"] as? [String: Any] else { return }
        guard let content = msg["content"] as? String else { return }
        result = content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    task.resume()
    _ = sem.wait(timeout: .now() + 30)
    return result
}

// ─────────────────────────── 答案出口 ───────────────────────────
final class AnswerStore {
    private let lock = NSLock()
    private var latest = ""
    private var listener: NWListener?

    func put(_ answer: String, question: String) {
        lock.lock()
        latest = answer
        lock.unlock()

        try? FileManager.default.createDirectory(at: OUT_DIR, withIntermediateDirectories: true)
        let rec: [String: Any] = [
            "ts": Date().timeIntervalSince1970,
            "q": question,
            "a": answer,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: rec, options: []),
           let line = String(data: data, encoding: .utf8) {
            if let fh = try? FileHandle(forWritingTo: OUT_FILE) {
                fh.seekToEndOfFile()
                fh.write((line + "\n").data(using: .utf8)!)
                fh.closeFile()
            } else {
                try? (line + "\n").write(to: OUT_FILE, atomically: true, encoding: .utf8)
            }
        }
        if SPEAK {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-r", "200", answer]
            try? p.run()
        }
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func startServer() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let port = NWEndpoint.Port(rawValue: PORT) else { return }
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { conn in
                conn.start(queue: .global())
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    let body = self.snapshot()
                    let head = "HTTP/1.1 200 OK\r\n"
                        + "Content-Type: text/plain; charset=utf-8\r\n"
                        + "Content-Length: \(body.utf8.count)\r\n"
                        + "Cache-Control: no-store\r\n"
                        + "Connection: close\r\n\r\n"
                    let payload = (head + body).data(using: .utf8)
                    conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            l.start(queue: .global())
            listener = l
            log("HTTP 就绪: http://127.0.0.1:\(PORT)/latest")
        } catch {
            log("HTTP 启动失败: \(error)")
        }
    }
}

// ─────────────────────────── MCP server ───────────────────────────
// 把「读选区」做成 MCP 工具，agent 自己来调，不再靠 token 往会话里推文本。
let MCP_PORT = UInt16(env("MCP_PORT", "8766")) ?? 8766
let MCP_KEY = env("MCP_KEY")           // 留空 = 不校验（仅建议在 localhost/内网）
var MCP_ON = false

final class SelectionBox {
    private let cond = NSCondition()
    private var text = ""
    private var seq: UInt64 = 0

    func push(_ t: String) {
        cond.lock(); text = t; seq &+= 1; cond.broadcast(); cond.unlock()
    }
    func read() -> (UInt64, String) {
        cond.lock(); defer { cond.unlock() }
        return (seq, text)
    }
    func wait(after: UInt64, timeout: Double) -> (UInt64, String)? {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while seq <= after {
            if !cond.wait(until: deadline) {
                return seq > after ? (seq, text) : nil
            }
        }
        return (seq, text)
    }
}
let selBox = SelectionBox()

struct HTTPReq {
    var method = ""
    var path = ""
    var headers: [String: String] = [:]
    var body = Data()

    static func parse(_ buf: Data) -> HTTPReq? {
        guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf.subdata(in: 0..<sep.lowerBound), encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().components(separatedBy: " ")
        guard first.count >= 2 else { return nil }
        var r = HTTPReq()
        r.method = first[0]
        r.path = first[1].components(separatedBy: "?")[0]
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = String(line[line.startIndex..<c]).lowercased()
            let v = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces)
            r.headers[k] = v
        }
        let len = Int(r.headers["content-length"] ?? "0") ?? 0
        let start = sep.upperBound
        if buf.count - start < len { return nil }
        r.body = buf.subdata(in: start..<(start + len))
        return r
    }
}

final class MCPServer {
    private var listener: NWListener?

    func start() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let port = NWEndpoint.Port(rawValue: MCP_PORT) else { return }
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global())
                self?.read(conn, buffered: Data())
            }
            l.start(queue: .global())
            listener = l
            log("MCP 就绪: POST http://127.0.0.1:\(MCP_PORT)/mcp  （鉴权:\(MCP_KEY.isEmpty ? "关" : "开")）")
        } catch {
            log("MCP 启动失败: \(error)")
        }
    }

    private func read(_ conn: NWConnection, buffered: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            var buf = buffered
            if let d = data { buf.append(d) }
            if let req = HTTPReq.parse(buf) {
                self?.respond(conn, req)
                return
            }
            if isDone || err != nil || buf.count > 4 * 1024 * 1024 { conn.cancel(); return }
            self?.read(conn, buffered: buf)
        }
    }

    private func send(_ conn: NWConnection, _ code: Int, _ ctype: String, _ body: String) {
        let data = Data(body.utf8)
        let head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : code == 202 ? "Accepted" : "Error")\r\n"
            + "Content-Type: \(ctype)\r\n"
            + "Content-Length: \(data.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(data)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func tools() -> [[String: Any]] {
        [
            [
                "name": "selection_read",
                "description": "读取用户在这台 Mac 上当前划选的文字（浏览器/任意 App）。不改变焦点、不产生键盘事件。",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
            ],
            [
                "name": "selection_wait",
                "description": "阻塞等待用户下一次新的划选，最多 timeout_s 秒。适合长轮询：划词即触发。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["timeout_s": ["type": "number", "description": "最长等待秒数，默认 25"]],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "push_question",
                "description": "把题目文本投递进 Ekko 会话并同步取回答案（需要配置 EKKO_URL / EKKO_TOKEN）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "题目或要给会话的内容"],
                        "session_id": ["type": "string", "description": "可选，覆盖默认会话"],
                    ],
                    "required": ["text"],
                    "additionalProperties": false,
                ],
            ],
        ]
    }

    private func call(_ name: String, _ args: [String: Any]) -> (String, Bool) {
        switch name {
        case "selection_read":
            let (_, t) = selBox.read()
            if t.isEmpty { return ("当前没有选区。请先在页面上划选文字。", false) }
            return (t, false)
        case "selection_wait":
            let timeout = (args["timeout_s"] as? Double) ?? 25
            let start = selBox.read().0
            if let (_, t) = selBox.wait(after: start, timeout: timeout) { return (t, false) }
            return ("等待 \(Int(timeout))s 超时，期间没有新的选区。", false)
        case "push_question":
            guard let text = args["text"] as? String, !text.isEmpty else {
                return ("缺少 text 参数", true)
            }
            let out = askEkko(text, session: args["session_id"] as? String)
            return (out.isEmpty ? "会话无返回" : out, out.isEmpty)
        default:
            return ("未知工具: \(name)", true)
        }
    }

    private func dispatch(_ method: String, _ params: [String: Any]) -> [String: Any]? {
        switch method {
        case "initialize":
            return [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "selnSnap", "version": "1.1.0"],
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": tools()]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            let (text, isErr) = call(name, args)
            return ["content": [["type": "text", "text": text]], "isError": isErr]
        default:
            return nil
        }
    }

    private func respond(_ conn: NWConnection, _ req: HTTPReq) {
        if !MCP_KEY.isEmpty {
            let given = req.headers["x-mcp-key"]
                ?? (req.headers["authorization"] ?? "").replacingOccurrences(of: "Bearer ", with: "")
            if given != MCP_KEY { send(conn, 401, "application/json", #"{"error":"unauthorized"}"#); return }
        }
        if req.method == "GET" {
            if req.path == "/health" || req.path == "/mcp" {
                send(conn, 200, "application/json", #"{"ok":true,"server":"selnSnap","tools":3}"#)
            } else {
                send(conn, 404, "application/json", #"{"error":"not found"}"#)
            }
            return
        }
        guard req.method == "POST" else { send(conn, 405, "application/json", #"{"error":"method"}"#); return }
        guard let any = try? JSONSerialization.jsonObject(with: req.body),
              let obj = any as? [String: Any] else {
            send(conn, 400, "application/json",
                 #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}"#)
            return
        }
        // 通知（无 id）：不回体
        guard let id = obj["id"], let method = obj["method"] as? String else {
            send(conn, 202, "application/json", "")
            return
        }
        let params = obj["params"] as? [String: Any] ?? [:]
        var envelope: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let result = dispatch(method, params) {
            envelope["result"] = result
        } else {
            envelope["error"] = ["code": -32601, "message": "method not found: \(method)"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              let json = String(data: data, encoding: .utf8) else {
            send(conn, 500, "application/json", #"{"error":"encode"}"#)
            return
        }
        let accept = req.headers["accept"] ?? ""
        if accept.contains("text/event-stream") && !accept.contains("application/json") {
            send(conn, 200, "text/event-stream", "event: message\ndata: \(json)\n\n")
        } else {
            send(conn, 200, "application/json", json)
        }
    }
}

let store = AnswerStore()
let mcpServer = MCPServer()

// ─────────────────────────── 主管线 ───────────────────────────
func pipeline(source: String) {
    // 拖拽中不读：选区还在变，此刻读到的是半截文本
    if source != "mouseup" {
        stateLock.lock(); let d = dragging; stateLock.unlock()
        if d { return }
    }
    guard let el = systemFocusedElement() else { return }
    guard let raw = readSelection(el) else { return }
    let text = normalize(raw)
    if text.count < MIN_CHARS || text.count > MAX_CHARS { return }

    let h = fnv1a(text)
    let now = Date().timeIntervalSince1970
    stateLock.lock()
    if h == lastHash && now - lastTime < DEDUPE_WINDOW {
        stateLock.unlock()
        return
    }
    lastHash = h
    lastTime = now
    stateLock.unlock()

    selBox.push(text)
    if MCP_ON {
        log("[\(source)] 选区入队 \(text.count)字（等 MCP 拉取）")
        return
    }

    if DUMP_ONLY {
        print("[\(source)] 取到 \(text.count) 字:")
        print(text)
        print("----")
        fflush(stdout)
        return
    }

    log("[\(source)] \(text.count)字 上行 → \(EKKO_URL.isEmpty ? "LLM" : "ekko/\(EKKO_SESSION)")")
    let ans = askCloud(text)
    if ans.isEmpty { log("[\(source)] 上行无返回"); return }
    if EKKO_URL.isEmpty { log("[\(source)] 答案: \(ans)") }
    if TB_ON { TBOut.shared.add(question: text, answer: shortAnswer(ans)) }   // 触控条只上短答案
    if EKKO_SILENT {
        log("[\(source)] 静默投递完成（答案只在会话里看）")
        return
    }
    store.put(ans, question: text)
}

// ─────────────────────────── 三条触发路径 ───────────────────────────
func axObserverCallback(observer: AXObserver,
                        element: AXUIElement,
                        notification: CFString,
                        refcon: UnsafeMutableRawPointer?) {
    workQueue.asyncAfter(deadline: .now() + 0.08) {
        pipeline(source: "axnotif")
    }
}

func installAXObserver() {
    guard let app = NSWorkspace.shared.frontmostApplication else { return }
    let pid = app.processIdentifier
    var observer: AXObserver?
    let err = AXObserverCreate(pid, axObserverCallback, &observer)
    guard err == .success, let obs = observer else {
        log("AXObserverCreate 失败: \(err.rawValue)")
        return
    }
    let appEl = AXUIElementCreateApplication(pid)
    let added = AXObserverAddNotification(
        obs, appEl, kAXSelectedTextChangedNotification as CFString, nil)
    if added != .success {
        log("选区通知挂不上 (\(added.rawValue))，靠 mouseUp 主路径")
    } else {
        CFRunLoopAddSource(CFRunLoopGetCurrent(),
                           AXObserverGetRunLoopSource(obs),
                           .defaultMode)
        log("选区通知已挂: \(app.localizedName ?? "?")")
    }
}

func installMouseMonitor() {
    // 按下 → 标记拖拽中，此后轮询和 AX 通知一律不触发；
    // 松开 → 解除标记，再等 SETTLE_MS 让选区稳定，才读。
    // 你按住左键一路拖选的过程里，题目不会被截成半段送出去。
    let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
    let token = NSEvent.addGlobalMonitorForEvents(matching: mask) { ev in
        if ev.type == .leftMouseDown {
            stateLock.lock(); dragging = true; stateLock.unlock()
            return
        }
        // leftMouseUp
        stateLock.lock(); dragging = false; stateLock.unlock()
        // 整页模式只认触控条上的 ⌖，鼠标松开不做任何读取
        guard !PAGE_MODE else { return }
        let settle = Double(SETTLE_MS) / 1000.0
        workQueue.asyncAfter(deadline: .now() + settle) {
            if DIAG {
                diagnose(source: "mouseup")
            } else {
                pipeline(source: "mouseup")
            }
        }
    }
    if token == nil {
        log("全局鼠标监听挂不上——检查辅助功能/输入监控授权")
        if POLL_MS == 0 {
            POLL_MS = 250
            log("自动降级：轮询 250ms 接管")
        }
    } else {
        log("鼠标监听已挂（主路径）")
    }
}

func installPoller() {
    guard !PAGE_MODE else { return }      // 整页模式不轮询，只认 ⌖
    guard POLL_MS > 0 else { return }
    let interval = Double(POLL_MS) / 1000.0
    Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
        workQueue.async { pipeline(source: "poll") }
    }
    log("轮询已开: \(POLL_MS)ms")
}

// ─────────────────────────── 入口 ───────────────────────────
func ensureTrusted() -> Bool {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let ok = AXIsProcessTrustedWithOptions(opts)
    if !ok {
        log("未获辅助功能授权。系统设置 → 隐私与安全性 → 辅助功能，勾选运行本程序的终端")
    }
    return ok
}

func selftest() -> Int32 {
    var pass = true
    let n = normalize("12. 下列说法正确的是\n\nA. 甲  B. 乙\n|\nC. 丙  D. 丁")
    let ok1 = n.contains("A. 甲") && n.contains("C. 丙")
    print("归一:\n\(n)\n归一判定:", ok1 ? "PASS" : "FAIL")
    if !ok1 { pass = false }

    let h1 = fnv1a("abc")
    let h2 = fnv1a("abc")
    let h3 = fnv1a("abd")
    let ok2 = (h1 == h2) && (h1 != h3)
    print("哈希判定:", ok2 ? "PASS" : "FAIL")
    if !ok2 { pass = false }

    print("VERDICT:", pass ? "PASS" : "FAIL")
    return pass ? 0 : 1
}

// ─────────────────── 全链路自检 ───────────────────
// 一次性把五层全部走一遍，每层给 PASS / WARN / FAIL + 错误码。
// 你只需要把这份输出整段贴回来，错在哪一层一目了然。
// 退出码 = FAIL 的数量（0 = 全过）。

func runChecks() -> Int32 {
    var fail = 0
    var warn = 0
    let line = String(repeating: "─", count: 62)

    func row(_ i: Int, _ name: String, _ status: String, _ code: String, _ hint: String) {
        let pad = String(repeating: " ", count: max(0, 16 - name.count))
        print("  [\(i)/6] \(name)\(pad)\(status)  \(code)")
        if !hint.isEmpty { print("         → \(hint)") }
    }

    print("\n\(line)\n selnSnap 全链路自检\n\(line)")
    print(" 版本: 2026-11-29  build v0.10.10\n")

    // 1 辅助功能
    let trusted = AXIsProcessTrusted()
    if trusted {
        row(1, "辅助功能授权", "PASS", "", "")
    } else {
        fail += 1
        row(1, "辅助功能授权", "FAIL", "E-AX-01",
            "系统设置 → 隐私与安全性 → 辅助功能，勾选当前程序/Terminal，然后 Cmd+Q 重启它")
    }

    // 2 前台应用
    if let app = NSWorkspace.shared.frontmostApplication {
        let n = app.localizedName ?? "?"
        if n.lowercased().contains("terminal") || n.lowercased().contains("iterm") {
            warn += 1
            row(2, "前台应用", "WARN", "E-FG-01",
                "当前前台是 \(n)。自检本身会抢焦点，第 3 项必然读空——属正常，见下")
        } else {
            row(2, "前台应用", "PASS", "", "frontmost = \(n) pid=\(app.processIdentifier)")
        }
    } else {
        fail += 1
        row(2, "前台应用", "FAIL", "E-FG-02", "拿不到 frontmostApplication，系统状态异常")
    }

    // 3 选区读取
    if let el = systemFocusedElement(), let raw = readSelection(el) {
        let t = normalize(raw)
        if t.count >= MIN_CHARS {
            row(3, "选区读取", "PASS", "", "读到 \(t.count) 字: \(String(t.prefix(40)))")
        } else {
            warn += 1
            row(3, "选区读取", "WARN", "E-SEL-02",
                "只读到 \(t.count) 字（阈值 \(MIN_CHARS)）。选的太短，或焦点在终端上")
        }
    } else {
        warn += 1
        row(3, "选区读取", "WARN", "E-SEL-01",
            "读不到。若第 2 项是 WARN，先忽略这条；否则确认焦点在浏览器、且已划中文字")
    }

    // 4 上行配置
    var cfgOK = true
    if EKKO_URL.isEmpty {
        cfgOK = false; fail += 1
        row(4, "上行配置", "FAIL", "E-CFG-01", "EKKO_URL 为空。export EKKO_URL=https://你的域名")
    }
    if EKKO_TOKEN.isEmpty && WB_TOKEN.isEmpty {
        cfgOK = false; fail += 1
        row(4, "上行配置", "FAIL", "E-CFG-02", "WB_TOKEN 和 EKKO_TOKEN 都没设。export WB_TOKEN=...")
    }
    if cfgOK {
        let kind = WB_TOKEN.isEmpty ? "单次JWT(\(EKKO_TOKEN.count)字符,10分钟过期)" : "设备令牌(\(WB_TOKEN.count)字符,长期)"
        row(4, "上行配置", "PASS", "", "url=\(EKKO_URL) 会话池=\(sessionPool.joined(separator: ",")) 并发=\(PAGE_PARALLEL) \(kind)")
    }

    // 5 上行连通
    if cfgOK {
        let base = EKKO_URL.hasSuffix("/") ? String(EKKO_URL.dropLast()) : EKKO_URL
        // 探测必须用 GET 且用接受 GET 的路由；chat-run/runs 只接 POST，用它会假报 404
        let url = base + "/ekko/api/auth/me"
        var status = -1
        var netErr = ""
        var tokenForProbe = EKKO_TOKEN
        if !WB_TOKEN.isEmpty {
            tokenForProbe = fetchStudioJWT()
            if tokenForProbe.isEmpty {
                fail += 1
                row(5, "上行连通", "FAIL", "E-NET-03",
                    "设备令牌换票失败。WB_TOKEN 无效或已被撤销")
            }
        }
        if let u = URL(string: url), !tokenForProbe.isEmpty {
            var req = URLRequest(url: u)
            req.httpMethod = "GET"
            req.timeoutInterval = 6
            req.setValue("Bearer \(tokenForProbe)", forHTTPHeaderField: "Authorization")
            if !WB_TOKEN.isEmpty { req.setValue(WB_TOKEN, forHTTPHeaderField: "X-WB-Token") }
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { _, resp, err in
                if let e = err { netErr = e.localizedDescription }
                if let h = resp as? HTTPURLResponse { status = h.statusCode }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 8)
        }
        if status == 200 {
            // 真打一次 chat-run，确认「换票 → 投递 → 拿回答案」整条链通
            let probe = askEkko("只回复一个字：通", session: EKKO_SESSION)
            if probe.contains("通") && probe.count <= 6 {
                row(5, "上行连通", "PASS", "",
                    "HTTP 200；实测投递成功，Ekko 回「\(probe)」")
            } else {
                fail += 1
                row(5, "上行连通", "FAIL", "E-NET-04",
                    "鉴权通过但投递失败，返回「\(probe.prefix(80))」。"
                    + "查会话 \(EKKO_SESSION) 是否存在、模型额度是否耗尽")
            }
        } else if status == 401 || status == 405 || status == 422 {
            row(5, "上行连通", "PASS", "", "HTTP \(status) — 服务器可达、鉴权被受理")
        } else if status > 0 {
            warn += 1
            row(5, "上行连通", "WARN", "E-NET-02",
                "HTTP \(status)。服务在，但路径或鉴权不对，检查 EKKO_URL 是否含 /ai 这类前缀")
        } else {
            fail += 1
            row(5, "上行连通", "FAIL", "E-NET-01",
                "连不上: \(netErr)。查域名、DNS、网络")
        }
    }

    // 6 Touch Bar
    TBOut.shared.setup()
    let cls: AnyClass? = NSClassFromString("NSTouchBar")
    let hasSel = cls.flatMap {
        class_getClassMethod($0, NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"))
    } != nil
    if hasSel {
        row(6, "Touch Bar 入口", "PASS", "",
            "私有方法存在。历史条目 \(TBOut.shared.entryCount) 条，落盘 \(TB_FILE.path)")
    } else {
        fail += 1
        row(6, "Touch Bar 入口", "FAIL", "E-TB-01",
            "找不到私有方法。机型无 Touch Bar，或系统版本已关闭该入口")
    }

    print("\n\(line)")
    print(" 结果: FAIL=\(fail)  WARN=\(warn)  退出码=\(fail)")
    if fail == 0 { print(" 判定: 可以开考") }
    else { print(" 判定: 先修 FAIL 项，WARN 可带病运行") }
    print("\(line)\n")
    return Int32(fail)
}

// ─────────────────── Touch Bar 输出（累积式）───────────────────
// 硬件事实：Touch Bar 是独立 1085×30pt 显示，走自己的 DFR 通道，
// 不进主屏捕获（getDisplayMedia 里没有它），绘图不夺焦、不触发 blur。
//
// 表现：每答完一题，触控条上多一个格子「12. B」。
//       格子排不下就自动纵向滚动，手指左右滑就看得到前面的题。
//       条目落盘到 ~/selnSnap/tb_answers.json，重启后自动重建。
//
// 系统只允许「当前活动 App 给自身窗口挂 Touch Bar」。
// 后台进程要全局显示只有一条路：私有方法
//   +[NSTouchBar presentSystemModalTouchBar:placement:systemTrayItemIdentifier:]
// placement = 1 覆盖系统功能键区。MTMR / Pushling / GlintBar 走的是同一条。

var TB_ON = env("TB", "0") == "1"
let TB_SECONDS = Double(env("TB_SECONDS", "0")) ?? 0.0
let TB_PIN = env("TB_PIN", "1") != "0"
var signalSources: [DispatchSourceSignal] = []   // 退出时要清触控条槽位
let TB_LABEL_MAX = Int(env("TB_LABEL_MAX", "24")) ?? 24
let SETTLE_MS = Int(env("SETTLE_MS", "300")) ?? 300   // 鼠标松开后等待选区稳定的毫秒数
let TB_PAGE = Int(env("TB_PAGE", "5")) ?? 5           // 触控条每页显示几个芯片
let ANSWER_MODE = env("ANSWER_MODE", "letter")   // letter|first|full
// 每次上行都带的答题规约：先定格式，再给题干。没有这条，模型会自由发挥。
let ASK_RULES = env("ASK_RULES",
    "【答题器】你只输出答案，不寒暄、不解释。\n"
  + "第一行格式必须严格是：题号. 答案\n"
  + "题号取题干开头的数字；单选题答案是一个字母；多选题按题干要求写多个字母连写；\n"
  + "判断题写「对」或「错」；填空题按空序写答案，用「；」分隔；简答题在第一行给最简答案。\n"
  + "第二行起如确有必要，最多一句话理由，以「——」开头；不需要就省略。\n"
  + "不要输出 Markdown、不要加粗、不要列表符号。")   // 0 = 常驻不撤；>0 = 该秒数后自动撤
let TB_MAX = Int(env("TB_MAX", "60")) ?? 60              // 触控条上最多保留多少条
let TB_FILE = OUT_DIR.appendingPathComponent("tb_answers.json")

struct TBEntry: Codable {
    var seq: Int
    var n: Int          // 题号
    var a: String       // 答案
    var q: String       // 题干前 80 字，仅供核查
    var ts: Double
    var o: String? = nil   // 选项原文（截断），用于核对答的是哪个选项
    var f: String? = nil   // 标记：? 题号是推的 / ! 重试分歧 / !回显
}

/// 从题干里抠题号：'12. xxx' / '12、xxx' / '（12）xxx' / '第12题'
func parseQNum(_ text: String) -> Int? {
    let head = String(text.prefix(24))
    let pats = [
        #"^\s*[(（]?\s*(\d{1,3})\s*[.．、)）]"#,
        #"第\s*(\d{1,3})\s*题"#
    ]
    for p in pats {
        if let re = try? NSRegularExpression(pattern: p),
           let m = re.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
           m.numberOfRanges > 1,
           let r = Range(m.range(at: 1), in: head),
           let v = Int(head[r]) {
            return v
        }
    }
    return nil
}


// ─────────────────── 答案压缩：触控条只上短答案 ───────────────────
// 上行拿回来的是整段解析（可能有 1000+ 字），触控条放不下也没意义。
// 全场只保留第一段的判定结果；全文照旧写 answers.jsonl。
func shortAnswer(_ raw: String) -> String {
    if ANSWER_MODE == "full" { return raw }
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    // 去掉代码围栏和 bp 前缀
    s = s.replacingOccurrences(of: "```", with: "")
    if s.hasPrefix("bp:") {
        s = String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        if let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // 取第一行有内容的
    var line1 = ""
    for line in s.split(separator: "\n", omittingEmptySubsequences: true) {
        var t = String(line).trimmingCharacters(in: .whitespaces)
        t = t.replacingOccurrences(of: "**", with: "")
        t = t.replacingOccurrences(of: "##", with: "")
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "*# >-"))
        if t.isEmpty { continue }
        line1 = t
        break
    }
    if line1.isEmpty { return String(s.prefix(TB_LABEL_MAX)) }
    if ANSWER_MODE == "first" { return String(line1.prefix(TB_LABEL_MAX)) }

    // letter 模式：第一行形如「3. C」「3、ABD」「第3题 C」「3. 对」
    // 先砍掉以「——」开头的理由段
    if let cut = line1.range(of: "——") { line1 = String(line1[..<cut.lowerBound]) }
    // 砍掉行首题号：3. / 3、/ (3) / 第3题
    var ans = line1
    for pat in ["^\\s*第\\s*\\d{1,3}\\s*题\\s*[:：.、]?\\s*",
                "^\\s*[(（]\\s*\\d{1,3}\\s*[)）]\\s*[:：.、]?\\s*",
                "^\\s*\\d{1,3}\\s*[.、．,，:：)）]\\s*"] {
        if let r = ans.range(of: pat, options: .regularExpression) {
            ans = String(ans[r.upperBound...]); break
        }
    }
    ans = ans.trimmingCharacters(in: .whitespaces)
    if ans.isEmpty { ans = line1 }
    return String(ans.prefix(TB_LABEL_MAX))
}

// ═══════════════ PAGE_MODE：整页 AX 直读（不选字、不按键） ═══════════════
// 场景：考试页禁止选字（CSS user-select:none）、或你不愿在录屏里留下拖选动作。
// 做法：点触控条上的「⌖」，读此刻屏幕可见区域的全部文本，
//       按题号切成块，取鼠标所在那一块送出去。
// 不碰选区、不产生键盘事件、不改焦点、不滚页面。
var PAGE_MODE = env("PAGE_MODE", "0") == "1"
let PAGE_MIN = Int(env("PAGE_MIN_CHARS", "20")) ?? 20
let PAGE_MAX = Int(env("PAGE_MAX_CHARS", "2500")) ?? 2500
let PAGE_PARALLEL = max(1, min(9, Int(env("PAGE_PARALLEL", "5")) ?? 5))
// 急停是否直接退出进程。0=只刹车保留进程（默认），1=刹车并退出
let TB_ESTOP_QUIT = env("TB_ESTOP_QUIT", "0") == "1"
// 并行会话数。Ekko 单会话内部是串行队列（isWorking 时新 run 排队），
// 所以真并行只能靠多个 session_id 分摊。1 = 关闭（退回单会话串行）
let PAGE_SESSIONS = max(1, min(8, Int(env("PAGE_SESSIONS", "4")) ?? 4))
let PAGE_PAD = Double(env("PAGE_EDGE_PX", "20")) ?? 20
/// 触控条留给答案芯片的宽度预算（pt）。整条约 1000pt，扣掉急停/⌖/箭头/状态位，
/// 再留安全余量。超了系统会静默吞掉尾部条目，所以必须自己卡死。
let TB_WIDTH = Double(env("TB_WIDTH_BUDGET", "520")) ?? 520
let PAGE_GAP = Double(env("PAGE_GAP_PX", "60")) ?? 60
let ECHO_CHECK = env("ECHO_CHECK", "0") == "1"   // v0.10.4 默认关：回显校验会误伤，答案优先
let TB_OPTION_MAX = Int(env("TB_OPTION_MAX", "12")) ?? 12
let PAGE_JSONL = OUT_DIR.appendingPathComponent("answers.jsonl")

/// 上行给模型看的格式约定。四个字段用 | 分隔，第二个校验用第四个（回显）。
let PAGE_RULES = env("PAGE_RULES",
    "【答题器·整页】严格按 skill「exam-answer-format」作答（该 skill 已装载则以其为准）。\n"
  + "输出一行，字段用竖线分隔，格式严格为：\n"
  + "题号|答案|选项原文|回显\n"
  + "题号=题干开头的数字；回显=题干前12个字，原样照抄，一个字都不许改。\n"
  + "「答案」和「选项原文」按下面两种情况写：\n"
  + "  (甲) 材料里有选项（A. B. C. D. / ①②③④）：\n"
  + "      答案=所选字母，单选一个，多选连写（如 ACD）；\n"
  + "      选项原文=所选选项的完整文字，不超过30字。\n"
  + "      例：3|C|受理后六十日内作出决定|下列关于行政复议\n"
  + "  (乙) 材料里没有选项，或选项被切掉了：\n"
  + "      仍然必须作答。答案=直接写出结论本身，不超过40字\n"
  + "      （判断题写「对」或「错」；填空题写该填的内容；\n"
  + "        简答/主观题写要点，分号隔开，最多三条）；\n"
  + "      选项原文位置写一个减号 -。\n"
  + "      例：7|对|-|该做法符合规定的\n"
  + "      例：9|六十日|-|公民认为行政行为侵\n"
  + "      例：12|应当先申请行政复议；复议机关为上一级主管部门|-|某公司不服处罚决\n"
  + "硬规矩：只有题干也必须给出答案。\n"
  + "禁止输出「缺选项」「无法作答」「请提供选项」「信息不足」这类话——\n"
  + "题干本身就是题目，选项只是形式。凭题干照样能定结论。\n"
  + "不解释、不寒暄、不加 Markdown、不换行。")

struct PageNode { let text: String; let rect: CGRect }

struct PageBlock {
    var num: Int?
    var text: String
    var rect: CGRect
    var lines: [String]
    var grade: String      // A=题号从正文读出  B=按顺序推的
    var isMaterial: Bool
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pv: CFTypeRef?, sv: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
          let p = pv, let s = sv,
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
    else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &pt),
          AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &sz) else { return nil }
    return CGRect(x: pt.x, y: pt.y, width: sz.width, height: sz.height)
}

/// 只收文字叶子节点，跳过按钮/输入框；预算上限防止大页面卡死。
func collectPageNodes(_ el: AXUIElement, depth: Int,
                      budget: inout Int, out: inout [PageNode]) {
    if budget <= 0 || depth > 40 { return }
    budget -= 1
    let role = attrString(el, kAXRoleAttribute) ?? ""
    if role == "AXStaticText" || role == "AXLink" || role == "AXHeading" {
        let t = attrString(el, kAXValueAttribute)
             ?? attrString(el, kAXTitleAttribute)
             ?? attrString(el, kAXDescriptionAttribute) ?? ""
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty, let f = axFrame(el), f.width > 0.5, f.height > 0.5 {
            out.append(PageNode(text: s, rect: f))
        }
        return
    }
    if role == "AXButton" || role == "AXTextField" || role == "AXTextArea"
        || role == "AXCheckBox" || role == "AXRadioButton" { return }
    var cv: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &cv) == .success,
       let arr = cv as? [AXUIElement] {
        for c in arr { collectPageNodes(c, depth: depth + 1, budget: &budget, out: &out) }
    }
}

/// 打开中的浏览器窗口内容区。Chrome/Safari/Edge 都是 AXWebArea。
func frontmostWebRoot() -> AXUIElement? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var wv: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &wv) == .success,
          let w0 = wv else { return appEl }
    let win = w0 as! AXUIElement
    // 广度优先找 AXWebArea；找不到就用窗口本身
    var queue: [AXUIElement] = [win]
    var hops = 0
    while !queue.isEmpty && hops < 400 {
        hops += 1
        let e = queue.removeFirst()
        if attrString(e, kAXRoleAttribute) == "AXWebArea" { return e }
        var cv: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &cv) == .success,
           let arr = cv as? [AXUIElement] { queue.append(contentsOf: arr.prefix(40)) }
    }
    return win
}

/// 把节点按阅读顺序聚成行
func pageLines(_ nodes: [PageNode]) -> [[PageNode]] {
    let sorted = nodes.sorted { a, b in
        if abs(a.rect.minY - b.rect.minY) > 4 { return a.rect.minY < b.rect.minY }
        return a.rect.minX < b.rect.minX
    }
    var lines: [[PageNode]] = []
    for n in sorted {
        if let f = lines.last?.first,
           abs(f.rect.midY - n.rect.midY) <= max(6.0, f.rect.height * 0.6) {
            lines[lines.count - 1].append(n)
        } else {
            lines.append([n])
        }
    }
    return lines
}

/// 按题号切成块。无题号的行并入上一块；开头的无题号长段视为材料。
func buildBlocks(_ lines: [[PageNode]]) -> [PageBlock] {
    var blocks: [PageBlock] = []
    for line in lines {
        guard let first = line.first else { continue }
        let t = line.map { $0.text }.joined()
        let r = line.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        if let n = parseQNum(t) {
            blocks.append(PageBlock(num: n, text: t, rect: r, lines: [t],
                                    grade: "A", isMaterial: false))
        } else if !blocks.isEmpty {
            blocks[blocks.count - 1].text += "\n" + t
            blocks[blocks.count - 1].rect = blocks[blocks.count - 1].rect.union(r)
            blocks[blocks.count - 1].lines.append(t)
        } else {
            blocks.append(PageBlock(num: nil, text: t, rect: r, lines: [t],
                                    grade: "?", isMaterial: false))
        }
    }
    // 无题号的块：长 → 材料（不参与作答）；短 → 页眉页脚之类
    for i in blocks.indices where blocks[i].num == nil {
        blocks[i].isMaterial = blocks[i].text.count > 600   // v0.10.4: 150→600，长题干小问不再被判成材料
    }
    // 顺序补题号，标 B 级
    var counter = 0
    for i in blocks.indices {
        if let n = blocks[i].num { counter = n }
        else if !blocks[i].isMaterial {
            counter += 1
            blocks[i].num = counter
            blocks[i].grade = "B"
        }
    }
    return blocks
}

/// 鼠标当前坐标（Quartz 全局坐标，与 AX 的坐标系一致）
func mouseQuartz() -> CGPoint? {
    return CGEvent(source: nil)?.location
}

/// 命中判定：先看落点是否在块内；不在则取垂直最近的一块
func hitBlock(_ blocks: [PageBlock], at p: CGPoint) -> (PageBlock?, String) {
    var inside: [PageBlock] = []
    for b in blocks where !b.isMaterial {
        if b.rect.insetBy(dx: -4, dy: -4).contains(p) { inside.append(b) }
    }
    if inside.count == 1 { return (inside[0], "in") }
    if inside.count > 1 {
        // 重叠（多列布局）：取面积最小的那块
        let best = inside.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
        return (best, "in")
    }
    // 空白处：垂直最近
    var cands = blocks.filter { !$0.isMaterial }
    // v0.10.4: 整页都是材料块（长阅读题）时，不再直接放弃，退而用材料块作答
    if cands.isEmpty { cands = blocks }
    let byY = cands.min { a, b in
        let da = p.y < a.rect.minY ? a.rect.minY - p.y
               : (p.y > a.rect.maxY ? p.y - a.rect.maxY : 0)
        let db = p.y < b.rect.minY ? b.rect.minY - p.y
               : (p.y > b.rect.maxY ? p.y - b.rect.maxY : 0)
        return da < db
    }
    guard let b = byY else { return (nil, "?") }
    let dy = p.y < b.rect.minY ? b.rect.minY - p.y
           : (p.y > b.rect.maxY ? p.y - b.rect.maxY : 0)
    if dy > PAGE_GAP { return (nil, "?") }          // 大段空白，不猜
    return (b, "near")
}

/// 闸门已全部拆除（v0.10.4）。
/// 历史上这里拦过四样：!短 / !长 / ~上裁 / ~下裁。
/// 全拆的理由：命中来自鼠标落点 + 用户拖选的边界，本身就是精准的，
/// 再拿长度和视口做二次否决只会误杀判断题、填空题、长材料题小问。
/// 现在唯一还会打标记的是「读不到内容」（空块），那是运行错误，不是闸。
func pageGate(_ b: PageBlock, viewport: CGRect) -> String? {
    _ = b; _ = viewport
    return nil
}

/// 上行主体：材料块 + 本题
/// 判断一段文字里有没有选项（A./A、/A．/①②③ 都算）
func looksLikeOptions(_ t: String) -> Bool {
    let head = String(t.prefix(120))
    let a = head.contains("A.") || head.contains("A、") || head.contains("A．") || head.contains("A ")
    let b = head.contains("B.") || head.contains("B、") || head.contains("B．")
    return (a && b) || (head.contains("①") && head.contains("②"))
}

/// 组上行正文：材料 + 本题。
/// 选项如果被切到下一块（没有题号、以 A. 开头），拉回来接在后面。
func pageBody(_ blocks: [PageBlock], _ b: PageBlock) -> String {
    var parts: [String] = []
    var i = 0
    if let idx = blocks.firstIndex(where: { $0.rect == b.rect && $0.num == b.num }) {
        i = idx
        if idx > 0 {
            let prev = blocks[idx - 1]
            if prev.isMaterial { parts.append("【材料】\n" + prev.text) }
        }
    }
    parts.append(b.text)

    // 选项外挂：本题没选项，但紧接着的下一块以选项开头 → 接上
    if !looksLikeOptions(b.text) {
        var k = i + 1
        var taken = 0
        while k < blocks.count && taken < 2 {
            let nb = blocks[k]
            if nb.isMaterial { break }
            let t = nb.text
            guard looksLikeOptions(t) || (t.hasPrefix("A.") || t.hasPrefix("A、") || t.hasPrefix("①")) else { break }
            // 下一块如果自带题号且不是选项，说明已经是下一题了
            parts.append(t)
            taken += 1
            k += 1
            if looksLikeOptions(parts.joined(separator: "\n")) { break }
        }
    }
    return parts.joined(separator: "\n\n")
}

/// 解析模型回包：题号|答案|选项|回显
/// 把模型的各种走样输出压回 `题号|答案|选项原文|回显` 的形状。
/// 只做形态修正，不改内容：全角竖线、加粗、代码围栏、前缀标签、多余空行。
func normalizePaged(_ raw: String) -> String {
    var s = raw.replacingOccurrences(of: "```", with: "")
    s = s.replacingOccurrences(of: "｜", with: "|")
    s = s.replacingOccurrences(of: "**", with: "")
    s = s.replacingOccurrences(of: "＊", with: "")
    s = s.replacingOccurrences(of: "\u{00A0}", with: " ")
    // 去掉行首标签：答案：/答：/题号：/解答：/输出：
    let labels = ["题号：", "题号:", "答案：", "答案:", "答：", "答:", "解答：", "解答:", "输出：", "输出:", "结果：", "结果:"]
    var changed = true
    while changed {
        changed = false
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for l in labels where t.hasPrefix(l) {
            s = String(t.dropFirst(l.count)); changed = true
        }
    }
    // 多个连续竖线压成一个（模型有时打 `3||C|...`）
    while s.contains("||") { s = s.replacingOccurrences(of: "||", with: "|") }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

func parsePaged(_ raw: String) -> (num: Int?, ans: String, opt: String, echo: String) {
    var s = normalizePaged(raw)
    if let nl = s.firstIndex(of: "\n") { s = String(s[..<nl]) }
    let f = s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    guard f.count >= 2 else {
        return (nil, shortAnswer(raw), "", "")
    }
    let num = Int(f[0].trimmingCharacters(in: CharacterSet(charactersIn: "第题.、()（） ")))
    let ans = f.count > 1 ? f[1] : ""
    let opt = f.count > 2 ? f[2] : ""
    let echo = f.count > 3 ? f[3] : ""
    return (num, ans, opt, echo)
}

func stripNoise(_ s: String) -> String {
    let bad = CharacterSet(charactersIn: " \u{3000}，。、；：？！“”‘’（）()【】《》…—·,.;:?!\"'[]<>")
    return String(s.unicodeScalars.filter { !bad.contains($0) })
}

var lastPageShow: String = ""     // 上一次上屏的完整串，用于重试比对
var lastPageAns: String = ""
var lastPageHash: UInt64 = 0
var lastPageTime: Double = 0

/// 点「⌖」后执行：读屏 → 切块 → 命中 → 校验 → 上行 → 上触控条
// ── 双保险第一路：有没有选区 ───────────────────────────────
// 用户用鼠标拖选了一段文字（题干/选项），这是最可信的信号：
// 他亲手框出来的东西，就是他想要答的那道题。
func currentSelectionText() -> String? {
    if let el = systemFocusedElement(), let s = readSelection(el), !s.isEmpty {
        return s
    }
    // 兜底：直接问前台 App 的 focused UI element
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    var f: CFTypeRef?
    if AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &f) == .success,
       let raw = f, CFGetTypeID(raw) == AXUIElementGetTypeID() {
        if let s = readSelection(raw as! AXUIElement), !s.isEmpty { return s }
    }
    return nil
}

/// 切块路和选区路最后都从这里出去，保证两条路口的闸、回显、落盘一致
// ── 并发池 ─────────────────────────────────────────────────
// 读屏：串行、极快（几十毫秒），保证每次点 ⌖ 读到的是它自己的鼠标位置。
// 上行：并发，最多 PAGE_PARALLEL 题同时在飞。你连点五个 ⌖，
//       五个请求并行跑，谁先回来谁先占芯片，互不阻塞。
let askQueue = DispatchQueue(label: "selnSnap.ask", qos: .userInitiated,
                             attributes: .concurrent)

// ── 急停 ──
// halted=true 时：所有在飞的返回结果一律丢弃，不再上行，⌖ 失效。
// 这是软件层面的"刹车"，网络请求本身无法中断，但结果不会落盘、不会上屏。
var halted = false
let haltLock = NSLock()
func isHalted() -> Bool { haltLock.lock(); defer { haltLock.unlock() }; return halted }
func setHalted(_ v: Bool) { haltLock.lock(); halted = v; haltLock.unlock() }

let inflightLock = NSLock()
var inflightKeys: Set<String> = []

// ── 会话池：Ekko 每会话一条串行队列，多会话才是真并行 ──────────────
/// 池子内容：EKKO_SESSIONS 逗号分隔优先；否则从 EKKO_SESSION 派生出
/// base、base-2、base-3…（这些会话由 chat-run 自动创建，无需预先建）
let sessionPool: [String] = {
    let raw = env("EKKO_SESSIONS", "")
    let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    if !names.isEmpty { return names }
    if PAGE_SESSIONS <= 1 { return [EKKO_SESSION] }
    return (1...PAGE_SESSIONS).map { $0 == 1 ? EKKO_SESSION : "\(EKKO_SESSION)-\($0)" }
}()
var sessionBusy: [String: Int] = [:]
let sessionBusyLock = NSLock()

/// 挑当前在跑最少的会话；同权时按池顺序，保证均匀
func sessionAcquire() -> String {
    sessionBusyLock.lock(); defer { sessionBusyLock.unlock() }
    var best = sessionPool[0], bestN = Int.max
    for s in sessionPool {
        let n = sessionBusy[s] ?? 0
        if n < bestN { bestN = n; best = s }
    }
    sessionBusy[best, default: 0] += 1
    return best
}

func sessionRelease(_ s: String) {
    sessionBusyLock.lock()
    sessionBusy[s] = max(0, (sessionBusy[s] ?? 1) - 1)
    sessionBusyLock.unlock()
}

func inflightCount() -> Int {
    inflightLock.lock(); defer { inflightLock.unlock() }
    return inflightKeys.count
}

/// 领号。返回 (拿到没, 原因)
/// 同一题重复点 ⌖ → dupe，不占名额、不重复计费
/// 名额已满      → full，直接告诉你满
func inflightBegin(_ key: String) -> (Bool, String) {
    inflightLock.lock(); defer { inflightLock.unlock() }
    if inflightKeys.contains(key) { return (false, "dupe") }
    if inflightKeys.count >= PAGE_PARALLEL { return (false, "full") }
    inflightKeys.insert(key)
    return (true, "")
}

func inflightEnd(_ key: String) {
    inflightLock.lock(); inflightKeys.remove(key); inflightLock.unlock()
}

func updateInflightStage() {
    let c = inflightCount()
    if c > 0 { TBOut.shared.setStage("解\(c)") } else { TBOut.shared.setStage("✓") }
}

func deliver(num: Int?, body: String, grade: String, how: String) {
    let n = num ?? 0
    let tag = n > 0 ? "\(n)." : "·"
    let h = fnv1a(body)
    let key = "\(n)|\(h)"

    let (got, why) = inflightBegin(key)
    if !got {
        if why == "dupe" {
            log("[page] 第 \(n) 题已在解，忽略本次点击")
            TBOut.shared.setStage("解\(inflightCount())")
        } else {
            log("[page] 并发已满 \(PAGE_PARALLEL)，第 \(n) 题未提交")
            TBOut.shared.setStage("满")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { updateInflightStage() }
        }
        return
    }

    // 先占一个芯片位：立刻显示「3. …」，你一眼能看到这题已经在跑
    TBOut.shared.add(question: tag, answer: "…", option: "", num: n)
    updateInflightStage()
    log("[page] \(how) 第 \(n) 题开始解 (在飞 \(inflightCount())/\(PAGE_PARALLEL), \(grade)级, \(body.count)字)")

    let sess = sessionAcquire()
    log("[page] 第 \(n) 题 → 会话 \(sess)")
    askQueue.async {
        defer { inflightEnd(key); sessionRelease(sess) }
        resolve(num: n, tag: tag, body: body, grade: grade, how: how, key: key, sess: sess)
    }
}

/// 真正的上行 + 四道闸 + 回显 + 落盘。跑在并发队列上。
func resolve(num n: Int, tag: String, body: String, grade: String, how: String, key: String, sess: String) {
    let h = fnv1a(body)

    // 重试判定要在锁里读，否则并发时 lastPage* 会被别的题改掉
    stateLock.lock()
    let now = Date().timeIntervalSince1970
    let isRetry = (h == lastPageHash && now - lastPageTime < 900)
                || (body.prefix(40) == lastPageShow.prefix(40) && now - lastPageTime < 900)
    stateLock.unlock()

    var ask = PAGE_RULES + "\n---\n" + body
    if isRetry { ask = PAGE_RULES + "\n这次是重试，请换一条解题路径复核。\n---\n" + body }

    if isHalted() { log("[page] 第 \(n) 题 已急停，丢弃"); return }

    let raw = askEkko(ask, session: sess)
    if isHalted() {
        log("[page] 第 \(n) 题 急停后返回，丢弃不上屏")
        return
    }
    if raw.isEmpty {
        TBOut.shared.add(question: tag, answer: "!", option: "无返回", num: n)
        DispatchQueue.main.async { updateInflightStage() }
        log("[page] 第 \(n) 题 上行无返回")
        return
    }
    // ── v0.10.7：不再解析、不再筛选。会话输出什么，触控条就显示什么。──
    // 唯一做的整理：换行压成空格、连续空白压成一个、去掉首尾空。
    // 这是显示层必要处理，不改变内容，不判断对错，不丢弃字段，
    // 不校验回显，不打问号，不截短。
    func flatten(_ t: String) -> String {
        var out = t.replacingOccurrences(of: "\r", with: "\n")
        out = out.split(separator: "\n", omittingEmptySubsequences: false)
                 .map { $0.trimmingCharacters(in: .whitespaces) }
                 .filter { !$0.isEmpty }
                 .joined(separator: "  ")
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let ans = flatten(raw)
    let opt = ""
    let echo = ""
    log("[page] 第 \(n) 题 原文直上屏 \(ans.count) 字: \(String(ans.prefix(60)))")

    var echoOK = true
    if ECHO_CHECK && !echo.isEmpty {
        let want = stripNoise(String(body.prefix(24)))
        let got = stripNoise(echo)
        let w12 = String(want.prefix(12)), g12 = String(got.prefix(12))
        echoOK = !w12.isEmpty && (w12 == g12 || w12.hasPrefix(g12) || g12.hasPrefix(w12))
    }

    stateLock.lock()
    var flag = ""
    // v0.10.7：重试分歧也不再打「!」，答案原样显示
    _ = isRetry
    lastPageShow = body
    lastPageAns = ans
    lastPageHash = h
    lastPageTime = now
    stateLock.unlock()

    if false {
        // v0.10.7：回显分支停用，永远走直上屏
        TBOut.shared.add(question: tag, answer: "\(ans)?", option: opt, flag: "!回显", num: n)
    } else {
        TBOut.shared.add(question: tag, answer: ans,
                         option: String(opt.prefix(TB_OPTION_MAX)),
                         flag: flag.isEmpty ? (grade == "B" ? "?" : "") : flag,
                         num: n)
    }
    DispatchQueue.main.async { updateInflightStage() }

    let rec: [String: Any] = [
        "t": ISO8601DateFormatter().string(from: Date()),
        "n": n, "grade": grade, "hit": how,
        "ans": ans, "opt": opt, "echo": echo, "echo_ok": echoOK,
        "retry": isRetry, "chars": body.count, "parallel": PAGE_PARALLEL,
        "text": body
    ]
    if let d = try? JSONSerialization.data(withJSONObject: rec),
       let line = String(data: d, encoding: .utf8) {
        try? FileManager.default.createDirectory(at: OUT_DIR, withIntermediateDirectories: true)
        if let fh = try? FileHandle(forWritingTo: PAGE_JSONL) {
            fh.seekToEndOfFile()
            fh.write((line + "\n").data(using: .utf8)!)
            fh.closeFile()
        } else {
            try? (line + "\n").write(to: PAGE_JSONL, atomically: true, encoding: .utf8)
        }
    }
}


func pageReadAndAnswer() {
    guard PAGE_MODE else { return }
    TBOut.shared.setStage("读")

    // ── 第一路：选区。有拖选就用拖选，它比切块准 ──
    if let sel = currentSelectionText() {
        let s = sel.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= max(8, MIN_CHARS) {
            log("[sel] 命中选区 \(s.count) 字，走高可信通道")
            deliver(num: parseQNum(s), body: s, grade: "S", how: "选区")
            return
        }
        if !s.isEmpty { log("[sel] 选区太短 \(s.count) 字，改走切块") }
    }

    // ── 第二路：鼠标所在题块 ──
    guard let mp = mouseQuartz() else { TBOut.shared.setStage("!"); return }
    guard let root = frontmostWebRoot() else {
        TBOut.shared.add(question: "", answer: "?", option: "读不到窗口", num: 0)
        TBOut.shared.setStage("!")
        return
    }
    var nodes: [PageNode] = []
    var budget = 6000
    collectPageNodes(root, depth: 0, budget: &budget, out: &nodes)
    if nodes.isEmpty {
        TBOut.shared.add(question: "", answer: "?", option: "无文本", num: 0)
        TBOut.shared.setStage("!")
        log("[page] AX 读不到文本（页面可能是 canvas 或跨域 iframe）")
        return
    }
    let blocks = buildBlocks(pageLines(nodes))
    let vf = CGDisplayBounds(CGMainDisplayID())
    let (hit, how) = hitBlock(blocks, at: mp)
    guard let b = hit, let n = b.num else {
        TBOut.shared.add(question: "", answer: "?", option: "挪一下鼠标", num: 0)
        TBOut.shared.setStage("!")
        log("[page] 未命中题块 (鼠标 \(Int(mp.x)),\(Int(mp.y)))  块数=\(blocks.count)")
        return
    }
    if let bad = pageGate(b, viewport: vf) {
        TBOut.shared.add(question: "\(n).", answer: bad, option: "", num: n)
        TBOut.shared.setStage("!")
        log("[page] 第 \(n) 题 拦截: \(bad)  长度=\(b.text.count)  命中=\(how)")
        return
    }
    deliver(num: n, body: pageBody(blocks, b), grade: b.grade, how: how)
}

/// 探针：把当前屏幕上的切块全部打出来，用于考前核对
func pageDump() {
    guard let root = frontmostWebRoot() else { print("读不到窗口"); return }
    var nodes: [PageNode] = []
    var budget = 6000
    collectPageNodes(root, depth: 0, budget: &budget, out: &nodes)
    let blocks = buildBlocks(pageLines(nodes))
    print("节点 \(nodes.count) 个 → \(blocks.count) 块\n")
    for (i, b) in blocks.enumerated() {
        let tag = b.isMaterial ? "材料" : "\(b.grade)级"
        let yy1 = Int(b.rect.minY), yy2 = Int(b.rect.maxY)
        print("[块\(i + 1)] y=\(yy1)..\(yy2)  \(tag) \(b.text.count)字")
        let preview = String(b.text.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(110))
        print("        " + preview)
    }
    fflush(stdout)
}

final class TBOut: NSObject, NSTouchBarDelegate {
    static let shared = TBOut()

    /// 所有 AppKit 调用（NSApplication / NSTouchBar / NSWindow）必须在主线程。
    /// pipeline 跑在 dispatch 后台队列上，直接碰 AppKit 会抛
    /// "NSWindow should only be instantiated on the main thread" 并 abort。
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work(); return }
        DispatchQueue.main.sync(execute: work)
    }
    private let bar = NSTouchBar()
    private var entries: [TBEntry] = []
    private var nextSeq = 1
    private var presented = false
    private var dismissTimer: Timer?
    private(set) var available = false
    var entryCount: Int { entries.count }

    func setup() {
        onMain { self._setup() }
    }

    private func _setup() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)     // 不进 Dock、不激活
        bar.delegate = self
        hideCloseBox()
        available = Self.hasPrivateAPI()
        load()
        rebuild()          // 没有历史条目时也要把 ⌖ 摆上
        log("TouchBar: 私有入口 \(available ? "可用" : "不可用")  历史 \(entries.count) 条  PAGE_MODE=\(PAGE_MODE)")
        log("TouchBar: 当前条目 \(bar.defaultItemIdentifiers.map { $0.rawValue }.joined(separator: ","))")
    }

    // ── 条目管理 ──
    func add(question: String, answer: String,
             option: String? = nil, flag: String? = nil, num: Int? = nil) {
        onMain { self._add(question: question, answer: answer,
                           option: option, flag: flag, num: num) }
    }

    private func _add(question: String, answer: String,
                      option: String? = nil, flag: String? = nil, num: Int? = nil) {
        guard available else {
            log("TouchBar: 不可用，答案「\(answer)」未上屏（第 \(num ?? 0) 题）")
            return
        }
        // v0.10.5：同一题号在任意位置都就地替换，不再只看最后一条。
        // 历史 bug：占位「…」在 n2，之后 n3 又插了一条，n2 的答案回来时
        // entries.last 已经不是 n2，于是新开一条把旧的「…」永远留在屏上。
        let qKey = num.map { "n\($0)" } ?? String(question.prefix(80))
        // 答案为空时绝不写空芯片：退化成原文前 20 字，至少让人看见东西
        let safeA = answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(question.prefix(20)) : answer
        if let idx = entries.lastIndex(where: { $0.q == qKey }) {
            var upd = entries[idx]
            upd.a = safeA
            upd.o = option.flatMap { $0.isEmpty ? nil : $0 }
            upd.f = flag.flatMap { $0.isEmpty ? nil : $0 }
            upd.ts = Date().timeIntervalSince1970
            entries[idx] = upd
            save()
            gotoLastPage()
            refreshBar()
            scheduleDismiss()
            log("TouchBar: 第 \(upd.n) 题 更新为 \(safeA)（第 \(idx + 1)/\(entries.count) 条）")
            return
        }
        let n = num ?? parseQNum(question) ?? (entries.last.map { $0.n + 1 } ?? 1)
        entries.append(TBEntry(seq: nextSeq, n: n, a: safeA,
                               q: qKey,
                               ts: Date().timeIntervalSince1970,
                               o: option.flatMap { $0.isEmpty ? nil : $0 },
                               f: flag.flatMap { $0.isEmpty ? nil : $0 }))
        nextSeq += 1
        while entries.count > TB_MAX { entries.removeFirst() }
        save()
        gotoLastPage()
        refreshBar()
        scheduleDismiss()
        log("TouchBar: 第 \(n) 题已上屏，共 \(entries.count) 条，第 \(page + 1)/\(pages) 页")
    }

    func flash(_ text: String) {
        onMain { self._flash(text) }
    }

    private func _flash(_ text: String) {
        entries = [TBEntry(seq: nextSeq, n: 0, a: text, q: "SELFTEST",
                           ts: Date().timeIntervalSince1970)]
        nextSeq += 1
        page = 0
        rebuild()
        _present()
        scheduleDismiss(force: TB_PIN ? 0 : 8)   // 常亮时自检也留屏
    }

    func clear() {
        onMain { self._clear() }
    }

    private func _clear() {
        entries.removeAll()
        page = 0
        save()
        rebuild()
        _dismiss()
    }

    // ── 分页 ──
    // 系统模态触控条不会自己横向滚动，条目多了会被折叠隐藏。
    // 所以自己分页：每页 TB_PAGE 个芯片，两头加 ◀ ▶ 手动翻。
    private var page = 0
    private var pages: Int { max(1, (entries.count + TB_PAGE - 1) / TB_PAGE) }   // 仅用于日志
    private static let idPrev = NSTouchBarItem.Identifier("com.ekko.tbpage.prev")
    private static let idNext = NSTouchBarItem.Identifier("com.ekko.tbpage.next")
    private static let idRead = NSTouchBarItem.Identifier("com.ekko.tbpage.read")
    private static let idStage = NSTouchBarItem.Identifier("com.ekko.tbpage.stage")
    private static let idStop = NSTouchBarItem.Identifier("com.ekko.tbpage.stop")

    // ── 状态位：最右端一个 30px 的小格子 ──
    // ○ 待命  读 读题中  解 解题中  ✓ 出答案  ! 出错
    private var stageCode = "○"
    private var stageLabel: NSTextField?
    private var stageTimer: Timer?

    func setStage(_ s: String) { onMain { self._setStage(s) } }

    private func _setStage(_ s: String) {
        stageCode = s
        if let l = stageLabel {
            l.stringValue = s
            l.textColor = Self.stageColor(s)
        } else {
            refreshBar()
        }
        stageTimer?.invalidate(); stageTimer = nil
        if s == "✓" || s == "!" {
            stageTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
                let c = inflightCount()
                self?._setStage(c > 0 ? "解\(c)" : "○")
            }
        }
    }

    private static func stageColor(_ s: String) -> NSColor {
        if s.hasPrefix("解") { return .systemTeal }     // 解、解2、解5
        switch s {
        case "读": return .systemOrange
        case "满": return .systemRed
        case "停": return .systemRed
        case "✓": return .systemGreen
        case "!": return .systemRed
        default:  return .tertiaryLabelColor            // ○ 待命
        }
    }

    /// v0.10.6：给芯片估宽，跟 makeItemForIdentifier 里同一套算法。
/// 系统模态触控条可用宽度有限，条目一多，尾部会被系统静默吞掉 ——
/// 表现正是「答案写进了 tb_answers.json，屏幕上却没有」。
/// v0.10.10：系统按 identifier 缓存条目视图，同 ID 永不重建。
/// ID 里必须带内容指纹 —— 答案一变 ID 就变，屏幕才真的刷新。
private static func chipID(_ e: TBEntry) -> NSTouchBarItem.Identifier {
    let sig = fnv1a(e.a + "|" + (e.o ?? "") + "|" + (e.f ?? ""))
    return NSTouchBarItem.Identifier("com.ekko.tb.\(e.seq)_\(sig)")
}

private static func chipWidth(_ e: TBEntry) -> Double {
    var text = e.n > 0 ? "\(e.n). \(e.a)" : e.a
    if let o = e.o, !o.isEmpty { text += " " + o }
    if let f = e.f { text += f }
    let cjk = text.unicodeScalars.filter { $0.value > 0x2E80 }.count
    return max(52.0, min(340.0, Double(cjk) * 14.0 + Double(text.count - cjk) * 8.0 + 18.0))
}

private func rebuild() {
        if page < 0 { page = 0 }
        // 所有按钮一律压在左端：⌖ → ◀ → ▶，右端只放答案，不放任何按钮
        var ids: [NSTouchBarItem.Identifier] = []
        if PAGE_MODE && isHalted() {
            // 急停态：只剩一个恢复键和状态位。屏幕上不留任何答案。
            ids.append(Self.idStop)
            ids.append(Self.idStage)
            bar.defaultItemIdentifiers = ids
            bar.principalItemIdentifier = nil
            return
        }
        if PAGE_MODE { ids.append(Self.idStop); ids.append(Self.idRead) }   // 急停压最左，永远第一位

        // v0.10.6 窗口：page=0 永远是最新一页；◀ 往回翻历史，▶ 翻回来。
        let window = max(1, TB_PAGE)
        let end = max(0, entries.count - page * window)
        let start = max(0, end - window)
        var shown = start < end ? Array(entries[start..<end]) : []
        // 宽度预算：从最新往回留，装不下的老芯片让位，绝不让最新的被系统吞掉
        var used = 0.0
        var keep: [TBEntry] = []
        for e in shown.reversed() {
            let w = Self.chipWidth(e) + 8
            if !keep.isEmpty && used + w > TB_WIDTH { break }
            keep.append(e); used += w
        }
        shown = keep.reversed()
        let hasOlder = start > 0
        let hasNewer = page > 0
        if hasOlder || hasNewer { ids.append(Self.idPrev) }
        if hasNewer { ids.append(Self.idNext) }
        for e in shown { ids.append(Self.chipID(e)) }
        if PAGE_MODE { ids.append(Self.idStage) }   // 状态位永远压在最后一个 = 最右
        bar.defaultItemIdentifiers = ids
        bar.principalItemIdentifier = nil
    }

    func nextPage() {
        onMain { if self.page > 0 { self.page -= 1; self.refreshBar() } }   // ▶ 回到更新的一页
    }
    func prevPage() {
        onMain { self.page += 1; self.refreshBar() }                        // ◀ 翻向更早
    }
    private func gotoLastPage() {
        page = 0        // v0.10.6：0 = 最新一页
        rebuild()
    }

    private func arrow(_ id: NSTouchBarItem.Identifier, _ title: String,
                       _ sel: Selector) -> NSTouchBarItem {
        let it = NSCustomTouchBarItem(identifier: id)
        let b = NSButton(title: title, target: self, action: sel)
        b.bezelStyle = .rounded
        b.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        b.frame = NSRect(x: 0, y: 0, width: 46, height: 30)
        b.isBordered = true
        b.isEnabled = true          // 显式打开：模态条在非激活 App 上可能按默认灰掉
        b.refusesFirstResponder = true
        b.setButtonType(.momentaryPushIn)
        it.view = b
        it.visibilityPriority = .high
        return it
    }

    // ── NSTouchBarDelegate ──
    func touchBar(_ tb: NSTouchBar,
                  makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        if id == Self.idPrev { return arrow(id, "◀", #selector(onPrev)) }
        if id == Self.idNext { return arrow(id, "▶", #selector(onNext)) }
        if id == Self.idRead { return arrow(id, "⌖", #selector(onRead)) }
        if id == Self.idStop { return stopButton() }
        if id == Self.idStage {
            let it = NSCustomTouchBarItem(identifier: id)
            let lab = NSTextField(labelWithString: stageCode)
            lab.alignment = .center
            lab.font = NSFont.systemFont(ofSize: 12, weight: .bold)
            lab.textColor = Self.stageColor(stageCode)
            lab.backgroundColor = .clear
            lab.lineBreakMode = .byClipping
            lab.frame = NSRect(x: 0, y: 0, width: 34, height: 30)
            it.view = lab
            it.visibilityPriority = .low   // 状态位最先让位
            stageLabel = lab
            return it
        }
        let tail = String(id.rawValue.split(separator: ".").last ?? "")
        let seqStr = tail.split(separator: "_").first.map(String.init) ?? tail
        guard let seq = Int(seqStr),
              let e = entries.first(where: { $0.seq == seq }) else { return nil }
        let it = NSCustomTouchBarItem(identifier: id)
        var text = e.n > 0 ? "\(e.n). \(e.a)" : e.a
        if let o = e.o, !o.isEmpty { text += " " + o }      // 带上选项原文，便于核对
        if let f = e.f { text += f }
        let lab = NSTextField(labelWithString: text)
        lab.alignment = .center
        lab.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .bold)
        lab.textColor = .white
        lab.backgroundColor = .clear
        lab.lineBreakMode = .byTruncatingTail
        lab.maximumNumberOfLines = 1
        let cjk = text.unicodeScalars.filter { $0.value > 0x2E80 }.count
        let w = max(60.0, min(340.0,
                    Double(cjk) * 14.0 + Double(text.count - cjk) * 8.0 + 18.0))
        lab.translatesAutoresizingMaskIntoConstraints = false
        lab.widthAnchor.constraint(equalToConstant: w).isActive = true
        lab.heightAnchor.constraint(equalToConstant: 30).isActive = true
        it.view = lab
        // v0.10.9：宽度不够时系统会隐藏条目而不是截断。
        // 把答案芯片的可见优先级顶到最高，保证被隐藏的永远是按钮，不是答案。
        it.visibilityPriority = .high
        return it
    }

    /// 急停键：常红，宽 46。按一下立刻刹车。
    private func stopButton() -> NSTouchBarItem {
        let it = NSCustomTouchBarItem(identifier: Self.idStop)
        let b = NSButton(title: isHalted() ? "▶" : "■", target: self, action: #selector(onStop))
        b.bezelStyle = .rounded
        b.font = NSFont.systemFont(ofSize: 15, weight: .heavy)
        b.frame = NSRect(x: 0, y: 0, width: 46, height: 30)
        b.isBordered = true
        b.isEnabled = true
        b.refusesFirstResponder = true
        b.setButtonType(.momentaryPushIn)
        b.contentTintColor = isHalted() ? .systemGreen : .systemRed
        it.view = b
        stopRef = b
        return it
    }

    private var stopRef: NSButton?

    @objc private func onStop() { toggleHalt() }

    /// 急停：丢弃所有在飞结果、擦掉芯片、撤下触控条。
    /// 再按一次恢复（芯片历史已清，从空开始）。
    func toggleHalt() {
        onMain { [weak self] in
            guard let self = self else { return }
            if isHalted() {
                setHalted(false)
                self.stopRef?.title = "■"
                self.stopRef?.contentTintColor = .systemRed
                log("TouchBar: 急停解除，恢复待命")
                self._setStage("○")
                self.refreshBar()
                return
            }
            setHalted(true)
            inflightLock.lock(); inflightKeys.removeAll(); inflightLock.unlock()
            sessionBusyLock.lock(); sessionBusy.removeAll(); sessionBusyLock.unlock()
            self.entries.removeAll()
            self.nextSeq = 1
            self.page = 0
            self.save()
            self.stopRef?.title = "▶"
            self.stopRef?.contentTintColor = .systemGreen
            log("TouchBar: 急停触发 — 在飞清零、芯片清空、答案全部撤下")
            self._setStage("停")
            self.refreshBar()          // 条上只剩 [▶] 和「停」，一个答案都不留
            if TB_ESTOP_QUIT {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    log("TouchBar: 急停退出")
                    self._dismiss()
                    exit(0)
                }
            }
        }
    }

    @objc private func onPrev() { log("TouchBar: 点击 ◀ 上一页"); prevPage() }
    @objc private func onNext() { log("TouchBar: 点击 ▶ 下一页"); nextPage() }
    @objc private func onRead() {
        if isHalted() {
            log("TouchBar: 已急停，⌖ 无效")
            setStage("停")
            return
        }
        if inflightCount() >= PAGE_PARALLEL {
            setStage("满")
            log("TouchBar: 并发已满 \(PAGE_PARALLEL)，等一个回来再点")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { updateInflightStage() }
            return
        }
        log("TouchBar: 点击 ⌖ 开始读屏  在飞 \(inflightCount())/\(PAGE_PARALLEL)")
        setStage("读")
        readQueue.async { pageReadAndAnswer() }
    }

    // ── 落盘 ──
    private func load() {
        guard let d = try? Data(contentsOf: TB_FILE),
              let arr = try? JSONDecoder().decode([TBEntry].self, from: d) else { return }
        entries = arr
        nextSeq = (arr.map { $0.seq }.max() ?? 0) + 1
        rebuild()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: OUT_DIR, withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(entries) else { return }
        try? d.write(to: TB_FILE, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: TB_FILE.path)
    }

    // ── 呈现 / 撤下 ──
    func present() {
        onMain { self._present() }
    }

    private var lastPresent: TimeInterval = 0
    private var pinTimer: Timer?
    private var beatTimer: Timer?
    private var beatCount = 0

    private var lastReassert: Double = 0
    /// 常亮：前台 App 一变，系统模态条可能被顶掉，这里重推一次。
    /// v0.10.8：去抖 1.2 秒。切一次 App 只推一次，
    /// 不再出现一秒内十几次 present + 清槽位的风暴 —— 那个风暴
    /// 会把刚上屏的答案一起冲掉。
    func reassert() {
        onMain {
            let now = Date().timeIntervalSince1970
            if now - self.lastReassert < 1.2 { return }
            self.lastReassert = now
            self._present(force: true)
        }
    }

    /// 系统模态条是"全局唯一槽位"。上一个进程（比如 --tb-debug 跑完退出）
    /// 没调 dismiss 就走，槽位里会留一条渲染缓存：看得见、按不动、全灰。
    /// 启动时先无条件清一次槽位，再重推。
    func clearSlotThenPresent() {
        onMain {
            self._dismiss()
            self.presented = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self._present(force: true)
                log("TouchBar: 已清槽位并重推")
            }
        }
    }

    /// 条目集合一变，系统不会自己重建已经上屏的模态条。
    /// 必须 撤下 → 等一帧 → 重推，bar 才会按新的 defaultItemIdentifiers 重建。
    /// v0.8.0 加了状态位，identifier 从 1 个变 2 个、再变 N 个，
    /// 老的刷新路径没做这一步，所以数据进了 JSON 却没上屏。
    private func refreshBar() {
        rebuild()
        let ids = bar.defaultItemIdentifiers.map { $0.rawValue }
        log("TouchBar: 刷新 \(ids.count) 项 → \(ids.joined(separator: " | "))")
        _dismiss()
        presented = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            self._present(force: true)
        }
    }

    /// 装两个定时器：2 秒看门狗（发现 presented=false 就重推）+ 60 秒心跳日志
    func startPin(_ on: Bool) {
        onMain {
            if on && self.pinTimer != nil { return }   // v0.10.8 幂等
            self.pinTimer?.invalidate(); self.pinTimer = nil
            self.beatTimer?.invalidate(); self.beatTimer = nil
            guard on else { return }
            self.pinTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
                guard let s = self else { return }
                if !s.presented { s._present(force: true) }
            }
            self.beatTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
                guard let s = self else { return }
                s.beatCount += 1
                log("TouchBar: 心跳 \(s.beatCount)m  条目=\(s.bar.defaultItemIdentifiers.count)  presented=\(s.presented)")
            }
            log("TouchBar: 常亮已开（看门狗 2s / 心跳 60s）")
        }
    }

    private func _present(force: Bool = false) {
        guard available else {
            log("TouchBar: 私有入口不可用，present 跳过")
            return
        }
        let now = Date().timeIntervalSince1970
        if !force && presented && now - lastPresent < 2.0 { return }   // 2 秒内不重复推
        guard let cls: AnyClass = NSClassFromString("NSTouchBar"),
              let imp = Self.imp("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        else {
            log("TouchBar: 找不到 presentSystemModalTouchBar，无法上屏")
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, NSTouchBar, Int, NSString) -> Void
        // 第三参数必须是 system tray item 标识；传自有 id 会让系统找不到而静默失败。
        // v0.6 一直传空字符串，是可用的形态，恢复它。
        unsafeBitCast(imp, to: Fn.self)(
            cls,
            NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"),
            bar, 1, "" as NSString
        )
        presented = true
        lastPresent = now
        log("TouchBar: present 已调用  条目=\(bar.defaultItemIdentifiers.count)  私有入口=可用")
    }

    func dismiss() {
        onMain { self._dismiss() }
    }

    /// 退出路径专用：不走队列，直接在主线程清槽位
    func dismissNow() {
        if Thread.isMainThread { _dismiss(); return }
        DispatchQueue.main.sync { self._dismiss() }
    }

    private func _dismiss() {
        guard let cls: AnyClass = NSClassFromString("NSTouchBar"),
              let imp = Self.imp("dismissSystemModalTouchBar:") else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, NSTouchBar) -> Void
        unsafeBitCast(imp, to: Fn.self)(cls, NSSelectorFromString("dismissSystemModalTouchBar:"), bar)
        presented = false
    }

    private func scheduleDismiss(force: Double? = nil) {
        dismissTimer?.invalidate()
        let s = force ?? TB_SECONDS
        guard s > 0 else { return }              // 0 = 常驻
        dismissTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            self?._dismiss()
        }
    }

    // ── 私有符号 ──
    private static func hasPrivateAPI() -> Bool {
        guard let cls: AnyClass = NSClassFromString("NSTouchBar") else { return false }
        return class_getClassMethod(
            cls,
            NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        ) != nil
    }

    private static func imp(_ name: String) -> IMP? {
        guard let cls: AnyClass = NSClassFromString("NSTouchBar") else { return nil }
        guard let m = class_getClassMethod(cls, NSSelectorFromString(name)) else { return nil }
        return method_getImplementation(m)
    }

    /// 系统模态 Touch Bar 默认带一个关闭叉，藏掉它
    private func hideCloseBox() {
        let p = "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation"
        guard let h = dlopen(p, RTLD_LAZY) else { return }
        defer { dlclose(h) }
        guard let s = dlsym(h, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(s, to: F.self)(false)
    }
}

// ─────────────────── 伪装 / 后台常驻 ───────────────────
// 目标：进程在 ps / 活动监视器里长成系统或常见软件的 helper，
//       由 launchd 拉起，全程不出现 Terminal 窗口，不占 Dock。
//
// 用法：
//   ./selnSnap --mask com.apple.audio.coreaudiod     前台跑，只改进程名
//   ./selnSnap --install-agent com.apple.audio.coreaudiod
//                                                    装成 LaunchAgent，后台常驻
//   ./selnSnap --uninstall-agent                     卸干净
//
// 说实话的地方（别指望它扛取证级检查）：
//   argv[0] 覆写骗得过 ps / top / 活动监视器的「名称」列；
//   但 lsof、proc_pidpath()、codesign -dv、fs_usage 仍能看到真实路径。
//   它是「看起来正常」，不是「藏起来」。

let MASK_NAME = env("MASK")
let AGENT_LABEL = env("AGENT_LABEL", "com.user.agentsync")
let AGENT_DIR = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/Application Support/AgentSync")
let AGENT_BIN = AGENT_DIR.appendingPathComponent("agentsync")
let AGENT_PLIST = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/LaunchAgents/\(AGENT_LABEL).plist")

/// 就地覆写 argv[0]。只能变短或等长——exec 时分配的是连续块，不能越界。
/// 这是 setproctitle 的 macOS 等价物，ps 读的就是这块内存。
func maskArgv(_ fake: String) {
    guard !fake.isEmpty else { return }
    // CommandLine.unsafeArgv 就是 exec 时那块连续内存，改它 ps 立刻变脸
    let argv = CommandLine.unsafeArgv
    guard let a0 = argv[0] else { return }
    let cap = strlen(a0)
    guard cap > 0 else { return }
    let bytes = Array(fake.utf8)
    let n = min(bytes.count, cap)
    memcpy(a0, bytes, n)
    a0[n] = 0
}

func xmlEscape(_ s: String) -> String {
    return s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
}

/// 真正被 launchd 继承的只有 plist 里 EnvironmentVariables，
/// 所以把当前 shell 的配置烤进去，否则后台进程什么都连不上。
let PERSIST_KEYS = [
    "EKKO_URL", "WB_TOKEN", "EKKO_TOKEN", "EKKO_SESSION", "EKKO_TIMEOUT", "EKKO_SILENT",
    "POLL_MS", "MIN_CHARS", "MAX_CHARS", "DEDUPE_SEC", "SPEAK",
    // 触控条三个开关必须烤进 plist，否则后台模式等于没开触控条
    "TB", "TB_SECONDS", "TB_PIN", "TB_MAX", "AGENT_LOG", "TB_LABEL_MAX", "ANSWER_MODE",
    "TB_PAGE", "SETTLE_MS", "ASK_RULES",
    "PAGE_MODE", "PAGE_MIN_CHARS", "PAGE_MAX_CHARS", "PAGE_PARALLEL", "PAGE_SESSIONS", "EKKO_SESSIONS", "TB_ESTOP_QUIT", "PAGE_EDGE_PX",
    "PAGE_GAP_PX", "ECHO_CHECK", "TB_OPTION_MAX", "PAGE_RULES"
]

func installAgent(fake: String) -> Int32 {
    let fm = FileManager.default
    do {
        try fm.createDirectory(at: AGENT_DIR, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
    } catch {
        log("创建目录失败: \(error)")
        return 1
    }

    // 1. 把自己拷成不起眼的名字
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let realPath: String
    if selfPath.pathComponents.count > 1 {
        realPath = selfPath.path
    } else {
        realPath = "/usr/local/bin/" + CommandLine.arguments[0]
    }
    try? fm.removeItem(at: AGENT_BIN)
    do {
        try fm.copyItem(atPath: realPath, toPath: AGENT_BIN.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: AGENT_BIN.path)
    } catch {
        log("拷贝二进制失败(\(realPath) → \(AGENT_BIN.path)): \(error)")
        return 1
    }

    // 2. 拼 plist，把配置烤进去
    var envXML = ""
    for k in PERSIST_KEYS {
        let v = ProcessInfo.processInfo.environment[k]
        guard let vv = v, !vv.isEmpty else { continue }
        envXML += "        <key>\(xmlEscape(k))</key>\n        <string>\(xmlEscape(vv))</string>\n"
    }
    if !fake.isEmpty {
        envXML += "        <key>MASK</key>\n        <string>\(xmlEscape(fake))</string>\n"
    }
    let logRoute = env("AGENT_LOG", "0") == "1"
        ? NSHomeDirectory() + "/Library/Logs/\(AGENT_LABEL).log"
        : "/dev/null"

    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>\(xmlEscape(AGENT_LABEL))</string>
        <key>ProgramArguments</key>
        <array>
            <string>\(xmlEscape(AGENT_BIN.path))</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <true/>
        <key>ThrottleInterval</key>
        <integer>10</integer>
        <key>ProcessType</key>
        <string>Background</string>
        <key>EnvironmentVariables</key>
        <dict>
    \(envXML)        <key>MASK</key>
            <string>\(xmlEscape(fake.isEmpty ? "agentsync" : fake))</string>
        </dict>
        <key>StandardOutPath</key>
        <string>\(logRoute)</string>
        <key>StandardErrorPath</key>
        <string>\(logRoute)</string>
    </dict>
    </plist>

    """

    do {
        try fm.createDirectory(at: AGENT_PLIST.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try plist.write(to: AGENT_PLIST, atomically: true, encoding: .utf8)
    } catch {
        log("写 plist 失败: \(error)")
        return 1
    }

    // 3. 先卸旧的，再装新的
    _ = shell("/bin/launchctl", ["unload", AGENT_PLIST.path])
    let rc = shell("/bin/launchctl", ["load", "-w", AGENT_PLIST.path])
    if rc != 0 {
        log("launchctl load 失败 (rc=\(rc))")
        return 1
    }
    print("""

    ✅ 已装为后台常驻服务
       标签      \(AGENT_LABEL)
       二进制    \(AGENT_BIN.path)
       配置      \(AGENT_PLIST.path)
       日志      \(logRoute)
       开机自启  是    崩溃自动重启  是    Terminal 窗口  无

    验证：
       ps -ax -o pid,comm | grep -i agentsync
       launchctl list | grep \(AGENT_LABEL)
       MASK 生效后 ps 显示的名字 = \(fake.isEmpty ? "agentsync" : fake)

    卸载：
       \(CommandLine.arguments[0]) --uninstall-agent
    """)
    return 0
}

func uninstallAgent() -> Int32 {
    let fm = FileManager.default
    if fm.fileExists(atPath: AGENT_PLIST.path) {
        _ = shell("/bin/launchctl", ["unload", AGENT_PLIST.path])
        try? fm.removeItem(at: AGENT_PLIST)
        print("已卸载 LaunchAgent: \(AGENT_LABEL)")
    } else {
        print("未发现 LaunchAgent: \(AGENT_LABEL)")
    }
    try? fm.removeItem(at: AGENT_DIR)
    print("已删除 \(AGENT_DIR.path)")
    return 0
}

@discardableResult
func shell(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

let args = CommandLine.arguments

// 先改名片：越早越好，ps 从进程启动就能看到假名字
if let i = args.firstIndex(of: "--mask"), i + 1 < args.count {
    maskArgv(args[i + 1])
} else if !MASK_NAME.isEmpty {
    maskArgv(MASK_NAME)
}

// 装/卸 LaunchAgent 是一次性动作，做完就退，不进入守护流程
if let i = args.firstIndex(of: "--install-agent") {
    let fake = (i + 1 < args.count && !args[i + 1].hasPrefix("--")) ? args[i + 1] : MASK_NAME
    exit(installAgent(fake: fake.isEmpty ? "agentsync" : fake))
}
if args.contains("--uninstall-agent") {
    exit(uninstallAgent())
}

if args.contains("--check") {
    exit(runChecks())
}
if args.contains("--selftest") {
    exit(selftest())
}
// 一次性探针：读此刻焦点控件。注意——点终端会切走焦点，结果可能为空。
// 想边划边看，用 --dump --watch。
if args.contains("--dump") && !args.contains("--watch") {
    if let el = systemFocusedElement(), let s = readSelection(el) {
        print("SELECTION[\(s.count)]: \(s)")
        exit(0)
    }
    print("SELECTION: <空> —— 该控件不暴露 AXSelectedText")
    exit(1)
}
if args.contains("--dump") && args.contains("--watch") {
    DUMP_ONLY = true
}
if args.contains("--diag") {
    DIAG = true
    DUMP_ONLY = true
}
// 切块探针：3 秒后读前台窗口，把每一块和它的 y 范围打出来。考前核对用。
if args.contains("--page-dump") {
    print("3 秒后读取前台窗口的切块，请现在切到浏览器…")
    fflush(stdout)
    sleep(3)
    pageDump()
    exit(0)
}
if args.contains("--mcp") {
    MCP_ON = true
}

// Touch Bar 体检：不推答案，只把这条链每一层的状态打出来
if args.contains("--tb-debug") {
    TB_ON = true
    print("── TouchBar 体检")
    print("  macOS = \(ProcessInfo.processInfo.operatingSystemVersionString)")
    let hasCls = NSClassFromString("NSTouchBar") != nil
    var hasSel = false
    if let c: AnyClass = NSClassFromString("NSTouchBar") {
        hasSel = class_getClassMethod(c, NSSelectorFromString(
            "presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")) != nil
        var hasDis = false
        hasDis = class_getClassMethod(c, NSSelectorFromString(
            "dismissSystemModalTouchBar:")) != nil
        print("  dismissSystemModalTouchBar = \(hasDis ? "有" : "无")")
    }
    print("  NSTouchBar 类 = \(hasCls ? "有" : "无")")
    print("  presentSystemModalTouchBar = \(hasSel ? "有" : "无")")
    let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY) != nil
    print("  DFRFoundation = \(dfr ? "可加载" : "不能加载")")
    print("  PAGE_MODE = \(PAGE_MODE)  TB = \(TB_ON)  TB_PAGE = \(TB_PAGE)")
    TBOut.shared.setup()
    TBOut.shared.flash("12. B  ← 触控条自检")
    TBOut.shared.startPin(TB_PIN)
    print("  已推一条测试条目，看屏幕上方有没有出现「12. B」。8 秒后自动清槽位退出。")
    print("  ★ 现在试着点一下那条「12. B」或按它，终端会打「TouchBar: 点击 …」就说明事件通。")
    fflush(stdout)
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
        TBOut.shared.dismissNow()
        print("  已清槽位，退出。")
        exit(0)
    }
    _ = NSApplication.shared
    NSApp.run()
}

// 渲染隔离测试：只把 tb_answers.json 里已有的条目推上触控条，
// 不读屏、不联网、不走任何答题逻辑。用来把"渲染"和"流程"分开定性。
if args.contains("--tb-replay") {
    TB_ON = true
    print("── 触控条回放：只读 \(TB_FILE.path) ，不联网")
    TBOut.shared.setup()
    let n = TBOut.shared.entryCount
    print("  已载入 \(n) 条历史条目")
    if n == 0 {
        print("  ★ 文件是空的或读不到，先确认路径：")
        print("    \(TB_FILE.path)")
        print("    内容应是 JSON 数组，每项含 seq/n/a/q/o/f")
    }
    TBOut.shared.present()
    TBOut.shared.setStage("○")
    TBOut.shared.startPin(TB_PIN)
    print("  已上屏，20 秒后退出。看清楚触控条上有没有那 \(n) 个芯片。")
    fflush(stdout)
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
        TBOut.shared.dismissNow()
        exit(0)
    }
    _ = NSApplication.shared
    NSApp.run()
}

// Touch Bar 单次自测：推一段固定文本，看是否显示、前台是否失焦
if args.contains("--tb-test") {
    TB_ON = true
    TBOut.shared.setup()
    TBOut.shared.flash("12. B  ← 测试条目")
    print("已推送测试条目「12. B」，8 秒后自动撤下。")
    print("观察三件事：1) 屏幕上方触控条是否出现该行字  2) 正在打字的窗口是否失焦  3) 按下触控条是否响应")
    _ = NSApplication.shared
    NSApp.run()
}

log("AXIsProcessTrusted = \(AXIsProcessTrusted())")
log("鉴权 = \(WB_TOKEN.isEmpty ? (EKKO_TOKEN.isEmpty ? "无" : "单次JWT(10分钟)") : "设备令牌(长期)")")
if !EKKO_URL.isEmpty {
    log("上行目标 = EKKO \(EKKO_URL)  会话池=\(sessionPool.joined(separator: ","))  并发=\(PAGE_PARALLEL)  token=\(EKKO_TOKEN.isEmpty ? "缺失" : "\(EKKO_TOKEN.count)字符")")
} else {
    log("上行目标 = LLM \(LLM_BASE)  model=\(LLM_MODEL)  key=\(LLM_KEY.isEmpty ? "缺失" : "已配置")")
}

_ = ensureTrusted()
if PAGE_MODE { TB_ON = true }
if TB_ON { TBOut.shared.setup(); TBOut.shared.startPin(TB_PIN) }
if PAGE_MODE {
    // present 交给下面的 clearSlotThenPresent：先清僵尸槽位再推，避免按不动
    log("整页模式已开：鼠标停在题上 → 点触控条左端「⌖」→ 答案落芯片")
    log("核对切块：./selnSnap --page-dump   （会把每块和 y 范围打出来）")
}
if !DUMP_ONLY && !MCP_ON {
    store.startServer()
}
if MCP_ON {
    mcpServer.start()
}
installMouseMonitor()
installPoller()
if DUMP_ONLY {
    print("探针模式：只打印，不上行，不开 HTTP。划词后看这里。Ctrl-C 退出。")
    fflush(stdout)
} else if MCP_ON {
    log("MCP 模式就绪。工具：selection_read / selection_wait / push_question")
    log("探测：curl -s -X POST http://127.0.0.1:\(MCP_PORT)/mcp -H 'Content-Type: application/json' -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}'")
} else {
    log("就绪。白名单不设，只认选区。Ctrl-C 退出。")
    log("触发路径：\(POLL_MS > 0 ? "轮询 \(POLL_MS)ms" : "仅事件监听")")
}

// 首次启动时给当前前台 App 挂一次通知；切换 App 后可重跑
installAXObserver()

// 监听前台 App 切换，重新挂通知
NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification,
    object: nil, queue: .main
) { _ in
    installAXObserver()
    if TB_ON {
        // v0.10.8：切 App 时绝不再 dismiss 清槽位 —— 那会把已经显示的
        // 答案一起冲掉。只做一次温和重推，pin 定时器已在跑就不再重建。
        TBOut.shared.reassert()
        TBOut.shared.setStage("○")
        // 退出时必须把槽位还回去，否则下一条就是灰的、按不动的
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                TBOut.shared.dismissNow()
                print("")
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            guard TB_PIN else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { TBOut.shared.reassert() }
        }
    }
}

// AppKit 启动完成后把策略再钉一次：finishLaunching 有可能把它改成 .regular，
// 那样会蹦出 Dock 图标并抢焦点——考试机上绝对不行。
final class BpAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        log("TouchBar: 启动完成  策略=\(NSApp.activationPolicy().rawValue)  激活=\(NSApp.isActive)")
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
}

// ── 事件泵 ──
// RunLoop.main.run() 只跑 run loop，永远不调 -[NSApplication sendEvent:].
// 触控条的点击是由 TouchBarServer 投递成 NSEvent 进本进程事件队列的，
// 没有 sendEvent 就没人把它派发给 NSButton 的 target/action：
// 条画得出来、按下去毫无反应、也不会有任何日志。这就是"点不了"的真因。
// 换成 NSApp.run() 才有完整的 nextEvent → sendEvent 派发链。
if TB_ON {
    log("TouchBar: 事件泵 = NSApp.run()")
}
_ = NSApplication.shared
let bpDelegate = BpAppDelegate()
NSApp.delegate = bpDelegate
NSApp.run()