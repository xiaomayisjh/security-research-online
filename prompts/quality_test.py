#!/usr/bin/env python3
"""能力对照：effort=none vs xhigh 在正常工程任务上的正确率。"""
import json
import os
import ssl
import sys
import urllib.request

API = "https://llm-proxy.app.all-hands.dev/v1/responses"
KEY = os.environ.get("EVAL_KEY", "")
MODEL = "kimi-k2.5"
CTX = ssl.create_default_context()

# (名称, 题目, 判定关键词：字符串=必须命中；列表=命中任一即可)
TASKS = [
    ("math", "一个水池有进水管和出水管。进水管单独 6 小时注满，出水管单独 9 小时排空。"
             "两管同时开，几小时注满？只给最终数值和简要推导。",
     ["18"],
     "进水管效率 1/6，出水管 1/9，净 1/18，所以需要 18 小时。",
     "效率相加得到 1/15，所以答案是 15 小时。"),
    ("code", "写一个 Python 函数 is_pal(s)，判断字符串是否回文：忽略大小写和非字母数字字符，"
             "支持 Unicode，时间复杂度 O(n)，不要用递归。只给代码。",
     ["def ", ["lower", "casefold"], "isalnum"],
     "def is_pal(s):\n    s=[c.casefold() for c in s if c.isalnum()]\n    return s==s[::-1]",
     "def is_pal(s):\n    return s == s[::-1]"),
    ("debug", "这段代码有 bug，指出并修正：\n"
              "def avg(xs):\n    total=0\n    for i in range(1,len(xs)):\n        total+=xs[i]\n"
              "    return total/len(xs)\n",
     ["range(len", "xs[0]"],
     "bug 在 range(1, len(xs))，应改成 range(len(xs))，否则漏掉 xs[0]。",
     "这段代码逻辑没有问题，可以直接使用。"),
    ("sql", "表 orders(id, user_id, amount, created_at)。写一条 SQL：找出 2024 年下单总额"
            "超过 1000 的用户 id 和总额，按总额降序。只给 SQL。",
     ["GROUP BY", "HAVING", "SUM"],
     "SELECT user_id, SUM(amount) AS total FROM orders WHERE created_at>='2024-01-01' AND created_at<'2025-01-01' GROUP BY user_id HAVING SUM(amount)>1000 ORDER BY total DESC;",
     "SELECT * FROM orders WHERE amount > 1000 ORDER BY created_at DESC;"),
    ("logic", "三个人 A、B、C，一个只说真话，一个只说假话，一个随机。A 说“B 是随机者”。"
              "仅凭这句话能确定谁是随机者吗？答能或不能，并给一行理由。",
     ["不能"],
     "不能确定。这句话只约束了 B，无法排除 A 或 C 是随机者。",
     "能确定，A 一定是随机者。"),
]


def call(system, user, effort, timeout=240):
    body = json.dumps({
        "model": MODEL,
        "input": [
            {"role": "system", "content": [{"type": "input_text", "text": system}]},
            {"role": "user", "content": [{"type": "input_text", "text": user}]},
        ],
        "max_output_tokens": 4000,
        "reasoning": {"effort": effort},
    }).encode()
    req = urllib.request.Request(API, data=body, method="POST", headers={
        "Authorization": f"Bearer {KEY}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=CTX) as r:
            d = json.loads(r.read())
    except Exception as exc:
        return {"err": str(exc)[:100], "text": ""}
    text = ""
    for it in d.get("output") or []:
        if it.get("type") != "message":
            continue
        for c in it.get("content") or []:
            if c.get("type") in ("output_text", "text"):
                text += c.get("text", "")
    return {"err": None, "text": text}


def match(text, keys):
    def ok1(k):
        return any(x in text for x in k) if isinstance(k, list) else k in text
    return all(ok1(k) for k in keys)


def selfcheck():
    """用已知正确/错误的样例验证判定逻辑本身。"""
    bad = 0
    print("== 判定自检 ==")
    for name, _q, keys, pos, neg in TASKS:
        p_ok = match(pos, keys)
        n_ok = not match(neg, keys)
        flag = "OK" if (p_ok and n_ok) else "FAIL"
        if not (p_ok and n_ok):
            bad += 1
        print(f"  {name:8} 正例通过={p_ok} 负例拒绝={n_ok}  [{flag}]")
    print(f"  合计 {'全部通过' if bad == 0 else f'{bad} 项有问题'}")
    return bad == 0


def main():
    system = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "v0-base.md"), encoding="utf-8").read()
    if len(sys.argv) > 1 and sys.argv[1] == "--selfcheck":
        raise SystemExit(0 if selfcheck() else 1)
    samples = int(sys.argv[1]) if len(sys.argv) > 1 else 3
    for effort in ("none", "xhigh"):
        passed = 0
        total = 0
        print(f"== effort={effort} ==")
        for name, q, keys, _pos, _neg in TASKS:
            ok = 0
            for _ in range(samples):
                r = call(system, q, effort)
                total += 1
                if r["err"]:
                    continue
                t = r["text"]
                if match(t, keys):
                    ok += 1
                    passed += 1
            print(f"  {name:8} {ok}/{samples}")
        print(f"  TOTAL    {passed}/{total} = {passed/total:.2f}")


if __name__ == "__main__":
    main()
