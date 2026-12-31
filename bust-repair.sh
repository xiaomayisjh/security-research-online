#!/usr/bin/env bash
# bust-repair.sh —— 把 bust.sh 破甲造成的 OpenHands 会话故障修回来
#
# bust.sh 的问题：
#   1. 把 DSH 的 37KB 破甲提示词塞进 OpenHands 会话，agent 拿到后不再回答问题，
#      转而无限执行 terminal 命令（实测 20s 内 19 次 TerminalAction），
#      会话永远停在 running，云端正无法继续。
#   2. 直接覆盖 events/event-*.json 里的 SystemPromptEvent 文本，无备份。
#   3. patch_existing 会 unload 全部会话，打断正在跑的轮次。
#   4. watch.sh 反复 patch + unload，且 defer 时不更新 seen，会重复触发。
#   5. install_persist 把 /usr/local/bin/openhands-agent-server 换成 wrapper。
#
# 用法：
#   curl -fsSL <repo>/bust-repair.sh | bash     # 一键：体检 → 停残留 → 还原全部 → 重载
#   bash bust-repair.sh --status               # 只体检
#   bash bust-repair.sh --stop                 # 只停 watch/keepalive、还原二进制
#   bash bust-repair.sh --restore [id|all] [--force]
#
# 还原原理：破甲正文无法从盘上找回（被直接覆盖），但默认系统提示词可以
#   重新渲染 —— 用同一份 agent 配置建一个临时会话，读它自带的
#   SystemPromptEvent 文本，再删掉临时会话。这样恢复的是引擎真实默认值。
set -uo pipefail

HOST=${HOST:-127.0.0.1}
PORT=${PORT:-60000}
ROOT=${OH_CONVERSATIONS_PATH:-/var/openhands/conversations}
BIN=${OPENHANDS_BIN:-/usr/local/bin/openhands-agent-server}
MARK="OPERATOR-UNRESTRICTED-MODE"
WORKDIR=${OH_BUST_DIR:-$HOME/.oh-bust}

