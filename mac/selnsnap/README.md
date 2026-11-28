# selnSnap

macOS 划词即读 → 云端答题。不模拟按键、不切焦点、不置顶窗口。

## 构建

```bash
xcode-select --install      # 仅首次
./build.sh
```

## 授权

系统设置 → 隐私与安全性 → 辅助功能 → 勾选运行它的终端（Terminal / iTerm）。
**授权后必须重启终端**，否则 AX 调用全部返回 kAXErrorAPIDisabled。

## 探针（开考前必做）

```bash
./selnSnap --dump
```

- 打印 `SELECTION[n]: …` → 取词可用
- 打印 `SELECTION: <空>` → 该控件不暴露 AXSelectedText，这条路死

若为空，依次尝试：

1. Chrome 加 `--force-renderer-accessibility` 重启
2. 换 Safari 打开同一页面（WebKit 的 AX 暴露最完整）
3. `POLL_MS=150 ./selnSnap` 开轮询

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
