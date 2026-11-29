#!/usr/bin/env bash
# 端到端冒烟测试：在 Mac 上验证「网关 HTTP 接口 + Bridge」是否满足 App 的契约。
# 用法：./Scripts/smoke-test.sh [host] [port] [token]
#   host 默认 100.69.121.57（Tailscale 地址），port 默认 18789
#   token 缺省时从 ~/.openclaw/openclaw.json 读取 gateway.auth.token

set -uo pipefail

HOST="${1:-100.69.121.57}"
PORT="${2:-18789}"
TOKEN="${3:-$(python3 - <<'PY' 2>/dev/null
import json,os
p=os.path.expanduser('~/.openclaw/openclaw.json')
try:
    print(json.load(open(p))['gateway']['auth'].get('token',''))
except Exception:
    print('')
PY
)}"
BRIDGE="${BRIDGE_URL:-http://$HOST:18790}"
BASE="http://$HOST:$PORT"
pass=0; fail=0

check() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "✅ $name ($actual)"; pass=$((pass+1))
  else
    echo "❌ $name: 期望 $expected，实际 $actual"; fail=$((fail+1))
  fi
}

echo "== 目标网关：$BASE =="
code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 "$BASE/health")
check "GET /health" 200 "$code"

code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 "$BASE/v1/models")
check "GET /v1/models 无令牌应 401" 401 "$code"

code=$(curl -s -o /dev/null -w "%{http_code}" -m 8 -H "Authorization: Bearer $TOKEN" "$BASE/v1/models")
check "GET /v1/models 带令牌" 200 "$code"

if [ -z "$TOKEN" ]; then
  echo "⚠️  未取到网关令牌，跳过聊天用例"
else
  body=$(curl -sN -m 90 "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"model":"openclaw/coordinator","user":"conv:smoke-script","stream":true,"messages":[{"role":"user","content":"只回复两个字：收到"}]}')
  if echo "$body" | grep -q 'data: \[DONE\]'; then
    echo "✅ POST /v1/chat/completions 流式返回 [DONE]"; pass=$((pass+1))
  else
    echo "❌ 聊天流未正常结束：$(echo "$body" | head -c 200)"; fail=$((fail+1))
  fi
  if echo "$body" | grep -q '"content"'; then
    echo "✅ 收到增量 content"; pass=$((pass+1))
  else
    echo "❌ 未收到 content 增量"; fail=$((fail+1))
  fi
fi

echo "== Bridge：$BRIDGE =="
code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 "$BRIDGE/health")
if [ "$code" = "200" ]; then
  echo "✅ GET /health"; pass=$((pass+1))
  echo "   $(curl -s -m 5 "$BRIDGE/health")"
else
  echo "⚠️  Bridge 未运行（$code），跳过 Bridge 用例"
fi

code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 -X POST "$BRIDGE/files")
check "POST /files 无鉴权应 401" 401 "$code"

echo
echo "结果：通过 ${pass}，失败 ${fail}"
[ "$fail" -eq 0 ]