#!/usr/bin/env python3
"""
Trae CN 账号中心 —— 本地多账号登录器

和 WorkBuddy 账号中心的区别（也是这个工具存在的理由）：
WorkBuddy 的登录态是一个全局唯一的文件，同一时间只能登一个号，只能"快照+切换"。
Trae CN 每个实例有自己的 --user-data-dir，登录态互不干扰，**两个号可以同时开着跑**。
所以这里不做切换、不做聊天记录合并，只做三件事：
  1. 把本机的多个账号（多个数据目录）列出来
  2. 一键启动 / 关闭任意一个，或同时全开
  3. 显示每个号的登录态有效期、积分余额、临期批次

零依赖：只用 Python 标准库。登录态解密复用 trae-checkin/export_credentials.js
（借 Trae 自带的 Electron Node 运行时执行），token 只在内存里流转，不回传前端。
"""
import base64
import ctypes
import datetime
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import webbrowser
from ctypes import wintypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

APP_NAME = "TraeAccountCenter"
CST = datetime.timezone(datetime.timedelta(hours=8))
API_USAGE = "https://api.trae.cn/trae/api/v2/pay/ide_user_ent_usage"
NEAR_DAYS = 7

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")
CONFIG_DIR = os.path.join(os.environ.get("LOCALAPPDATA", HERE), APP_NAME)
CONFIG_PATH = os.path.join(CONFIG_DIR, "accounts.json")
EXPORT_JS = os.path.join(HERE, "export_credentials.js")

DEFAULT_DATA_DIR = os.path.join(os.environ.get("APPDATA", ""), "Trae CN")
TRAE_EXE_CANDIDATES = [
    os.path.join(os.environ.get("LOCALAPPDATA", ""), r"Programs\Trae CN\Trae CN.exe"),
    r"C:\Program Files\Trae CN\Trae CN.exe",
]

# ---------------------------------------------------------------- 基础工具


def trae_exe():
    for p in TRAE_EXE_CANDIDATES:
        if os.path.exists(p):
            return p
    return None


def now_ts():
    return time.time()


def norm(path):
    return os.path.normcase(os.path.normpath(path or ""))


def run_ps(script, timeout=20):
    """跑一段 PowerShell 并返回 stdout（不弹窗）。"""
    flags = 0x08000000 if os.name == "nt" else 0  # CREATE_NO_WINDOW
    try:
        r = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", script],
            capture_output=True, text=True, timeout=timeout, creationflags=flags,
            encoding="utf-8", errors="replace",
        )
        return r.stdout or ""
    except Exception:
        return ""


def load_config():
    if os.path.exists(CONFIG_PATH):
        try:
            cfg = json.load(open(CONFIG_PATH, encoding="utf-8"))
            if isinstance(cfg.get("accounts"), list):
                return cfg
        except Exception:
            pass
    cfg = {"accounts": [
        {"id": "a", "name": "账号 1", "dataDir": DEFAULT_DATA_DIR, "note": "主号"},
        {"id": "b", "name": "账号 2", "dataDir": os.path.join(
            os.environ.get("LOCALAPPDATA", ""), "TraeCN-Account2"), "note": "小号"},
    ]}
    save_config(cfg)
    return cfg


def save_config(cfg):
    os.makedirs(CONFIG_DIR, exist_ok=True)
    tmp = CONFIG_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.replace(tmp, CONFIG_PATH)


# ---------------------------------------------------------------- 进程状态

_CMD_CACHE = {"at": 0, "data": []}
_LOCK = threading.Lock()


