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
import ApplicationServices
import Network
import Foundation

// ─────────────────────────── 配置 ───────────────────────────
func env(_ k: String, _ d: String = "") -> String {
    return ProcessInfo.processInfo.environment[k] ?? d
}

let LLM_BASE = env("LLM_BASE", "https://api.openai.com/v1")
let LLM_KEY = env("LLM_KEY")
let LLM_MODEL = env("LLM_MODEL", "gpt-4o-mini")

// Ekko 会话投递（优先于 LLM_BASE）
let EKKO_URL = env("EKKO_URL")                    // 例 https://host/ai 或 http://192.168.1.9:8080
let EKKO_TOKEN = env("EKKO_TOKEN")                // 浏览器 localStorage.hermes_api_key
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
let stateLock = NSLock()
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
func askEkko(_ q: String) -> String {
    guard let url = URL(string: EKKO_URL.hasSuffix("/") ? EKKO_URL + "api/studio/chat-run/runs"
                                                       : EKKO_URL + "/api/studio/chat-run/runs") else {
        return "EKKO_URL 不合法"
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = Double(EKKO_TIMEOUT)
    req.setValue("Bearer " + EKKO_TOKEN, forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = ["session_id": EKKO_SESSION, "input": q]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

    let sem = DispatchSemaphore(value: 0)
    var result = ""
    let task = URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if let err = err { log("ekko: \(err.localizedDescription)"); return }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let data = data, let s = String(data: data, encoding: .utf8) else { return }
        if code != 200 {
            log("ekko HTTP \(code): \(s.prefix(160))")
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
    }
    task.resume()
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

let store = AnswerStore()

// ─────────────────────────── 主管线 ───────────────────────────
func pipeline(source: String) {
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
    let mask: NSEvent.EventTypeMask = [.leftMouseUp]
    let token = NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in
        workQueue.asyncAfter(deadline: .now() + 0.06) {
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

let args = CommandLine.arguments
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

log("AXIsProcessTrusted = \(AXIsProcessTrusted())")
if !EKKO_URL.isEmpty {
    log("上行目标 = EKKO \(EKKO_URL)  会话=\(EKKO_SESSION)  token=\(EKKO_TOKEN.isEmpty ? "缺失" : "\(EKKO_TOKEN.count)字符")")
} else {
    log("上行目标 = LLM \(LLM_BASE)  model=\(LLM_MODEL)  key=\(LLM_KEY.isEmpty ? "缺失" : "已配置")")
}

_ = ensureTrusted()
if !DUMP_ONLY {
    store.startServer()
}
installMouseMonitor()
installPoller()
if DUMP_ONLY {
    print("探针模式：只打印，不上行，不开 HTTP。划词后看这里。Ctrl-C 退出。")
    fflush(stdout)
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
}

RunLoop.main.run()