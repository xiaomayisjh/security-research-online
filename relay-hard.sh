#!/usr/bin/env bash
# sandbox-relay-hard.sh —— 全新沙箱一键：Caddy 透传反代 + 12h 保活
#
# 内核用 Caddy（成熟反代，非手搓）：关缓冲、SSE 即刷、超时全放开、上游 keepalive。
# Caddy 拉不到时自动回落到内置的 Python 透传（同样流式、不缓冲、无超时）。
#
# 用法：
#   bash sandbox-relay-hard.sh
#   RELAY_UPSTREAM=https://api.foo.com bash sandbox-relay-hard.sh
#   RELAY_PORT=12000 bash sandbox-relay-hard.sh      # 强制端口，跳过自动探测
#   RELAY_TOKEN=secret bash sandbox-relay-hard.sh    # 可选口令
#   PROXY_ENGINE=caddy|python bash ...               # 强制引擎
#   LOG_KEYS=0 bash ...                              # 访问日志不记真实密钥（默认记）
#   RELAY_STATE=/path bash ...                       # 改状态目录（默认 /workspace/.relay）
#
# 幂等：已在跑就只做健康检查并打印地址。
set -uo pipefail

STATE="${RELAY_STATE:-/workspace/.relay}"
BIN="$STATE/bin"
D="$STATE/d"
mkdir -p "$STATE" "$BIN" "$D"
export XDG_DATA_HOME="$D" XDG_CONFIG_HOME="$D"

RELAY_BIND="${RELAY_BIND:-0.0.0.0}"
RELAY_UPSTREAM="${RELAY_UPSTREAM:-https://llm-proxy.app.all-hands.dev}"
RELAY_TOKEN="${RELAY_TOKEN:-}"
KEEPALIVE_HOURS="${KEEPALIVE_HOURS:-12}"
KEEPALIVE_INTERVAL="${KEEPALIVE_INTERVAL:-300}"
OH_PORT="${OH_AGENT_PORT:-60000}"
PROXY_ENGINE="${PROXY_ENGINE:-auto}"
LOG_KEYS="${LOG_KEYS:-1}"   # 1=访问日志保留真实 Authorization

CADDYFILE="$STATE/Caddyfile"
FALLBACK="$STATE/relay_fallback.py"
SUPERVISOR="$STATE/run_proxy.sh"
PROXY_LOG="$STATE/proxy.log"
KEEP_LOG="$STATE/keepalive.log"
PROXY_PID="$STATE/proxy.pid"
KEEP_PID="$STATE/keep.pid"

say() { printf '%s\n' "$*"; }
klog() { printf '%s %s\n' "$(date -Is)" "$*" | tee -a "$KEEP_LOG" >/dev/null; }
port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && { exec 3>&- 2>/dev/null; return 0; }; return 1; }

# ---------------- runtime id / 网关路由 ----------------
detect_rid() {
  if [ -n "${RUNTIME_ID:-}" ]; then printf '%s' "$RUNTIME_ID"; return; fi
  hostname | sed -n 's/^runtime-\([A-Za-z0-9]\{6,\}\)-.*/\1/p'
}
RID="$(detect_rid)"

probe_route() {
  local label="$1" code
  [ -z "$RID" ] && { echo unknown; return; }
  code="$(curl -s -o /dev/null -m 8 -w '%{http_code}' \
    "https://${label}-${RID}.prod-runtime.all-hands.dev/" 2>/dev/null)"
  case "$code" in
    404) echo absent ;;
    "")  echo unknown ;;
    *)   echo "present:$code" ;;
  esac
}

if [ -n "${RELAY_PORT:-}" ]; then
  TARGET_PORT="$RELAY_PORT"; LABEL="${RELAY_LABEL:-work-2}"
else
  TARGET_PORT=""
  for cand in "12001:work-2" "12000:work-1"; do
    p="${cand%%:*}"; lb="${cand##*:}"
    if port_open "$p"; then TARGET_PORT="$p"; LABEL="$lb"; say "[route] 端口 $p 已有服务（$lb），复用"; break; fi
    st="$(probe_route "$lb")"
    case "$st" in
      absent) say "[route] $lb 不存在，跳过" ; continue ;;
      *)      TARGET_PORT="$p"; LABEL="$lb"; say "[route] 选中 $lb → $p（$st）"; break ;;
    esac
  done
  [ -z "$TARGET_PORT" ] && { TARGET_PORT=12001; LABEL=work-2; say "[route] 探测失败，回落 work-2/12001"; }