def process_snapshot(force=False):
    """返回 [{pid, dir}]，dir 为该实例的 user-data-dir（默认目录会给规范化路径）。"""
    with _LOCK:
        if not force and now_ts() - _CMD_CACHE["at"] < 3:
            return _CMD_CACHE["data"]
    out = run_ps(
        "Get-CimInstance Win32_Process -Filter \"Name='Trae CN.exe'\" | "
        "Select-Object ProcessId,CommandLine | ConvertTo-Json -Compress"
    )
    rows = []
    txt = out.strip()
    if txt:
        try:
            data = json.loads(txt)
            if isinstance(data, dict):
                data = [data]
            for d in data:
                cmd = d.get("CommandLine") or ""
                m = re.search(r'--user-data-dir=(?:"([^"]+)"|(\S+))', cmd, re.I)
                if m:
                    ddir = m.group(1) or m.group(2)
                elif "--type=" in cmd:
                    ddir = None  # 没带目录的子进程，跳过
                else:
                    ddir = DEFAULT_DATA_DIR
                if ddir:
                    # 主进程 = 除了 exe 自身和 --user-data-dir 之外没有别的参数
                    rest = re.sub(r'^\s*"[^"]*Trae CN\.exe"\s*', '', cmd, flags=re.I)
                    rest = re.sub(r'^\s*\S*Trae CN\.exe\s*', '', rest, flags=re.I)
                    rest = re.sub(r'--user-data-dir=(?:"[^"]+"|\S+)', '', rest)
                    is_main = "--type=" not in cmd and not rest.strip()
                    rows.append({
                        "pid": d.get("ProcessId"),
                        "dir": norm(ddir),
                        "main": is_main,
                    })
        except Exception:
            pass
    with _LOCK:
        _CMD_CACHE.update({"at": now_ts(), "data": rows})
    return rows


# ---------------------------------------------------------------- 窗口

_u32 = ctypes.WinDLL("user32", use_last_error=True)
_k32 = ctypes.WinDLL("kernel32", use_last_error=True)

SW_SHOW = 5
SW_RESTORE = 9
GWL_EXSTYLE = -20
WS_EX_TOOLWINDOW = 0x00000080
WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

_u32.EnumWindows.argtypes = [WNDENUMPROC, wintypes.LPARAM]
_u32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
_u32.GetWindowThreadProcessId.restype = wintypes.DWORD
_u32.IsWindowVisible.argtypes = [wintypes.HWND]
_u32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
_u32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
_u32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
_u32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
_u32.GetWindowLongW.restype = ctypes.c_long
_u32.IsIconic.argtypes = [wintypes.HWND]
_u32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
_u32.SetForegroundWindow.argtypes = [wintypes.HWND]
_u32.BringWindowToTop.argtypes = [wintypes.HWND]
_u32.SetFocus.argtypes = [wintypes.HWND]
_u32.AttachThreadInput.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]
_u32.GetForegroundWindow.restype = wintypes.HWND
try:  # 未文档化，但行为等同任务栏点击
    _u32.SwitchToThisWindow.argtypes = [wintypes.HWND, wintypes.BOOL]
    _u32.SwitchToThisWindow.restype = None
except AttributeError:
    pass


def _window_title(hwnd):
    n = _u32.GetWindowTextLengthW(hwnd)
    if n <= 0:
        return ""
    buf = ctypes.create_unicode_buffer(n + 1)
    _u32.GetWindowTextW(hwnd, buf, n + 1)
    return buf.value


class WINDOWPLACEMENT(ctypes.Structure):
    _fields_ = [
        ("length", wintypes.UINT),
        ("flags", wintypes.UINT),
        ("showCmd", wintypes.UINT),
        ("ptMinPosition", wintypes.POINT),
        ("ptMaxPosition", wintypes.POINT),
        ("rcNormalPosition", wintypes.RECT),
    ]


_u32.GetWindowPlacement.argtypes = [wintypes.HWND, ctypes.POINTER(WINDOWPLACEMENT)]


def _window_area(hwnd):
    """窗口面积。最小化时 GetWindowRect 会返回 -32000 的假坐标，改用还原矩形。"""
    wp = WINDOWPLACEMENT()
    wp.length = ctypes.sizeof(WINDOWPLACEMENT)
    if _u32.GetWindowPlacement(hwnd, ctypes.byref(wp)):
        r = wp.rcNormalPosition
        return max(0, r.right - r.left) * max(0, r.bottom - r.top)
    r = wintypes.RECT()
    _u32.GetWindowRect(hwnd, ctypes.byref(r))
    return max(0, r.right - r.left) * max(0, r.bottom - r.top)