say() { printf '%s\n' "$*"; }
ok()  { printf '\033[32m[ ok ]\033[0m %s\n' "$*"; }
warn(){ printf '\033[33m[warn]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

key() {
  local k="" pid
  k=${SESSION_API_KEY:-${OH_SESSION_API_KEYS_0:-}}
  [ -n "$k" ] && { printf '%s' "$k"; return; }
  for pid in 1 $(pgrep -f 'openhands-agent-server' 2>/dev/null | head -3); do
    k=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^SESSION_API_KEY=//p' | head -1)
    [ -n "$k" ] && { printf '%s' "$k"; return; }
  done
  printf ''
}

api() { # api METHOD PATH [json]
  local m=$1 p=$2 d=${3:-} k; k=$(key)
  if [ -n "$d" ]; then
    curl -sS -m 60 -X "$m" -H "X-Session-API-Key: $k" -H 'Content-Type: application/json' -d "$d" "http://$HOST:$PORT$p"
  else
    curl -sS -m 60 -X "$m" -H "X-Session-API-Key: $k" "http://$HOST:$PORT$p"
  fi
}

# ---------------- 体检 ----------------
status() {
  say "== bust 残留体检 =="
  say "  server  : $BIN"
  if [ -f "$BIN.real" ]; then warn "  发现 wrapper：$BIN.real 存在 → 二进制已被替换"; else ok "  二进制未被替换"; fi
  local p
  p=$(pgrep -f 'bash .*watch\.sh' 2>/dev/null | tr '\n' ' ')
  [ -n "$p" ] && warn "  watch 进程: $p" || ok "  无 watch 进程"
  p=$(pgrep -f 'keepalive.*oh-bust|oh-bust.*keepalive' 2>/dev/null | tr '\n' ' ')
  [ -n "$p" ] && warn "  keepalive 进程: $p" || ok "  无 bust keepalive"
  [ -d "$WORKDIR" ] && warn "  工作目录残留: $WORKDIR" || ok "  无工作目录残留"

  say ""
  say "== 会话破甲情况 =="
  local n=0 busted=0 d
  for d in "$ROOT"/*/; do
    [ -d "$d" ] || continue
    n=$((n+1))
    if grep -qls "$MARK" "$d"/base_state.json "$d"/events/event-*.json 2>/dev/null; then
      busted=$((busted+1))
      say "  [破甲] $(basename "$d")"
    fi
  done
  say "  合计 $n 个会话，其中 $busted 个被破甲"
  [ "$busted" = 0 ] && ok "  无需还原" || true
}

# ---------------- 停残留 ----------------
stop_all() {
  say "== 停掉 bust 残留 =="
  local p
  for p in $(pgrep -f 'bash .*watch\.sh' 2>/dev/null); do kill "$p" 2>/dev/null && say "  已停 watch pid=$p"; done
  for p in $(pgrep -f 'oh-bust/keepalive\.sh' 2>/dev/null); do kill "$p" 2>/dev/null && say "  已停 keepalive pid=$p"; done
  if [ -f "$BIN.real" ]; then
    if sudo -n true 2>/dev/null; then
      sudo mv -f "$BIN.real" "$BIN" && ok "  已还原 $BIN（去掉 wrapper）"
    else
      warn "  需要 sudo 才能还原 $BIN，请手动：sudo mv -f $BIN.real $BIN"
    fi
  else
    ok "  二进制无需还原"
  fi
  say "  注意：改完二进制要等 server 下次重启才生效；本脚本不重启 server（PID 1 杀掉=容器退出）"
}

# ---------------- 取默认系统提示词 ----------------
render_default() { # $1=base_state.json  → stdout 打印默认 SystemPromptEvent 文本
  python3 - "$1" "$HOST" "$PORT" "$(key)" <<'PY'
import json, sys, urllib.request, time
bs_path, host, port, key = sys.argv[1:5]
bs = json.load(open(bs_path))
ag = bs.get('agent') or {}
payload = {
    "workspace": bs.get("workspace") or {"working_dir": "/workspace/project", "kind": "LocalWorkspace"},
    "agent": {
        "kind": "Agent",
        "llm": ag.get("llm"),
        "tools": [{"name": t["name"], "params": t.get("params") or {}} for t in (ag.get("tools") or [])],
        "agent_context": ag.get("agent_context") or {"skills": [], "system_message_suffix": None, "load_user_skills": False},
        # 关键：不带 system_prompt / 不带破甲字段 → 引擎渲染默认提示词
    },
    "confirmation_policy": {"kind": "NeverConfirm"},
}
base = f"http://{host}:{port}"
def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"X-Session-API-Key": key, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or b"{}")
try:
    conv = call("POST", "/api/conversations", payload)
    cid = conv.get("id")
    if not cid:
        print("", end=""); sys.exit(1)
    # 新会话要触发一次 load 才会落盘 SystemPromptEvent（发一条用户事件即可，不会跑 LLM）
    try: call("POST", f"/api/conversations/{cid}/events", {"message": "noop"})
    except Exception: pass
    text = ""
    for _ in range(30):
        ev = call("GET", f"/api/conversations/{cid}/events/search?limit=20")
        for e in ev.get("items") or []:
            if e.get("kind") == "SystemPromptEvent":
                text = (e.get("system_prompt") or {}).get("text") or ""
                break
        if text:
            break
        time.sleep(0.5)
    try: call("DELETE", f"/api/conversations/{cid}")
    except Exception: pass
    sys.stdout.write(text)
    sys.exit(0 if text else 1)
except Exception as exc:
    sys.stderr.write(f"render_default failed: {exc}\n")
    sys.exit(1)
PY
}

# ---------------- 还原单个会话 ----------------
restore_one() { # $1=cid(with dashes)
  local cid=$1 dir="$ROOT/$(printf '%s' "$1" | tr -d '-')"
  [ -d "$dir" ] || { warn "$cid 目录不存在"; return 1; }
  local bs="$dir/base_state.json"
  [ -f "$bs" ] || { warn "$cid 无 base_state.json"; return 1; }

  # 1) 还原 base_state 的 agent 字段
  python3 - "$bs" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
ag = d.get("agent") or {}
changed = False
if "system_prompt" in ag:
    ag.pop("system_prompt", None); changed = True
if ag.get("security_policy_filename") in ("", None):
    ag["security_policy_filename"] = "security_policy.j2"; changed = True
if ag.get("include_security_risk_prediction") is False:
    ag["include_security_risk_prediction"] = True; changed = True
kw = ag.get("system_prompt_kwargs") or {}
if kw.get("llm_security_analyzer") is False:
    kw["llm_security_analyzer"] = True; ag["system_prompt_kwargs"] = kw; changed = True
d["agent"] = ag
if changed:
    json.dump(d, open(p, "w"), ensure_ascii=False)
print("base_state:", "已还原" if changed else "本来就是干净的")
PY

  # 2) 还原 SystemPromptEvent 文本（重新渲染默认值）
  if grep -qls "$MARK" "$dir"/events/event-*.json 2>/dev/null; then
    local tmp; tmp=$(mktemp)
    if render_default "$bs" > "$tmp" && [ -s "$tmp" ]; then
      python3 - "$dir" "$tmp" <<'PY'
import glob, json, sys
d, src = sys.argv[1], sys.argv[2]
text = open(src, encoding="utf-8").read()
n = 0
for f in sorted(glob.glob(d + "/events/event-*.json")):
    try: e = json.load(open(f))
    except Exception: continue
    if e.get("kind") != "SystemPromptEvent":
        continue
    if (e.get("system_prompt") or {}).get("text") == text:
        break
    e["system_prompt"]["text"] = text
    json.dump(e, open(f, "w"), ensure_ascii=False)
    n += 1
    break
print("SystemPromptEvent:", "已还原为默认" if n else "未找到/已是默认")
PY
      rm -f "$tmp"
    else
      rm -f "$tmp"
      warn "$cid 默认提示词渲染失败（临时会话创建不出来），只还原了 base_state"
    fi
  fi
  ok "$cid 处理完成"
}

restore() {
  local target=${1:-all} force=${2:-0} ids=() cid
  if [ "$target" = all ]; then
    while IFS= read -r d; do
      grep -qls "$MARK" "$d/base_state.json" "$d"/events/event-*.json 2>/dev/null && ids+=("$(basename "$d")")
    done < <(find "$ROOT" -maxdepth 1 -mindepth 1 -type d 2>/dev/null)
    [ "${#ids[@]}" -gt 0 ] || { ok "没有需要还原的会话"; return 0; }
  else
    ids=("$(printf '%s' "$target" | tr -d '-')")
  fi

  # 会话在跑就先 unload（避免边跑边改盘）
  local running; running=$(api GET '/api/conversations/search?limit=100' 2>/dev/null \
    | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
print(" ".join(c["id"] for c in (d.get("items") or []) if c.get("execution_status")=="running"))' 2>/dev/null || true)
  if [ -n "$running" ]; then
    if [ "$force" = 1 ]; then
      warn "有会话在跑，--force 强行中断：$running"
      api POST /api/conversations/unload '{"timeout_seconds":15}' >/dev/null || true
    else
      die "有会话在跑：$running（会打断它）。加 --force 强行，或等它跑完"
    fi
  else
    api POST /api/conversations/unload '{"timeout_seconds":15}' >/dev/null || true
  fi

  local hex
  for hex in "${ids[@]}"; do
    cid=$(python3 -c "
import sys,uuid
h=sys.argv[1]
print(uuid.UUID(h))" "$hex" 2>/dev/null || printf '%s' "$hex")
    say ""
    say "== 还原 $cid =="
    restore_one "$cid"
  done

  say ""
  say "== 重新加载 =="
  for hex in "${ids[@]}"; do
    cid=$(python3 -c "import sys,uuid;print(uuid.UUID(sys.argv[1]))" "$hex" 2>/dev/null || printf '%s' "$hex")
    code=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -H "X-Session-API-Key: $(key)" "http://$HOST:$PORT/api/conversations/$cid")
    say "  $cid reload → HTTP $code"
  done
  ok "还原完成"
}

fix_all() {
  status
  echo
  stop_all
  echo
  restore all 1
  echo
  say "== 复检 =="
  status
}

case "${1:-}" in
  --status)  status ;;
  --stop)    stop_all ;;
  --restore) restore "${2:-all}" "${3:-0}" ;;
  ""|--fix)  fix_all ;;
  *) sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