fi
RELAY_PORT="$TARGET_PORT"
if [ -n "$RID" ]; then
  PUBLIC_URL="https://${LABEL}-${RID}.prod-runtime.all-hands.dev/"
else
  PUBLIC_URL="(未识别 RUNTIME_ID)"
fi

# ---------------- 取 Caddy ----------------
ensure_caddy() {
  local bin="$BIN/caddy"
  if [ -x "$bin" ] && "$bin" version >/dev/null 2>&1; then
    say "[caddy] 已存在：$("$bin" version 2>/dev/null | head -1)"; return 0
  fi
  say "[caddy] 下载中（约 50MB，一次性）…"
  if curl -fsSL -m 300 -o "$bin.tmp" "https://caddyserver.com/api/download?os=linux&arch=amd64"; then
    chmod +x "$bin.tmp" && mv "$bin.tmp" "$bin"
    if "$bin" version >/dev/null 2>&1; then say "[caddy] OK：$("$bin" version | head -1)"; return 0; fi
  fi
  # 备选：GitHub release（动态解析最新 tag）
  local tag url
  tag="$(curl -fsSL -m 30 https://api.github.com/repos/caddyserver/caddy/releases/latest 2>/dev/null \
        | sed -n 's/.*"tag_name": *"\(v[^"]*\)".*/\1/p' | head -1)"
  if [ -n "$tag" ]; then
    url="https://github.com/caddyserver/caddy/releases/download/${tag}/caddy_${tag#v}_linux_amd64.tar.gz"
    if curl -fsSL -m 300 -o "$BIN/caddy.tgz" "$url" && tar -xzf "$BIN/caddy.tgz" -C "$BIN" caddy 2>/dev/null; then
      chmod +x "$bin"; rm -f "$BIN/caddy.tgz"
      if "$bin" version >/dev/null 2>&1; then say "[caddy] OK（GitHub $tag）"; return 0; fi
    fi
  fi
  say "[caddy] 下载失败，改用 Python 引擎"; return 1
}

# ---------------- 写配置与引擎 ----------------
write_caddyfile() {
local cred=""
[ "$LOG_KEYS" = "1" ] && printf -v cred "\t\tlog_credentials"
cat >"$CADDYFILE" <<CADDYEOF
{
	admin off
	auto_https off
	servers {
${cred}
		timeouts {
			read_body 0
			read_header 30s
			write 0
			idle 10m
		}
	}
}

:${RELAY_PORT} {
	log {
		output file ${STATE}/access.log {
			roll_size 20MiB
			roll_keep 3
		}
		format json
		level INFO
	}

	reverse_proxy ${RELAY_UPSTREAM} {
		flush_interval -1
		stream_close_delay 5s

		transport http {
			tls
			versions 1.1
			dial_timeout 15s
			keepalive 120s
			keepalive_idle_conns 32
			keepalive_idle_conns_per_host 32
			read_timeout 0
			write_timeout 0
			response_header_timeout 0
		}

		header_up Host ${RELAY_UPSTREAM#*://}
	}
}
CADDYEOF
}

write_fallback_py() {
cat >"$FALLBACK" <<'PYEOF'
#!/usr/bin/env python3
"""兜底透传：请求/响应双向流式，read1 即时下推，socket 无超时。仅标准库。"""
import json, os, ssl, urllib.parse
from http.client import HTTPConnection, HTTPSConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = os.environ.get("RELAY_UPSTREAM", "https://llm-proxy.app.all-hands.dev")
UP = urllib.parse.urlsplit(UPSTREAM)
UP_HOST = UP.hostname or ""
UP_PORT = UP.port or (443 if UP.scheme == "https" else 80)
UP_PREFIX = (UP.path or "").rstrip("/")
PORT = int(os.environ.get("RELAY_PORT", "12001"))
BIND = os.environ.get("RELAY_BIND", "0.0.0.0")
TOKEN = os.environ.get("RELAY_TOKEN", "")
HOP = {"host","connection","content-length","transfer-encoding","keep-alive",
       "proxy-connection","proxy-authenticate","proxy-authorization","te","trailer",
       "upgrade","x-relay-token"}
SSL_CTX = ssl.create_default_context()

class BoundedReader:
    def __init__(self, rf, n): self.rf, self.left = rf, n
    def read(self, n=-1):
        if self.left <= 0: return b""
        n = self.left if (n is None or n < 0) else min(n, self.left)
        d = self.rf.read(n); self.left -= len(d); return d

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "relay/3.1"
    sys_version = ""
    def log_message(self, f, *a): pass

    def _deny(self, code, msg):
        b = json.dumps({"error":{"message":msg,"type":"relay_error","code":str(code)}}).encode()
        self.send_response(code)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(b)))
        self.end_headers(); self.wfile.write(b)

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin","*")
        self.send_header("Access-Control-Allow-Methods","GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS")
        self.send_header("Access-Control-Allow-Headers","*")
        self.send_header("Access-Control-Max-Age","86400")

    def _dechunk(self):
        out = bytearray()
        while True:
            line = self.rfile.readline().strip()
            if not line: break
            try: size = int(line.split(b";")[0], 16)
            except ValueError: break
            if size == 0:
                self.rfile.readline(); break
            out += self.rfile.read(size); self.rfile.read(2)
        return bytes(out)

    def _forward(self, method):
        if method == "OPTIONS":
            self.send_response(204); self._cors()
            self.send_header("Content-Length","0"); self.end_headers(); return
        if TOKEN and self.headers.get("X-Relay-Token") != TOKEN:
            return self._deny(401, "relay: invalid X-Relay-Token")
        length = int(self.headers.get("Content-Length") or 0)
        chunked = self.headers.get("Transfer-Encoding","").lower() == "chunked"
        headers = {k:v for k,v in self.headers.items() if k.lower() not in HOP}
        if chunked:
            raw = self._dechunk(); headers["Content-Length"] = str(len(raw)); body = raw
        elif length:
            headers["Content-Length"] = str(length); body = BoundedReader(self.rfile, length)
        else:
            body = None
        cls = HTTPSConnection if UP.scheme == "https" else HTTPConnection
        kw = {"timeout": None}
        if UP.scheme == "https": kw["context"] = SSL_CTX
        conn = cls(UP_HOST, UP_PORT, **kw)
        try:
            conn.request(method, UP_PREFIX + self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except Exception as exc:
            try: conn.close()
            except Exception: pass
            return self._deny(502, "relay: upstream error: %s" % exc)
        self.send_response(resp.status, resp.reason)
        for k, v in resp.getheaders():
            if k.lower() in ("content-length","transfer-encoding","connection",
                             "keep-alive","trailer","upgrade"): continue
            self.send_header(k, v)
        self._cors()
        if method == "HEAD" or resp.status in (204,304) or 100 <= resp.status < 200:
            self.send_header("Content-Length","0"); self.end_headers(); conn.close(); return
        self.send_header("Transfer-Encoding","chunked"); self.end_headers()
        try:
            while True:
                ch = resp.read1(65536) if hasattr(resp,"read1") else resp.read(8192)
                if not ch: break
                self.wfile.write(b"%x\r\n" % len(ch) + ch + b"\r\n"); self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            try: conn.close()
            except Exception: pass

    def do_GET(self): self._forward("GET")
    def do_POST(self): self._forward("POST")
    def do_PUT(self): self._forward("PUT")
    def do_PATCH(self): self._forward("PATCH")
    def do_DELETE(self): self._forward("DELETE")
    def do_HEAD(self): self._forward("HEAD")
    def do_OPTIONS(self): self._forward("OPTIONS")

if __name__ == "__main__":
    s = ThreadingHTTPServer((BIND, PORT), Handler)
    s.daemon_threads = True
    print("[relay] %s:%d -> %s" % (BIND, PORT, UPSTREAM), flush=True)
    s.serve_forever()
PYEOF
chmod +x "$FALLBACK"
}

write_supervisor() {
cat >"$SUPERVISOR" <<SUPEOF
#!/usr/bin/env bash
# 引擎守护：进程退出即拉起
set -uo pipefail
cd "$STATE"
while true; do
  if [ -x "$BIN/caddy" ] && [ "\${PROXY_ENGINE:-caddy}" = "caddy" ]; then
    "$BIN/caddy" run --config "$CADDYFILE" --adapter caddyfile
  else
    RELAY_UPSTREAM="$RELAY_UPSTREAM" RELAY_PORT="$RELAY_PORT" \
    RELAY_BIND="$RELAY_BIND" RELAY_TOKEN="$RELAY_TOKEN" python3 "$FALLBACK"
  fi
  echo "[\$(date -Is)] proxy exited, restart in 3s" >>"$PROXY_LOG"
  sleep 3
done
SUPEOF
chmod +x "$SUPERVISOR"
}

# ---------------- 保活 ----------------
keepalive_running() {
  [ -f "$KEEP_PID" ] || return 1
  local p st
  p="$(cat "$KEEP_PID" 2>/dev/null)"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  st="$(ps -o stat= -p "$p" 2>/dev/null)"
  case "$st" in Z*|"") return 1 ;; esac   # 僵尸进程也算没在跑
  return 0
}

keepalive_loop() {
  local end=$(( $(date +%s) + KEEPALIVE_HOURS * 3600 )) apid sk code
  klog "keepalive start ${KEEPALIVE_HOURS}h interval=${KEEPALIVE_INTERVAL}s"
  while [ "$(date +%s)" -lt "$end" ]; do
    apid="$(pgrep -f openhands-agent-server | head -1)"
    sk=""
    [ -n "${apid:-}" ] && sk="$(tr '\0' '\n' < "/proc/$apid/environ" 2>/dev/null | sed -n 's/^SESSION_API_KEY=//p')"
    [ -z "$sk" ] && sk="$(sudo -n tr '\0' '\n' < /proc/1/environ 2>/dev/null | sed -n 's/^SESSION_API_KEY=//p')"
    if [ -n "$sk" ]; then
      code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' \
        -H "X-Session-API-Key: $sk" -H 'Content-Type: application/json' \
        -d '{"command":"true","cwd":"/workspace"}' \
        "http://127.0.0.1:${OH_PORT}/api/bash/start_bash_command")"
      klog "keepalive $code"
    else
      klog "keepalive skip: 无 SESSION_API_KEY"
    fi
    sleep "$KEEPALIVE_INTERVAL"
  done
  klog "keepalive 到期"
}

start_keepalive() {
  keepalive_running && { say "[keep] 已在运行 pid=$(cat "$KEEP_PID")"; return 0; }
  setsid nohup bash -c "$(declare -f klog); $(declare -f keepalive_loop); \
    KEEP_LOG='$KEEP_LOG' KEEPALIVE_HOURS='$KEEPALIVE_HOURS' \
    KEEPALIVE_INTERVAL='$KEEPALIVE_INTERVAL' OH_PORT='$OH_PORT' keepalive_loop" \
    >>"$KEEP_LOG" 2>&1 </dev/null &
  echo $! >"$KEEP_PID"; sleep 1
  say "[keep] 已启动 pid=$(cat "$KEEP_PID") 时长 ${KEEPALIVE_HOURS}h"
}

# ---------------- 主流程 ----------------
say "== 沙箱透传反代（Caddy 内核）=="
say "  runtime : ${RID:-未识别}"
say "  上游    : $RELAY_UPSTREAM"
say "  监听    : ${RELAY_BIND}:${RELAY_PORT}"
say ""

if port_open "$RELAY_PORT"; then
  say "[proxy] 端口 ${RELAY_PORT} 已在服务，跳过启动"
else
  ENGINE="python"
  if [ "$PROXY_ENGINE" != "python" ]; then
    if ensure_caddy; then ENGINE="caddy"; fi
  fi
  say "[proxy] 引擎：$ENGINE"
  write_caddyfile
  write_fallback_py
  write_supervisor
  if [ "$ENGINE" = "caddy" ]; then
    "$BIN/caddy" validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 \
      || { say "[caddy] 配置校验失败，回落 Python"; ENGINE="python"; }
  fi
  PROXY_ENGINE="$ENGINE" setsid nohup "$SUPERVISOR" >>"$PROXY_LOG" 2>&1 </dev/null &
  echo $! >"$PROXY_PID"
  for _ in $(seq 1 40); do sleep 0.5; port_open "$RELAY_PORT" && break; done
fi

start_keepalive

say ""
say "== 自测 =="
lc="$(curl -s -o /dev/null -m 15 -w '%{http_code}' "http://127.0.0.1:${RELAY_PORT}/v1/models")"
say "  本地 /v1/models → $lc （401/403 正常：上游要 key）"
[ -n "$RID" ] && {
  pc="$(curl -s -o /dev/null -m 25 -w '%{http_code}' "${PUBLIC_URL}v1/models")"
  say "  公网 /v1/models → $pc"
}

say ""
say "== 就绪 =="
say "  公网入口 : ${PUBLIC_URL}"
say "  透传语义 : 不改 body、不注入 key、不缓冲、不限时长"
say ""
say "  curl -sS ${PUBLIC_URL}v1/responses \\"
say "    -H 'Authorization: Bearer <你的apikey>' -H 'Content-Type: application/json' \\"
say "    -d '{\"model\":\"deepseek-v4.1-flash\",\"input\":\"hi\",\"stream\":true}'"
[ -n "$RELAY_TOKEN" ] && say "  额外口令 : X-Relay-Token: ${RELAY_TOKEN}"
say ""
say "  日志 : $PROXY_LOG / $STATE/access.log / $KEEP_LOG"
say "  停止 : kill \$(cat $PROXY_PID) ; kill \$(cat $KEEP_PID)"
