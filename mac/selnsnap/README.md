# selnSnap

macOS 划词即读 → 云端答题。不模拟按键、不切焦点、不置顶窗口。

## 构建

**不需要本地编译**。推代码到 `selnsnap` 分支，GitHub 的 macOS runner 自动构建。

1. 打开 https://github.com/Beauxu/ekkohand/actions/workflows/build-selnsnap.yml
2. 点最新一次 run → 页面底部 Artifacts → 下载 `selnSnap-macOS.zip`

产物是 arm64 + x86_64 通用二进制，最低 macOS 11。

下载后解压，如果 macOS 报「无法验证开发者」：

```bash
xattr -d com.apple.quarantine ./selnSnap
```

本地编译（可选，需要 Xcode Command Line Tools）：

```bash
xcode-select --install
./build.sh
```

## 授权

系统设置 → 隐私与安全性 → 辅助功能 → 勾选运行它的终端（Terminal / iTerm）。
**授权后必须重启终端**，否则 AX 调用全部返回 kAXErrorAPIDisabled。

## 探针（开考前必做）

```bash
./selnSnap --dump --watch
```

终端会等你划词，每次读到新选区打印一次，不上行、不开端口。

- 打印 `[poll] 取到 42 字: …` → 取词可用
- 一直没有任何输出 → 该控件不暴露 AXSelectedText

一次性版 `./selnSnap --dump` 读的是「此刻焦点控件」，
你一旦点终端焦点就跑了，基本读不到东西——别用它下判断。

**事件层已知问题**：部分 macOS（15/26）与 Chrome 组合下，
`NSEvent.addGlobalMonitorForEvents` 返回了 token 但从不派发鼠标事件，
而 AX 属性读取完全正常。因此轮询是默认主路（`POLL_MS=250`），
事件监听只作加速，不承担正确性。要纯事件模式显式 `POLL_MS=0`。

若轮询也为空，依次尝试：

1. Chrome 加 `--force-renderer-accessibility` 重启
2. 换 Safari 打开同一页面（WebKit 的 AX 暴露最完整）
3. 页面在 iframe 里 → 焦点可能落在子 frame，`--diag` 看 role

## 接 Ekko 会话（替代直连模型）

设 `EKKO_URL` 后，划选的题会直接投进你的 Ekko 会话里答题，不再走 `LLM_BASE`。

```bash
EKKO_URL="https://你的域名/ai" \
EKKO_TOKEN="$(cat ~/selnSnap/ekko.token)" \
EKKO_SESSION="你的会话id" \
EKKO_SILENT=1 \
./selnSnap
```

- `EKKO_URL`：Web UI 根地址，不带尾斜杠也行
- `EKKO_TOKEN`：登录 Web UI 后，DevTools → Application → Local Storage → `hermes_api_key`
- `EKKO_SESSION`：目标会话 id，在会话 URL 里能看到
- `EKKO_SILENT=1`：只投递，答案只在会话里看，不落 `answers.jsonl`
- `EKKO_TIMEOUT`：默认 180 秒

底层就是 `POST {EKKO_URL}/api/studio/chat-run/runs`
body `{"session_id": "...", "input": "题干"}`，同步返回 `{ok,status,output}`。

## MCP 模式（给 agent 用）

`./selnSnap --mcp` 起一个 MCP server，把「读选区」暴露成工具。
agent 自己来拉题，而不是你写脚本往会话里推文本。

| 工具 | 作用 |
|---|---|
| `selection_read` | 立刻返回当前选区 |
| `selection_wait` | 阻塞等待下一次新划词（默认 25s，长轮询） |
| `push_question` | 把文本投进 Ekko 会话并取回答案（需 `EKKO_URL`/`EKKO_TOKEN`） |

```bash
MCP_PORT=8766 MCP_KEY=你的口令 ./selnSnap --mcp
```

- 端点：`POST http://127.0.0.1:8766/mcp`（JSON-RPC 2.0，streamable-http 风格）
- 鉴权：`MCP_KEY` 为空则不校验；非空则要求 `x-mcp-key: <key>` 或 `Bearer <key>`
- 健康检查：`GET /health`

自测：

```bash
curl -s -X POST http://127.0.0.1:8766/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'

curl -s -X POST http://127.0.0.1:8766/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"selection_wait","arguments":{"timeout_s":30}}}'
```

MCP 模式下划词**不会自动上行**，只入队等 agent 拉取。

## 运行

```bash
export LLM_KEY=sk-...
export LLM_BASE=https://api.openai.com/v1      # 可选
export LLM_MODEL=gpt-4o-mini                    # 可选
export MIN_CHARS=8                              # 短于此不上行
export DEDUPE_SEC=20                            # 同题去重窗口
export SPEAK=0                                  # 1 = 用 say 念出来
export PORT=8765                                # 本地 HTTP
./selnSnap
```

## 答案出口

| 出口 | 用法 |
|---|---|
| HTTP | `curl http://127.0.0.1:8765/latest` |
| 文件 | `~/selnSnap/answers.jsonl`（每行含原题与答案） |
| 语音 | `SPEAK=1`，走 `/usr/bin/say`，默认输出设备设为骨传导 |

## 自检

```bash
./selnSnap --selftest
```

验归一与去重。不访问网络。

## 已知边界

- 页面 `user-select: none` 时选区为空，整条链失效（先验这个）。
- Chrome 对只读正文的 AX 暴露不稳定，依赖版本与无障碍开关。
- Electron / CEF 写的考试客户端行为不确定，用 `--dump` 实测。
- 辅助功能授权会在系统设置留下条目。

## 状态

源码未经编译验证（开发环境为 Linux，无 swiftc）。首次在 macOS 上编译若有报错，属预期，按报错修 API 签名。