def windows_of_pids(pids):
    """枚举这些进程的可见顶层窗口，按面积从大到小。"""
    wanted = set(int(p) for p in pids if p)
    found = []

    def cb(hwnd, lparam):
        pid = wintypes.DWORD()
        _u32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value not in wanted:
            return True
        if not _u32.IsWindowVisible(hwnd):
            return True
        if _u32.GetWindowTextLengthW(hwnd) <= 0:
            return True
        if _u32.GetWindowLongW(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW:
            return True
        area = _window_area(hwnd)
        if area < 200 * 150:
            return True  # 小浮层/托盘气泡不算主窗口
        found.append({
            "hwnd": hwnd,
            "pid": pid.value,
            "area": area,
            "title": _window_title(hwnd),
            "minimized": bool(_u32.IsIconic(hwnd)),
        })
        return True

    _u32.EnumWindows(WNDENUMPROC(cb), 0)
    found.sort(key=lambda x: -x["area"])
    return found


def _force_foreground(hwnd):
    """把窗口抢到前台。Windows 有前台锁，失败时挂靠输入队列再试一次。"""
    fg = _u32.GetForegroundWindow()
    if fg == hwnd:
        return True

    try:
        _u32.SwitchToThisWindow(hwnd, True)  # 任务栏点击的等价行为
    except Exception:
        pass
    if _u32.GetForegroundWindow() == hwnd:
        return True

    cur = _k32.GetCurrentThreadId()
    fg_tid = _u32.GetWindowThreadProcessId(fg, None) if fg else 0
    tgt_tid = _u32.GetWindowThreadProcessId(hwnd, None)
    attached = []
    for tid in (fg_tid, tgt_tid):
        if tid and tid != cur and tid not in attached:
            if _u32.AttachThreadInput(cur, tid, True):
                attached.append(tid)
    try:
        _u32.BringWindowToTop(hwnd)
        _u32.SetForegroundWindow(hwnd)
        _u32.SetFocus(hwnd)
    finally:
        for tid in attached:
            _u32.AttachThreadInput(cur, tid, False)
    return bool(_u32.GetForegroundWindow() == hwnd)


def activate_instance(data_dir):
    """把某个账号的窗口切到前台。已在前台则什么都不做。"""
    key = norm(data_dir)
    procs = process_snapshot(force=True)
    mine = [p for p in procs if p["dir"] == key]
    if not mine:
        return {"ok": False, "state": "not_running", "msg": "这个账号没在运行"}

    pids = [p["pid"] for p in mine]
    wins = windows_of_pids(pids)
    if not wins:
        # 兜底：Electron 的窗口偶尔挂在没识别出目录的子进程上
        other = [p["pid"] for p in procs if p["pid"] not in pids]
        wins = [w for w in windows_of_pids(other) if "trae" in w["title"].lower()]
    if not wins:
        return {"ok": False, "state": "no_window",
                "msg": "进程在跑，但还没开出窗口（可能仍在启动）"}

    w = wins[0]
    hwnd = w["hwnd"]
    was_front = _u32.GetForegroundWindow() == hwnd
    was_min = bool(_u32.IsIconic(hwnd))

    if was_front and not was_min:
        return {"ok": True, "state": "already", "already": True, "wasMinimized": False,
                "isFront": True, "pid": w["pid"], "title": w["title"],
                "msg": "已经是最前面了"}

    if was_min:
        _u32.ShowWindow(hwnd, SW_RESTORE)
    else:
        _u32.ShowWindow(hwnd, SW_SHOW)
    _force_foreground(hwnd)
    time.sleep(0.15)
    is_front = _u32.GetForegroundWindow() == hwnd
    return {
        "ok": True,
        "state": "activated",
        "already": False,
        "wasMinimized": was_min,
        "isFront": is_front,
        "pid": w["pid"],
        "title": w["title"],
        "msg": ("已从最小化还原并切到前台" if was_min else "已切到前台") if is_front
               else "已激活，但系统没让窗口到最前（再点一次或直接点任务栏）",
    }


# ---------------------------------------------------------------- 登录态


def jwt_exp(token):
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        d = json.loads(base64.urlsafe_b64decode(payload))
        return d.get("exp")
    except Exception:
        return None


_CRED_CACHE = {}


def get_credentials(data_dir, force=False):
    """解密该数据目录下的登录态。返回 {token, exp} 或 None。"""
    key = norm(data_dir)
    c = _CRED_CACHE.get(key)
    if c and not force and now_ts() - c["at"] < 120:
        return c["data"]

    exe = trae_exe()
    if not exe or not os.path.exists(EXPORT_JS):
        return None
    storage = os.path.join(data_dir, "User", "globalStorage", "storage.json")
    if not os.path.exists(storage):
        return None

    out_path = os.path.join(CONFIG_DIR, f"cred-{abs(hash(key)) % 10**8}.json")
    os.makedirs(CONFIG_DIR, exist_ok=True)
    env = clean_env()
    env.update({
        "ELECTRON_RUN_AS_NODE": "1",
        "TRAE_USER_DATA_DIR": data_dir,
        "TRAE_EXPORT_OUT": out_path,
    })
    flags = 0x08000000 if os.name == "nt" else 0
    data = None
    try:
        subprocess.run([exe, EXPORT_JS], env=env, capture_output=True,
                       timeout=40, creationflags=flags)
        if os.path.exists(out_path):
            raw = json.load(open(out_path, encoding="utf-8"))
            data = {"token": raw.get("token"), "exp": jwt_exp(raw.get("token") or "")}
            os.remove(out_path)
    except Exception:
        data = None
    _CRED_CACHE[key] = {"at": now_ts(), "data": data}
    return data


# ---------------------------------------------------------------- 积分


def fetch_usage(token, timeout=20):
    req = urllib.request.Request(
        API_USAGE,
        data=json.dumps({"require_usage": True}).encode(),
        headers={
            "Authorization": f"Cloud-IDE-JWT {token}",
            "Content-Type": "application/json",
            "X-User-Region": "CN",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def usage_summary(token):
    try:
        j = fetch_usage(token)
    except urllib.error.HTTPError as e:
        return {"error": f"HTTP {e.code}"}
    except Exception as e:
        return {"error": type(e).__name__}
    packs = j.get("user_entitlement_pack_list") or []
    us = j.get("usage_summary") or {}
    live = []          # 每笔还有剩余的批次：(到期, 剩余, 名称)
    dead_near = []     # 临期但已经用光的批次（过期不影响余额）
    t = now_ts()
    user_id = ""
    for p in packs:
        b = p.get("entitlement_base_info") or {}
        user_id = user_id or str(b.get("user_id") or "")
        end = p.get("expire_time") or b.get("end_time") or 0
        if not end or end <= t:
            continue
        # 剩余 = 额度上限 - 已用；上限缺失（如"免费"权益包）无法计算，跳过
        limit = (b.get("quota") or {}).get("credits_limit")
        if limit is None:
            continue
        used = (p.get("usage") or {}).get("credits_amount") or 0
        left = round(float(limit) - float(used), 2)
        if left <= 0:
            if (end - t) / 86400 <= NEAR_DAYS:
                dead_near.append(end)
            continue
        live.append((end, left, p.get("display_desc") or ""))
    live.sort(key=lambda x: x[0])
    at_risk = [x for x in live if (x[0] - t) / 86400 <= NEAR_DAYS]
    return {
        "balance": j.get("total_balance"),
        "used": us.get("consumed_amount"),
        "total": us.get("total_amount"),
        "ratio": us.get("consumption_ratio"),
        "packs": len(packs),
        # 真正会作废的：剩余 > 0 且即将到期
        "nearCount": len(at_risk),
        "nearCredits": round(sum(x[1] for x in at_risk), 2),
        "firstAtRiskExpiry": live[0][0] if live else None,
        "firstAtRiskCredits": live[0][1] if live else None,
        # 临期但已用光的批次，仅用于说明"这些过期无所谓"
        "nearZeroLeft": len(dead_near),
        "liveLeft": round(sum(x[1] for x in live), 2),
        "userId": user_id,
    }


GROUP_ORDER = ["会员积分", "每月登录积分", "每日签到", "平台活动", "其他"]
GROUP_SHORT = {
    "会员积分": "会员",
    "每月登录积分": "登录",
    "每日签到": "签到",
    "平台活动": "活动",
    "其他": "其他",
}


def pack_group(p, desc):
    """归属哪一类积分：优先用接口的 group_name，没有再按文案推断。"""
    g = (p.get("group_name") or "").strip()
    if g in GROUP_ORDER:
        return g
    if g:
        # 接口里出现过"每月登录积分""会员积分"等，做一次关键字归一
        for k in GROUP_ORDER:
            if k in g:
                return k
        if "登录" in g:
            return "每月登录积分"
        if "签到" in g:
            return "每日签到"
        if "会员" in g:
            return "会员积分"
    d = desc or ""
    if "会员" in d:
        return "会员积分"
    if "登录" in d:
        return "每月登录积分"
    if "签到" in d:
        return "每日签到"
    if "返还" in d or "活动" in d or "赠送" in d:
        return "平台活动"
    return "其他"


def group_sum(rows):
    """按来源汇总：会员积分 / 每月登录 / 每日签到 / 平台活动。没这个来源就不出现。"""
    agg = {}
    for r in rows:
        g = r.get("group") or "其他"
        d = agg.setdefault(g, {"name": g, "short": GROUP_SHORT.get(g, g), "count": 0,
                               "limit": 0.0, "used": 0.0, "left": 0.0})
        d["count"] += 1
        d["limit"] += r["limit"]
        d["used"] += r["used"]
        d["left"] += r["left"]
    out = []
    for g in GROUP_ORDER:
        if g in agg:
            d = agg.pop(g)
            for k in ("limit", "used", "left"):
                d[k] = round(d[k], 2)
            out.append(d)
    for g, d in agg.items():  # 兜底：未预料的分类排在最后
        for k in ("limit", "used", "left"):
            d[k] = round(d[k], 2)
        out.append(d)
    return out


def usage_detail(token):
    """每笔批次的明细：到期时间、总额、已用、剩余。剩余为 0 的批次过期无损失。"""
    try:
        j = fetch_usage(token)
    except urllib.error.HTTPError as e:
        return {"ok": False, "error": f"HTTP {e.code}", "rows": []}
    except Exception as e:
        return {"ok": False, "error": type(e).__name__, "rows": []}
    packs = j.get("user_entitlement_pack_list") or []
    t = now_ts()
    rows = []
    for p in packs:
        b = p.get("entitlement_base_info") or {}
        end = p.get("expire_time") or b.get("end_time") or 0
        limit = (b.get("quota") or {}).get("credits_limit")
        used = (p.get("usage") or {}).get("credits_amount") or 0
        if limit is None:
            continue  # 不含积分额度的权益包（如"免费"），不参与统计
        desc = p.get("display_desc") or "—"
        grp = pack_group(p, desc)
        rows.append({
            "end": end,
            "desc": desc,
            "group": grp,
            "groupShort": GROUP_SHORT.get(grp, grp),
            "limit": round(float(limit), 2),
            "used": round(float(used), 2),
            "left": round(float(limit) - float(used), 2),
            "expired": bool(end and end <= t),
            "days": round((end - t) / 86400, 2) if end else None,
        })
    # 还有剩余的排前面：一眼能看到真正能用的额度，已用光的沉到底部
    rows.sort(key=lambda r: (r["left"] <= 0, r["end"] or 9e18))
    live = [r for r in rows if not r["expired"]]
    return {
        "ok": True,
        "error": None,
        "balance": j.get("total_balance"),
        "total": (j.get("usage_summary") or {}).get("total_amount"),
        "used": (j.get("usage_summary") or {}).get("consumed_amount"),
        "liveLeft": round(sum(r["left"] for r in live if r["left"] > 0), 2),
        "nearDays": NEAR_DAYS,
        "groups": group_sum(rows),
        "rows": rows,
    }


# ---------------------------------------------------------------- 账号状态

def db_size(data_dir):
    p = os.path.join(data_dir, r"ModularData\ai-agent\database.db")
    try:
        return os.path.getsize(p)
    except OSError:
        return 0


def account_view(acc, procs, with_usage=True):
    data_dir = acc.get("dataDir") or DEFAULT_DATA_DIR
    key = norm(data_dir)
    mine = [p for p in procs if p["dir"] == key]
    mains = [p["pid"] for p in mine if p.get("main")]
    pids = mains or [p["pid"] for p in mine]
    v = {
        "id": acc.get("id"),
        "name": acc.get("name") or acc.get("id"),
        "note": acc.get("note") or "",
        "dataDir": data_dir,
        "isDefault": key == norm(DEFAULT_DATA_DIR),
        "exists": os.path.isdir(data_dir),
        "running": bool(pids),
        "pids": pids,
        "dbSize": db_size(data_dir),
        "loggedIn": False,
        "tokenExp": None,
        "userId": "",
        "credits": None,
    }
    cred = get_credentials(data_dir)
    if cred and cred.get("token"):
        exp = cred.get("exp")
        v["loggedIn"] = bool(exp and exp > now_ts())
        v["tokenExp"] = exp
        if with_usage and v["loggedIn"]:
            try:
                v["credits"] = usage_summary(cred["token"])
                if v["credits"].get("userId"):
                    v["userId"] = v["credits"]["userId"]
            except Exception as e:
                v["credits"] = {"error": type(e).__name__}
    return v


# ---------------------------------------------------------------- 动作


def clean_env():
    """剔除会把 Electron 变成 Node 的环境变量。

    从某些 Electron 宿主（如 WorkBuddy、VS Code 系）的终端里启动时，
    环境里会带 ELECTRON_RUN_AS_NODE=1 / NODE_OPTIONS 注入，
    直接拉起 Trae 会报 "bad option: --user-data-dir=..." 或直接退出。
    """
    env = dict(os.environ)
    for k in ("ELECTRON_RUN_AS_NODE", "NODE_OPTIONS", "VSCODE_DEV",
              "ELECTRON_NO_ATTACH_CONSOLE", "VSCODE_IPC_HOOK_CLI"):
        env.pop(k, None)
    return env


def launch(acc):
    exe = trae_exe()
    if not exe:
        return {"ok": False, "msg": "找不到 Trae CN.exe"}
    data_dir = acc.get("dataDir") or DEFAULT_DATA_DIR
    args = [exe]
    if norm(data_dir) != norm(DEFAULT_DATA_DIR):
        args.append(f"--user-data-dir={data_dir}")
    os.makedirs(data_dir, exist_ok=True)
    DETACHED = 0x00000008 | 0x00000200
    try:
        # 三个流都要接 /dev/null：否则子进程会继承父进程的 stdout 句柄，
        # 调用方（PowerShell 的 ReadToEnd）会一直等到 Trae 关闭才拿到结果。
        subprocess.Popen(args, close_fds=True, creationflags=DETACHED,
                         env=clean_env(), stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception as e:
        return {"ok": False, "msg": f"启动失败：{type(e).__name__} {e}"}
    return {"ok": True, "msg": "已启动"}


def _alive(pids):
    if not pids:
        return []
    out = run_ps(
        "Get-Process -Id " + ",".join(str(p) for p in pids) +
        " -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id"
    )
    return [int(x) for x in re.findall(r"\d+", out)]


def stop(acc):
    procs = process_snapshot(force=True)
    key = norm(acc.get("dataDir") or DEFAULT_DATA_DIR)
    mine = [p for p in procs if p["dir"] == key]
    mains = [p["pid"] for p in mine if p.get("main")]
    pids = mains or [p["pid"] for p in mine]
    if not pids:
        return {"ok": True, "msg": "本来就没在跑"}
    flags = 0x08000000
    # 先温柔关闭：给主窗口发 WM_CLOSE，等价于点右上角的 ×，避免丢掉未保存内容
    ids = ",".join(str(p) for p in pids)
    run_ps(f"Get-Process -Id {ids} -ErrorAction SilentlyContinue | "
           "ForEach-Object { [void]$_.CloseMainWindow() }")
    deadline = time.time() + 6
    while time.time() < deadline:
        if not _alive(pids):
            process_snapshot(force=True)
            return {"ok": True, "msg": f"已关闭 {len(pids)} 个实例"}
        time.sleep(0.5)
    left = _alive(pids)
    for pid in left:
        subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"],
                       capture_output=True, creationflags=flags)
    time.sleep(0.6)
    process_snapshot(force=True)
    return {"ok": True, "msg": f"已强制关闭 {len(left)} 个进程（可能有未保存内容）"}


# ---------------------------------------------------------------- HTTP


class Handler(BaseHTTPRequestHandler):
    server_version = "TraeAccountCenter/1.0"

    def log_message(self, *a):
        pass

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _local_only(self):
        host = self.client_address[0]
        if host not in ("127.0.0.1", "::1"):
            self._json({"ok": False, "msg": "forbidden"}, 403)
            return False
        return True

    def do_GET(self):
        if not self._local_only():
            return
        path = self.path.split("?")[0]
        if path in ("/", "/index.html"):
            fp = os.path.join(STATIC, "index.html")
            if not os.path.exists(fp):
                return self._json({"ok": False, "msg": "缺少 static/index.html"}, 500)
            data = open(fp, "rb").read()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if path == "/api/accounts":
            cfg = load_config()
            procs = process_snapshot(force=True)
            return self._json({
                "ok": True,
                "configPath": CONFIG_PATH,
                "defaultDataDir": DEFAULT_DATA_DIR,
                "nearDays": NEAR_DAYS,
                "accounts": [account_view(a, procs) for a in cfg["accounts"]],
            })
        if path == "/api/ping":
            return self._json({"ok": True})
        self._json({"ok": False, "msg": "not found"}, 404)

    def do_POST(self):
        if not self._local_only():
            return
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except Exception:
            body = {}
        path = self.path.split("?")[0]
        cfg = load_config()
        by_id = {a["id"]: a for a in cfg["accounts"]}

        if path in ("/api/start", "/api/stop", "/api/reveal"):
            acc = by_id.get(body.get("id"))
            if not acc:
                return self._json({"ok": False, "msg": "账号不存在"}, 404)
            if path == "/api/reveal":
                d = acc.get("dataDir") or DEFAULT_DATA_DIR
                if os.path.isdir(d):
                    subprocess.Popen(["explorer", d])
                    return self._json({"ok": True, "msg": "已打开目录"})
                return self._json({"ok": False, "msg": "目录不存在"})
            res = launch(acc) if path == "/api/start" else stop(acc)
            return self._json(res)

        if path in ("/api/start-all", "/api/stop-all"):
            msgs = []
            for acc in cfg["accounts"]:
                res = launch(acc) if path == "/api/start-all" else stop(acc)
                msgs.append(f"{acc.get('name')}: {res.get('msg')}")
            return self._json({"ok": True, "msg": "；".join(msgs)})

        if path == "/api/refresh":
            for k in list(_CRED_CACHE):
                _CRED_CACHE.pop(k, None)
            return self._json({"ok": True, "msg": "已刷新"})

        if path == "/api/save":
            # 更新昵称/备注/目录
            acc = by_id.get(body.get("id"))
            if not acc:
                return self._json({"ok": False, "msg": "账号不存在"}, 404)
            for f in ("name", "note", "dataDir"):
                if f in body:
                    acc[f] = body[f]
            save_config(cfg)
            _CRED_CACHE.pop(norm(acc.get("dataDir") or ""), None)
            return self._json({"ok": True, "msg": "已保存"})

        if path == "/api/add":
            nid = body.get("id") or f"acc{len(cfg['accounts']) + 1}"
            if nid in by_id:
                return self._json({"ok": False, "msg": "ID 已存在"})
            cfg["accounts"].append({
                "id": nid,
                "name": body.get("name") or f"账号 {len(cfg['accounts']) + 1}",
                "note": body.get("note") or "",
                "dataDir": body.get("dataDir") or os.path.join(
                    os.environ.get("LOCALAPPDATA", ""), f"TraeCN-{nid}"),
            })
            save_config(cfg)
            return self._json({"ok": True, "msg": "已添加"})

        if path == "/api/remove":
            acc = by_id.get(body.get("id"))
            if not acc:
                return self._json({"ok": False, "msg": "账号不存在"}, 404)
            cfg["accounts"] = [a for a in cfg["accounts"] if a["id"] != acc["id"]]
            save_config(cfg)
            return self._json({"ok": True, "msg": "已移除（数据目录未删除）"})

        self._json({"ok": False, "msg": "not found"}, 404)


def free_port(start=8797):
    for p in range(start, start + 30):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", p))
                return p
            except OSError:
                continue
    return start


def main():
    os.makedirs(CONFIG_DIR, exist_ok=True)
    load_config()
    port = free_port()
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    url = f"http://127.0.0.1:{port}/"
    print(f"Trae 账号中心已启动：{url}")
    print(f"配置：{CONFIG_PATH}")
    if "--no-browser" not in sys.argv:
        threading.Timer(0.8, lambda: webbrowser.open(url)).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
