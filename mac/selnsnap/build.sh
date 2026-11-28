#!/usr/bin/env bash
# 构建 selnSnap（需要 Xcode Command Line Tools：xcode-select --install）
set -euo pipefail
cd "$(dirname "$0")"
if ! command -v swiftc >/dev/null 2>&1; then
  echo "错误：找不到 swiftc。先执行 xcode-select --install" >&2
  exit 1
fi
swiftc -O -o selnSnap selnSnap.swift
echo "构建完成：$(pwd)/selnSnap"
echo "运行前先授权：系统设置 → 隐私与安全性 → 辅助功能 → 勾选你的终端"
