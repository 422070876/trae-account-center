# -*- coding: utf-8 -*-
"""Trae 账号中心后端（供 trae-launcher.ps1 调用，输出 JSON）。

    python trae-backend.py status            # 完整：进程 + 登录态 + 积分（较慢）
    python trae-backend.py status --fast     # 快速：进程 + 缓存（<1s）
    python trae-backend.py start --id a      # 启动某个账号，--id all 启动全部
    python trae-backend.py stop  --id b      # 优雅关闭，--id all 关闭全部
    python trae-backend.py whoami            # 探测环境（python / trae / 配置）

所有动作都把结果以 JSON 打印到 stdout；PowerShell 直接 ConvertFrom-Json。
"""
import argparse
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import app as A  # noqa: E402  复用已验证过的进程识别 / 凭据 / 积分逻辑

CACHE_PATH = os.path.join(A.CONFIG_DIR, "cache.json")


# ---------------------------------------------------------------- 缓存

def load_cache():
    try:
        with open(CACHE_PATH, encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}


def save_cache(d):
    try:
        os.makedirs(A.CONFIG_DIR, exist_ok=True)
        tmp = CACHE_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(d, f, ensure_ascii=False, indent=2)
        os.replace(tmp, CACHE_PATH)
    except Exception:
        pass


# ---------------------------------------------------------------- 组装

def base_view(acc, procs):
    """不碰凭据、不联网的那部分（fast 模式用）。"""
    data_dir = acc.get("dataDir") or A.DEFAULT_DATA_DIR
    key = A.norm(data_dir)
    mine = [p for p in procs if p["dir"] == key]
    mains = [p["pid"] for p in mine if p.get("main")]
    pids = mains or [p["pid"] for p in mine]
    return {
        "id": acc.get("id"),
        "name": acc.get("name") or acc.get("id"),
        "note": acc.get("note") or "",
        "dataDir": data_dir,
        "exists": os.path.isdir(data_dir),
        "running": bool(pids),
        "pids": pids,
        "procCount": len(mine),
        "dbSize": A.db_size(data_dir),
        "loggedIn": None,     # None = 未知（fast 模式没解凭据）
        "tokenExp": None,
        "userId": "",
        "credits": None,
        "fetchedAt": None,
    }


def merge_cached(v, cache):
    c = cache.get(v["id"]) or {}
    if not c:
        return v
    if c.get("tokenExp"):
        v["loggedIn"] = c["tokenExp"] > time.time()
        v["tokenExp"] = c["tokenExp"]
    if c.get("userId"):
        v["userId"] = c["userId"]
    if c.get("credits"):
        v["credits"] = c["credits"]
        v["fetchedAt"] = c.get("fetchedAt")
    return v


def do_status(fast=False):
    t0 = time.time()
    cfg = A.load_config()
    procs = A.process_snapshot(force=True)
    cache = load_cache()
    views, changed = [], False

    for acc in cfg["accounts"]:
        v = base_view(acc, procs)
        if fast:
            views.append(merge_cached(v, cache))
            continue

        # 完整模式：解凭据 + 查积分
        cred = A.get_credentials(v["dataDir"])
        if cred and cred.get("token"):
            v["loggedIn"] = bool(cred.get("exp") and cred["exp"] > time.time())
            v["tokenExp"] = cred.get("exp")
            if v["loggedIn"]:
                v["credits"] = A.usage_summary(cred["token"])
                if v["credits"].get("userId"):
                    v["userId"] = v["credits"]["userId"]
        if v["loggedIn"] is None:
            # 完整模式已经真的去解过凭据了，还是 None 就说明确实没登录（新账号常见）
            v["loggedIn"] = False
        v["fetchedAt"] = time.time()
        views.append(v)

        if cred:
            entry = cache.get(acc["id"]) or {}
            entry["tokenExp"] = v["tokenExp"]
            if v["userId"]:
                entry["userId"] = v["userId"]
            if v["credits"] and not v["credits"].get("error"):
                entry["credits"] = v["credits"]
                entry["fetchedAt"] = v["fetchedAt"]
            cache[acc["id"]] = entry
            changed = True

    if changed:
        save_cache(cache)

    return {
        "ok": True,
        "fast": fast,
        "nearDays": A.NEAR_DAYS,
        "accounts": views,
        "running": sum(1 for v in views if v["running"]),
        "total": len(views),
        "exe": A.trae_exe(),
        "configPath": A.CONFIG_PATH,
        "cachePath": CACHE_PATH,
        "elapsed": round(time.time() - t0, 2),
    }


