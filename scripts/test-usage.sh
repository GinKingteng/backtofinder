#!/bin/bash
# 回到访达 · 使用统计自测（只编译到临时目录，不构建/发布 App，不连真实服务端，不写真实数据目录）
# 用法：bash scripts/test-usage.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/btf-usage-test.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "${SERVER_PID}" ]; then kill "${SERVER_PID}" 2>/dev/null || true; fi
  rm -rf "${TMP}"
}
trap cleanup EXIT

echo "== [1/3] 语法/类型检查（main.swift + usage.swift，arm64 macOS 12）"
/usr/bin/swiftc -typecheck -target arm64-apple-macos12.0 -framework AppKit -framework Foundation \
  src/main.swift src/usage.swift
echo "typecheck OK"

echo "== [2/3] 现有 --self-test（临时 BTF_DATA_DIR 隔离；统计用无效端点，避免联网）"
/usr/bin/swiftc -Onone -target arm64-apple-macos12.0 -framework AppKit -framework Foundation \
  src/main.swift src/usage.swift -o "${TMP}/btf-app"
mkdir -p "${TMP}/app-data"
OUT="$(BTF_DATA_DIR="${TMP}/app-data" BTF_USAGE_ENDPOINT="http://127.0.0.1:9/unused/usage.php" "${TMP}/btf-app" --self-test)"
echo "${OUT}"
echo "${OUT}" | grep -q "BTF SELF TEST OK"

echo "== [3/3] 使用统计单测（本地 mock 服务端 + 临时目录 + 独立 UserDefaults suite）"
/usr/bin/swiftc -Onone -target arm64-apple-macos12.0 -framework Foundation \
  src/usage.swift tests/usage_test.swift -o "${TMP}/btf-usage-tests"
BTF_MOCK_SCRIPT="${ROOT}/tests/mock_usage_server.py" "${TMP}/btf-usage-tests"