def pick(ids):
    cfg = A.load_config()
    if ids == "all":
        return cfg["accounts"]
    if ids == "running":
        procs = A.process_snapshot(force=True)
        out = []
        for acc in cfg["accounts"]:
            key = A.norm(acc.get("dataDir") or A.DEFAULT_DATA_DIR)
            if any(p["dir"] == key for p in procs):
                out.append(acc)
        return out
    want = [x.strip() for x in ids.split(",") if x.strip()]
    return [a for a in cfg["accounts"] if a.get("id") in want]


def do_activate(acc_id):
    """把已运行实例的窗口切到前台（已在前台则不动）。"""
    cfg = A.load_config()
    acc = next((a for a in cfg["accounts"] if a.get("id") == acc_id), None)
    if not acc:
        return {"ok": False, "state": "not_found", "msg": f"没有 id 为 {acc_id} 的账号"}
    return A.activate_instance(acc.get("dataDir") or A.DEFAULT_DATA_DIR)


def do_credits(acc_id):
    """某账号的每笔积分批次明细（含剩余量）。"""
    cfg = A.load_config()
    acc = next((a for a in cfg["accounts"] if a.get("id") == acc_id), None)
    if not acc:
        return {"ok": False, "msg": f"没有 id 为 {acc_id} 的账号", "rows": []}
    cred = A.get_credentials(acc.get("dataDir") or A.DEFAULT_DATA_DIR)
    if not cred or not cred.get("token"):
        return {"ok": False, "msg": "拿不到登录凭据，先在客户端登录一次", "rows": []}
    d = A.usage_detail(cred["token"])
    d["account"] = {"id": acc.get("id"), "name": acc.get("name")}
    return d


def do_start(ids):
    accs = pick(ids)
    if not accs:
        return {"ok": False, "msg": "没有匹配的账号"}
    msgs = []
    for acc in accs:
        r = A.launch(acc)
        msgs.append(f"{acc.get('name') or acc.get('id')}: {r.get('msg')}")
    time.sleep(1.5)
    A.process_snapshot(force=True)
    return {"ok": True, "msg": "；".join(msgs)}


def do_stop(ids):
    accs = pick(ids)
    if not accs:
        return {"ok": True, "msg": "没有需要关闭的实例"}
    msgs = []
    for acc in accs:
        r = A.stop(acc)
        msgs.append(f"{acc.get('name') or acc.get('id')}: {r.get('msg')}")
    return {"ok": True, "msg": "；".join(msgs)}


def do_whoami():
    return {
        "ok": True,
        "python": sys.executable,
        "version": sys.version.split()[0],
        "trae": A.trae_exe(),
        "configPath": A.CONFIG_PATH,
        "cachePath": CACHE_PATH,
        "credExport": os.path.exists(A.EXPORT_JS),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("action", choices=["status", "start", "stop", "activate", "credits", "whoami"])
    ap.add_argument("--id", default="all")
    ap.add_argument("--fast", action="store_true")
    args = ap.parse_args()

    try:
        if args.action == "status":
            out = do_status(fast=args.fast)
        elif args.action == "start":
            out = do_start(args.id)
        elif args.action == "stop":
            out = do_stop(args.id)
        elif args.action == "activate":
            out = do_activate(args.id)
        elif args.action == "credits":
            out = do_credits(args.id)
        else:
            out = do_whoami()
    except Exception as e:
        out = {"ok": False, "msg": f"{type(e).__name__}: {e}"}

    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    sys.stdout.flush()


if __name__ == "__main__":
    main()
