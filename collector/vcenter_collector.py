#!/usr/bin/env python3
"""
vCenter collector — lấy CPU / RAM / Network / Disk của mọi VM từ một hoặc nhiều vCenter (nhiều site)
và đẩy vào VM Monitor Portal theo lô. Không cần cài agent trong VM.

Cài đặt:   pip install pyvmomi
Chạy:      python vcenter_collector.py                     (đọc config.json, mục "vcenters")
Thử:       python vcenter_collector.py --once --dry-run    (in 3 VM mỗi vCenter ra màn hình, không gửi)

Mật khẩu mỗi vCenter lấy theo thứ tự:
  biến môi trường VCENTER_PASSWORD_<SITE>  (vd VCENTER_PASSWORD_SITE_A; site "auto" dùng host, vd VCENTER_PASSWORD_10_10_0_10)
  -> VCENTER_PASSWORD (dùng chung) -> "password" trong config.json -> hỏi khi chạy.

Dung lượng ổ chính xác như `df` (VM Linux): bật "guestOps" trong từng vCenter, xem guest_df.py.
Mật khẩu tài khoản HĐH: VCENTER_GUEST_PASSWORD_<SITE> -> VCENTER_GUEST_PASSWORD -> guestOps.password -> hỏi khi chạy.
RAM trong VM Windows: guestOps.winUser + mật khẩu VCENTER_GUEST_WIN_PASSWORD_<SITE> (hoặc guestOps.winPassword).
"""

import argparse
import fnmatch
import getpass
import json
import os
import re
import signal
import socket
import ssl
import sys
import threading
import time
import unicodedata
import urllib.parse
import urllib.request
from pathlib import Path

# phiên bản agent = bản phát hành của repo agent (web admin so với bản mới nhất để báo "Cần cập nhật")
AGENT_VERSION = "1.6.16"
# Chống treo: mỗi lệnh gọi vCenter chờ tối đa VC_TIMEOUT giây; luồng một vCenter kẹt quá STALL_SECONDS
# (hoặc chết bất thường) thì agent tự khởi động lại riêng luồng đó, các vCenter khác chạy tiếp.
VC_TIMEOUT = int(os.environ.get("VC_TIMEOUT") or 120)
STALL_SECONDS = int(os.environ.get("STALL_SECONDS") or 600)
# pyVmomi dò phiên bản vCenter bằng kết nối không có timeout: đặt timeout mặc định cho mọi socket của agent
socket.setdefaulttimeout(VC_TIMEOUT)

try:
    from pyVim.connect import SmartConnect, Disconnect
    from pyVmomi import vim, vmodl
except ImportError:
    sys.exit("Thiếu thư viện pyVmomi. Cài bằng:  pip install pyvmomi")
from guest_df import GuestDiskReader
from proxmox_collector import ProxmoxCollector, clean_mounts

COUNTERS = {
    "cpu": "cpu.usage.average",            # đơn vị 1/100 %
    "mem": "mem.usage.average",            # đơn vị 1/100 %
    "rx": "net.received.average",          # KBps
    "tx": "net.transmitted.average",       # KBps
    "rd": "disk.read.average",             # KBps
    "wr": "disk.write.average",            # KBps
}
# Disk I/O của VM theo từng ổ ảo (scsi0:0, nvme0:1…), cộng lại thành tổng. disk.read/write của VM chỉ có số
# khi đĩa nằm trên datastore dạng khối (VMFS); VM trên vSAN / NFS báo 0, nên với VM ưu tiên virtualDisk.
VM_DISK_COUNTERS = {
    "vrd": "virtualDisk.read.average",     # KBps, mỗi instance là một ổ ảo
    "vwr": "virtualDisk.write.average",    # KBps
}
VM_PROPS = [
    "name", "runtime.powerState", "runtime.host", "config.hardware.numCPU", "config.hardware.memoryMB",
    "config.guestFullName", "guest.guestFullName", "guest.hostName", "guest.ipAddress", "guest.disk",
    "summary.quickStats.overallCpuUsage", "summary.quickStats.guestMemoryUsage",
    "summary.quickStats.uptimeSeconds", "summary.runtime.maxCpuUsage", "summary.storage.committed",
    "guest.toolsRunningStatus", "guest.guestFamily",
    "parent", "config.annotation", "customValue", "resourcePool",
]
TOPOLOGY_REFRESH = 600  # giây
HOST_PROPS = [
    "name", "runtime.connectionState", "runtime.powerState", "runtime.inMaintenanceMode", "summary.overallStatus",
    "summary.quickStats.overallCpuUsage", "summary.quickStats.overallMemoryUsage", "summary.quickStats.uptime",
    "summary.hardware.cpuMhz", "summary.hardware.numCpuCores", "summary.hardware.numCpuThreads", "summary.hardware.memorySize",
    "summary.hardware.vendor", "summary.hardware.model", "summary.config.product.fullName", "summary.managementServerIp",
]
DS_PROPS = ["name", "summary.capacity", "summary.freeSpace", "summary.uncommitted", "summary.type", "summary.accessible",
            "summary.maintenanceMode", "host", "vm"]


LOG_FILE = Path(os.environ.get("COLLECTOR_LOG") or Path(__file__).with_name("data") / "collector.log")
_log_lock = threading.Lock()


_ASCII = str.maketrans({"đ": "d", "Đ": "D", "—": "-", "–": "-", "…": "...", "→": "->", "✓": "OK", "⚠": "!"})


def plain(s):
    """Log không dấu (dễ đọc trên mọi terminal / grep), chữ cái đầu in hoa."""
    s = unicodedata.normalize("NFD", str(s).translate(_ASCII))
    s = "".join(ch for ch in s if not unicodedata.combining(ch))
    return s[:1].upper() + s[1:]


def log(site, msg):
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] [{plain(site)}] {plain(msg)}"
    print(line, flush=True)
    with _log_lock:  # ghi thêm ra data/collector.log (xoay vòng khi > 5 MB)
        try:
            LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
            if LOG_FILE.exists() and LOG_FILE.stat().st_size > 5 * 1024 * 1024:
                # collector.log -> .log.1 -> .log.2 -> .log.3 (cũ nhất bị xoá)
                for i in (2, 1):
                    old = LOG_FILE.with_suffix(f".log.{i}")
                    if old.exists():
                        old.replace(LOG_FILE.with_suffix(f".log.{i + 1}"))
                LOG_FILE.replace(LOG_FILE.with_suffix(".log.1"))
            with open(LOG_FILE, "a", encoding="utf-8") as f:
                print(line, file=f)
        except OSError:
            pass


# ---------- cập nhật agent từ web admin ----------
# Web admin giao yêu cầu "cập nhật lên vX" trong /api/v1/collector/config. Agent (quyền thấp) chỉ ghi file yêu cầu;
# vm-monitor-agent-update.path (root, setup.sh cài) thấy file thì tải bản phát hành từ repo agent và cài,
# kết quả ghi ở status.json (root). Agent đọc status.json để báo tiến trình về web.
UPD_DOCKER = str(Path(__file__).resolve().parent) == "/app"  # image Docker của agent đặt mã ở /app
UPD_REQUEST = os.environ.get("VMMON_UPDATE_REQUEST") or ("/app/data/update-request" if UPD_DOCKER else "/var/lib/vm-monitor-agent/update-request")
UPD_STATUS = os.environ.get("VMMON_UPDATE_STATUS") or ("/app/update/status.json" if UPD_DOCKER else "/var/lib/vm-monitor-agent-update/status.json")
_UPD_TAG = re.compile(r"^v\d{1,3}\.\d{1,3}\.\d{1,4}$")
_UPD_ID = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
_RES1 = r"(web|influx|[a-z0-9][a-z0-9-]{0,39}) [0-9]{3,5}m [0-9]{1,2}(\.[0-9]{1,2})?"
_UPD_RES = re.compile(r"^" + _RES1 + r"(," + _RES1 + r"){0,9}$")  # doi gioi han container: "web 768m 1.5" (1.6.13+: nhieu container, cach nhau dau phay)
_UPD_DIR = re.compile(r"^/(opt|home|srv)(/[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}){1,4}$")  # chuyen thu muc agent: chi cac thu muc nay
# quan ly tu web (1.5.6+): khoi dong lai / dung / chay / xem log tung container / service cua agent, go agent, doi kieu cai,
# xuat cau hinh de chuyen sang may khac, may cu tu go khi may moi da chay
_UPD_CTL = re.compile(r"^((restart|stop|start|logs) (vm-monitor-agent(-[a-z0-9][a-z0-9-]{0,39})?|vm-monitor-influx-agent|vm-monitor-collector)|restart all)$")
_UPD_UNINST = re.compile(r"^(portal|influx|all) (keep|purge)$")
_UPD_SWITCH = re.compile(r"^(portal|influx) (docker|service)$")
AGENT_ID = os.environ.get("VMMON_AGENT_ID", "").strip()[:40]  # setup.sh ghi khi cai: phan biet may cu / may moi khi chuyen collector
UPD_DIR_ST = os.path.dirname(UPD_STATUS)
BUNDLE_FILE = os.path.join(os.path.dirname(UPD_REQUEST), "bundle.json")  # bo cap nhat xuat cau hinh (chuyen sang may khac)


def update_status():
    """{"canUpdate": bool, "update": {...}} gửi kèm trạng thái: máy có bộ cập nhật chưa, lần cập nhật gần nhất ra sao."""
    try:
        with open(UPD_STATUS, encoding="utf-8") as f:
            s = json.load(f)
    except FileNotFoundError:
        return {"canUpdate": False}
    except Exception:
        return {"canUpdate": True}
    out = {"canUpdate": True, "update": {k: str(s.get(k) or "")[:300] for k in ("state", "tag", "id", "from", "message", "at")}}
    return {**out, **mgmt_status(str(s.get("id") or ""))}


def _json_file(p, max_age):
    try:
        if time.time() - os.path.getmtime(p) > max_age:
            return None
        with open(p, encoding="utf-8", errors="replace") as f:
            return json.load(f)
    except Exception:
        return None


def mgmt_status(cur_id=""):
    """Gui kem trang thai: ma may agent, da san sang chua, danh sach container / service (bo cap nhat ghi 30 giay 1 lan),
    log vua lay theo yeu cau tu web."""
    o = {"agentId": AGENT_ID, "ready": _READY["done"]}
    inv = _json_file(os.path.join(UPD_DIR_ST, "containers.json"), 180)
    if isinstance(inv, dict) and isinstance(inv.get("items"), list):
        o["containers"] = inv["items"][:40]
        o["containersAt"] = inv.get("at")
    lg = _json_file(os.path.join(UPD_DIR_ST, "logs.json"), 600)
    if isinstance(lg, dict) and cur_id and lg.get("id") == cur_id:
        o["logs"] = {"id": cur_id, "target": str(lg.get("target") or "")[:80], "at": lg.get("at"), "text": str(lg.get("text") or "")[-40000:]}
    return o


def upload_bundle(http, name):
    """Bo cap nhat da xuat cau hinh (web bam Chuyen sang server khac): gui len web roi xoa file."""
    try:
        if not os.path.exists(BUNDLE_FILE):
            return
        with open(BUNDLE_FILE, encoding="utf-8") as f:
            b = json.load(f)
        http("POST", "/api/v1/collector/bundle", {"collector": name, "agentId": AGENT_ID, "bundle": b})
        os.remove(BUNDLE_FILE)
        log("update", "Da gui cau hinh agent len web admin (de cai sang may moi)")
    except Exception as e:
        log("update", f"Chua gui duoc cau hinh len web admin: {type(e).__name__}: {e}")


# ---------- tai nguyen container (bao len web: RAM / CPU dang dung so voi gioi han) ----------
_CPU_PREV = [0.0, 0.0]  # (thoi diem, giay CPU da dung)


def _read(p):
    try:
        with open(p, encoding="utf-8") as f:
            return f.read().strip()
    except Exception:
        return ""


def _num(s):
    try:
        return int(s)
    except Exception:
        return 0


def container_stats():
    """{"docker": True, memUsed, memLimit, memPeak, cpuLimit, cpuPct, pids, pidsLimit} doc tu cgroup cua chinh container.
    Chay service (khong Docker): {"docker": False}. memLimit / cpuLimit = 0: khong gioi han."""
    if not os.path.exists("/.dockerenv"):
        return {"docker": False}
    g = "/sys/fs/cgroup"
    out = {"docker": True}
    if os.path.exists(g + "/memory.current"):  # cgroup v2
        cur = _num(_read(g + "/memory.current"))
        stat = dict(x.split() for x in _read(g + "/memory.stat").splitlines() if len(x.split()) == 2)
        out["memUsed"] = max(0, cur - _num(stat.get("inactive_file", "0")))  # giong "docker stats"
        mx = _read(g + "/memory.max")
        out["memLimit"] = 0 if mx in ("", "max") else _num(mx)
        out["memPeak"] = _num(_read(g + "/memory.peak"))
        q = _read(g + "/cpu.max").split()
        out["cpuLimit"] = round(_num(q[0]) / _num(q[1]), 2) if len(q) == 2 and q[0] != "max" and _num(q[1]) else 0
        usage = _num(dict(x.split() for x in _read(g + "/cpu.stat").splitlines() if len(x.split()) == 2).get("usage_usec", "0")) / 1e6
        out["pids"], pm = _num(_read(g + "/pids.current")), _read(g + "/pids.max")
        out["pidsLimit"] = 0 if pm in ("", "max") else _num(pm)
    else:  # cgroup v1
        cur = _num(_read(g + "/memory/memory.usage_in_bytes"))
        stat = dict(x.split() for x in _read(g + "/memory/memory.stat").splitlines() if len(x.split()) == 2)
        out["memUsed"] = max(0, cur - _num(stat.get("total_inactive_file", "0")))
        lim = _num(_read(g + "/memory/memory.limit_in_bytes"))
        out["memLimit"] = 0 if lim <= 0 or lim >= 1 << 60 else lim
        out["memPeak"] = _num(_read(g + "/memory/memory.max_usage_in_bytes"))
        qu, pe = _num(_read(g + "/cpu/cpu.cfs_quota_us") or "-1"), _num(_read(g + "/cpu/cpu.cfs_period_us"))
        out["cpuLimit"] = round(qu / pe, 2) if qu > 0 and pe else 0
        usage = _num(_read(g + "/cpuacct/cpuacct.usage")) / 1e9
        out["pids"], pm = _num(_read(g + "/pids/pids.current")), _read(g + "/pids/pids.max")
        out["pidsLimit"] = 0 if pm in ("", "max") else _num(pm)
    now = time.time()
    if _CPU_PREV[0] and usage >= _CPU_PREV[1] and now > _CPU_PREV[0]:
        cores = (usage - _CPU_PREV[1]) / (now - _CPU_PREV[0])  # so nhan dang dung (trung binh tu lan bao truoc)
        out["cpuUsed"] = round(cores, 3)
    _CPU_PREV[0], _CPU_PREV[1] = now, usage
    out["cpuCount"] = os.cpu_count() or 0
    return out


def safe_container_stats():
    try:
        return container_stats()
    except Exception as e:
        return {"docker": os.path.exists("/.dockerenv"), "error": f"{type(e).__name__}: {e}"[:200]}


# Tach moi vCenter / Proxmox 1 container (setup.sh --split): container chinh bo qua VMMON_SKIP,
# moi container rieng chi doc VMMON_ONLY va bao trang thai kem VMMON_INSTANCE (web gop theo API key).
SPLIT_ONLY = {x for x in os.environ.get("VMMON_ONLY", "").split(",") if x.strip()}
SPLIT_SKIP = {x for x in os.environ.get("VMMON_SKIP", "").split(",") if x.strip()}
SPLIT_INSTANCE = re.sub(r"[^a-z0-9-]", "", os.environ.get("VMMON_INSTANCE", "").lower())[:40]


SLUG_RESERVED = {"next", "influx", "web", "portal", "collector"}  # ten container da dung: vm-monitor-agent-next ...


def split_slug(vid, host=""):
    """Ten container rieng vm-monitor-agent-<ten> (1.5.9+): theo dia chi vCenter / Proxmox - pool16.example.lan -> pool16,
    IP 10.20.0.10 -> 10-20-0-10. Khong dat duoc (trung ten da dung, dia chi la) -> vc-<id> nhu ban cu."""
    h = re.sub(r"^[a-z]+://", "", str(host or "").strip().lower()).split("/")[0]
    m = re.match(r"^(\d{1,3}(?:\.\d{1,3}){3})(?::\d+)?$", h)
    s = m.group(1) if m else h if h.count(":") > 1 else h.split(".")[0].split(":")[0]
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")[:40].strip("-")
    if s and s not in SLUG_RESERVED and re.match(r"^[a-z0-9][a-z0-9-]{0,39}$", s):
        return s
    s = re.sub(r"[^a-z0-9]+", "-", str(vid).lower()).strip("-")[:37] or "x"
    return s if s.startswith("vc-") else "vc-" + s


def split_keep(vid):
    return (not SPLIT_ONLY or vid in SPLIT_ONLY) and vid not in SPLIT_SKIP


# setup.sh --upgrade (Docker): container tam "<ten>-next" chay ban moi song song voi ban cu, bao VMMON_READY khi da day du lieu
# -> moi thay container chinh, khong mat diem du lieu. Container tam khong nhan yeu cau cap nhat / doi gioi han.
ROLLING = os.environ.get("VMMON_ROLLING") == "1"
_READY = {"done": False, "at": time.time()}


def mark_ready(statuses, extra_ok=True):
    """In VMMON_READY (1 lan) khi moi vCenter / Proxmox da xong vong doc dau tien (khong con 'connecting') va da gui duoc."""
    if _READY["done"] or not extra_ok or time.time() - _READY["at"] < 5:
        return
    if any((s or {}).get("state") == "connecting" for s in statuses):
        return
    _READY["done"] = True
    print(f"VMMON_READY agent {AGENT_VERSION}: {len(statuses)} vCenter / Proxmox da doc + gui xong vong dau", flush=True)


def handle_update(cfg):
    """Web admin yêu cầu cập nhật agent: ghi file yêu cầu (một lần cho mỗi yêu cầu)."""
    if ROLLING:
        return
    u = (cfg or {}).get("update") or {}
    tag, rid, move = str(u.get("tag") or ""), str(u.get("id") or ""), str(u.get("move") or "").rstrip("/")
    res, split = str(u.get("res") or ""), str(u.get("split") or "")
    ctl, uninst, switch = str(u.get("ctl") or ""), str(u.get("uninstall") or ""), str(u.get("switch") or "")
    export, retire = bool(u.get("export")), str(u.get("retire") or "")
    mg = ""
    if retire:  # chuyen collector xong: chi may cu (dung ma may) tu go
        if not AGENT_ID or retire != AGENT_ID or not _UPD_ID.match(rid):
            return
        mg = f"retire {rid}"
    elif ctl:
        if not _UPD_ID.match(rid) or not _UPD_CTL.match(ctl):
            return
        a, t = ctl.split(" ", 1)
        mg = f"logs {rid} {t} 200" if a == "logs" else f"ctl {rid} {a} {t}"
    elif uninst:
        if not _UPD_ID.match(rid) or not _UPD_UNINST.match(uninst):
            return
        mg = f"uninstall {rid} {uninst}"
    elif switch:
        if not _UPD_ID.match(rid) or not _UPD_SWITCH.match(switch):
            return
        mg = f"switch {rid} {switch}"
    elif export:
        if not _UPD_ID.match(rid):
            return
        mg = f"export {rid}"
    if mg:
        pass
    elif split:
        if not _UPD_ID.match(rid) or split not in ("on", "off"):
            return
    elif res:
        if not _UPD_ID.match(rid) or not _UPD_RES.match(res):
            return
    elif not _UPD_ID.match(rid) or (move and (len(move) > 200 or not _UPD_DIR.match(move))) or (not move and not _UPD_TAG.match(tag)):
        return
    st = update_status()
    if not st["canUpdate"] or (st.get("update") or {}).get("id") == rid:
        return  # chưa cài bộ cập nhật, hoặc yêu cầu này đã xử lý
    line = f"{mg}\n" if mg else f"split {rid} {split}\n" if split else f"res {rid} {res.replace(' ', ':')}\n" if "," in res else f"res {rid} {res}\n" if res else f"move {rid} {move}\n" if move else f"{tag} {rid}\n"
    try:
        with open(UPD_REQUEST, encoding="utf-8") as f:
            if f.read() == line:
                return  # đang chờ bộ cập nhật nhận
    except OSError:
        pass
    try:
        tmp = UPD_REQUEST + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(line)
        os.replace(tmp, UPD_REQUEST)
        log("update", f"Web admin yeu cau: {mg} - da chuyen cho bo cap nhat" if mg
            else f"Web admin yeu cau {'tach moi vCenter 1 container' if split == 'on' else 'gop lai 1 container'} - da chuyen cho bo cap nhat" if split
            else f"Web admin yeu cau doi gioi han container ({res}) - da chuyen cho bo cap nhat" if res
            else f"Web admin yêu cầu chuyển thư mục agent sang {move} — đã chuyển cho bộ cập nhật" if move
            else f"Web admin yêu cầu cập nhật agent lên {tag} — đã chuyển cho bộ cập nhật")
    except OSError as e:
        log("update", f"Không ghi được yêu cầu cập nhật ({UPD_REQUEST}): {e}")


def portal_ctx():
    """SSL khi gọi portal: MONITOR_INSECURE=1 bỏ kiểm tra chứng chỉ (portal dùng chứng chỉ tự ký)."""
    if os.environ.get("MONITOR_INSECURE", "").lower() in ("1", "true", "yes"):
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    return None


def env_key(s):
    return re.sub(r"[^A-Za-z0-9]", "_", s).upper()


def read_local(path):
    data = {}
    if Path(path).exists():
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    common = data.get("collector", {})
    portal = os.environ.get("MONITOR_SERVER") or common.get("portal") or f"http://localhost:{data.get('port', 3000)}"
    token = os.environ.get("MONITOR_TOKEN") or common.get("token") or ""
    vcs = data.get("vcenters") or ([data["vcenter"]] if data.get("vcenter") else [])
    return vcs, portal, token


def normalize_vc(vc, portal, token):
    """vCenter (từ config.json hoặc từ portal) -> cấu hình chạy. Mật khẩu: portal -> biến môi trường."""
    c = {
        "site": "auto", "port": 443, "insecure": True, "interval": 20,
        "include": ["*"], "exclude": ["vCLS-*"], "prefix": "", "sendPoweredOff": True,
        **vc,
    }
    if c.get("type") == "proxmox" and not vc.get("port"):
        c["port"] = 8006
    c["portal"], c["token"] = portal, token
    label = c["site"] if c["site"] != "auto" else c["host"]
    c["label"] = label
    c.setdefault("id", "vc-" + "".join(ch if ch.isalnum() else "-" for ch in str(c["host"]).lower()))
    c["password"] = (vc.get("password") or os.environ.get(f"VCENTER_PASSWORD_{env_key(label)}")
                     or os.environ.get("VCENTER_PASSWORD") or "")
    c["skip"] = bool(os.environ.get(f"VCENTER_SKIP_{env_key(label)}")) and not vc.get("password")
    g = dict(c.get("guestOps") or {})
    if c.get("type") == "proxmox":
        g = {}
    if g.get("enabled") and not (os.environ.get(f"VCENTER_GUEST_SKIP_{env_key(label)}") and not g.get("password")):
        g = {"intervalMinutes": 15, "concurrency": 8, "timeout": 30, "include": ["*"], "exclude": [], **g}
        g["intervalSeconds"] = float(g.get("intervalSeconds") or g["intervalMinutes"] * 60)
        g["password"] = (g.get("password") or os.environ.get(f"VCENTER_GUEST_PASSWORD_{env_key(label)}")
                         or os.environ.get("VCENTER_GUEST_PASSWORD") or "")
        g["winPassword"] = (g.get("winPassword") or os.environ.get(f"VCENTER_GUEST_WIN_PASSWORD_{env_key(label)}") or "") if g.get("winUser") else ""
        c["guestOps"] = g if (g["password"] or g["winPassword"]) else None
    else:
        c["guestOps"] = None
    return c


def load_config(path):
    vcs, portal, token = read_local(path)
    return [c for c in (normalize_vc(v, portal, token) for v in vcs if v.get("enabled") is not False) if not c["skip"]]


def retrieve(content, container, obj_type, props):
    """Lấy thuộc tính của mọi object kiểu obj_type dưới container bằng 1 lần PropertyCollector."""
    view = content.viewManager.CreateContainerView(container, [obj_type], True)
    try:
        PC = vmodl.query.PropertyCollector
        spec = PC.FilterSpec(
            objectSet=[PC.ObjectSpec(obj=view, skip=True, selectSet=[
                PC.TraversalSpec(name="traverseView", path="view", skip=False, type=vim.view.ContainerView)])],
            propSet=[PC.PropertySpec(type=obj_type, pathSet=props)],
        )
        result = []
        res = content.propertyCollector.RetrievePropertiesEx([spec], PC.RetrieveOptions(maxObjects=1000))
        while res:
            for obj in res.objects:
                d = {p.name: p.val for p in obj.propSet}
                d["_obj"] = obj.obj
                result.append(d)
            res = content.propertyCollector.ContinueRetrievePropertiesEx(res.token) if res.token else None
        return result
    finally:
        view.Destroy()


class Collector:
    def __init__(self, cfg):
        self.cfg = cfg
        self.label = cfg["site"] if cfg["site"] != "auto" else cfg["host"]
        self.si = None
        self.counter_ids = {}
        self.hosts = {}          # host moId -> {name, cluster, datacenter}
        self.folders = {}        # folder moId -> (name, parent moId hoặc None nếu là thư mục gốc "vm")
        self.fields = {}         # custom attribute key -> tên
        self.pools = {}          # resource pool moId -> tên
        self.tags = {}           # vm moId -> ["Category:Tag", ...]
        self.tags_error = ""
        self.topology_at = 0
        self.guest = None        # GuestDiskReader khi bật guestOps
        self.stop = threading.Event()
        self.status = {"id": cfg.get("id"), "host": cfg["host"], "label": self.label, "state": "connecting",
                       "message": "Đang kết nối", "vms": 0, "running": 0, "sent": 0, "failed": 0, "lastCycle": 0}

    def set_status(self, state, message="", **kw):
        self.status.update(state=state, message=message, **kw)
        if self.guest and self.guest.last_stats:
            self.status["guest"] = self.guest.last_stats

    # ---------- kết nối ----------
    def connect(self):
        ctx = ssl.create_default_context()
        if self.cfg["insecure"]:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        self.si = SmartConnect(host=self.cfg["host"], user=self.cfg["user"], pwd=self.cfg["password"],
                               port=int(self.cfg["port"]), sslContext=ctx, httpConnectionTimeout=VC_TIMEOUT)
        self.vc_version = self.si.content.about.fullName
        log(self.label, f"Đã kết nối {self.cfg['host']} — {self.vc_version}")
        pm = self.si.content.perfManager
        by_name = {f"{c.groupInfo.key}.{c.nameInfo.key}.{c.rollupType}": c.key for c in pm.perfCounter}
        self.counter_ids = {k: by_name[v] for k, v in COUNTERS.items() if v in by_name}
        self.vdisk_ids = {k: by_name[v] for k, v in VM_DISK_COUNTERS.items() if v in by_name}
        if len(self.vdisk_ids) < len(VM_DISK_COUNTERS):
            log(self.label, "Cảnh báo: thiếu counter virtualDisk.read/write.average, Disk I/O VM dùng disk.read/write")
        missing = set(COUNTERS) - set(self.counter_ids)
        if missing:
            log(self.label, f"Cảnh báo: thiếu counter {', '.join(COUNTERS[m] for m in missing)}")
        self.topology_at = 0
        g = self.cfg.get("guestOps")
        if g:
            old = self.guest
            self.guest = GuestDiskReader(self.si, g, self.cfg["host"], self.cfg["insecure"], lambda m: log(self.label, m))
            if old:  # giữ kết quả cũ khi kết nối lại
                self.guest.cache, self.guest.skip_until, self.guest.last_run = old.cache, old.skip_until, old.last_run
            kinds = ([f"Linux (df + RAM, tài khoản '{g['user']}')"] if g.get("password") else []) + \
                    ([f"Windows (RAM, tài khoản '{g['winUser']}')"] if g.get("winPassword") else [])
            log(self.label, f"Đọc trong VM: bật cho {' và '.join(kinds)}, mỗi {g['intervalSeconds']:.0f} giây")

    def disconnect(self):
        if self.si:
            try:
                Disconnect(self.si)
            except Exception:
                pass
            self.si = None

    # ---------- datacenter / cluster / host ----------
    def refresh_topology(self):
        content = self.si.content
        clusters = {c["_obj"]._moId: c.get("name", "") for c in retrieve(content, content.rootFolder, vim.ComputeResource, ["name"])}
        hosts = {}
        for dc in retrieve(content, content.rootFolder, vim.Datacenter, ["name"]):
            for h in retrieve(content, dc["_obj"], vim.HostSystem, ["name", "parent"]):
                parent = h.get("parent")
                cl = clusters.get(parent._moId, "") if parent is not None else ""
                hosts[h["_obj"]._moId] = {"name": h.get("name", ""), "cluster": cl if isinstance(parent, vim.ClusterComputeResource) else "", "datacenter": dc.get("name", "")}
        self.hosts = hosts
        self.topology_at = time.time()
        # thư mục VM, custom attribute, resource pool, vSphere tag (để nhận diện khách hàng)
        try:
            folders = {}
            for f in retrieve(content, content.rootFolder, vim.Folder, ["name", "parent", "childType"]):
                par = f.get("parent")
                # thư mục gốc "vm" của datacenter (cha là Datacenter) -> coi là gốc, không đưa vào đường dẫn
                root = par is not None and isinstance(par, vim.Datacenter)
                folders[f["_obj"]._moId] = (None if root else f.get("name", ""), None if root or par is None or not isinstance(par, vim.Folder) else par._moId)
            self.folders = folders
            self.fields = {f.key: f.name for f in (content.customFieldsManager.field or [])} if content.customFieldsManager else {}
            self.pools = {r["_obj"]._moId: r.get("name", "") for r in retrieve(content, content.rootFolder, vim.ResourcePool, ["name"])}
        except Exception as e:
            log(self.label, f"Không đọc được thư mục / custom attribute: {type(e).__name__}: {e}")
        self.refresh_tags()
        dcs = sorted({h["datacenter"] for h in hosts.values()})
        log(self.label, f"Topology: {len(dcs)} datacenter ({', '.join(dcs)}), {len(hosts)} host ESXi")

    def refresh_tags(self):
        """vSphere Tag qua vSphere Automation REST API (vCenter 7+: /api, cũ hơn: /rest)."""
        ctx = ssl.create_default_context()
        if self.cfg["insecure"]:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        base = f"https://{self.cfg['host']}:{self.cfg.get('port', 443)}"
        import base64

        def call(method, path, body=None, sid=None, basic=False):
            h = {"content-type": "application/json"}
            if sid:
                h["vmware-api-session-id"] = sid
            if basic:
                h["authorization"] = "Basic " + base64.b64encode(f"{self.cfg['user']}:{self.cfg['password']}".encode()).decode()
            req = urllib.request.Request(base + path, method=method, headers=h, data=json.dumps(body).encode() if body is not None else None)
            with urllib.request.urlopen(req, context=ctx, timeout=30) as r:
                raw = r.read()
                return json.loads(raw) if raw else None

        # vCenter 7+: /api/... trả thẳng dữ liệu. vCenter 6.x chỉ có /rest/com/vmware/cis/... và bọc kết quả trong {"value": ...}
        rest = False
        q = lambda s: urllib.parse.quote(str(s), safe=":")

        def get(path, body=None):
            if rest:
                r = call("POST" if body is not None else "GET", path, body, sid=sid)
                return r.get("value") if isinstance(r, dict) else r
            return call("POST" if body is not None else "GET", path, body, sid=sid)

        def ep(kind, x=None):  # đường dẫn theo kiểu API
            if kind == "assoc":
                return "/rest/com/vmware/cis/tagging/tag-association?~action=list-attached-objects-on-tags" if rest \
                    else "/api/cis/tagging/tag-association?action=list-attached-objects-on-tags"
            if rest:
                return f"/rest/com/vmware/cis/tagging/{kind}" + (f"/id:{q(x)}" if x is not None else "")
            return f"/api/cis/tagging/{kind}" + (f"/{q(x)}" if x is not None else "")

        sid = None
        try:
            try:
                sid = call("POST", "/api/session", basic=True)
            except urllib.error.HTTPError as e:
                if e.code not in (404, 405):
                    raise
                sid = None
            if not isinstance(sid, str):  # vCenter 6.x: không có /api (hoặc trả kiểu cũ) -> /rest
                rest = True
                r = call("POST", "/rest/com/vmware/cis/session", basic=True)
                sid = r.get("value") if isinstance(r, dict) else r
                if not isinstance(sid, str):
                    raise ValueError("vCenter không trả session id cho API tag")
            cats = {c: (get(ep("category", c)) or {}).get("name", c) for c in get(ep("category")) or []}
            tag_ids = get(ep("tag")) or []
            names = {}
            for t in tag_ids:
                d = get(ep("tag", t)) or {}
                names[t] = f"{cats.get(d.get('category_id'), '?')}:{d.get('name', t)}"
            tags = {}
            for i in range(0, len(tag_ids), 100):
                res = get(ep("assoc"), {"tag_ids": tag_ids[i:i + 100]}) or []
                for item in res:
                    for obj in item.get("object_ids", []):
                        if obj.get("type") == "VirtualMachine":
                            tags.setdefault(obj["id"], []).append(names.get(item.get("tag_id"), item.get("tag_id")))
            self.tags = tags
            if self.tags_error:
                log(self.label, "Đọc được vSphere Tag trở lại")
            self.tags_error = ""
            log(self.label, f"vSphere Tag: {len(tag_ids)} tag trong {len(cats)} category, gắn trên {len(tags)} VM")
        except Exception as e:
            msg = f"{type(e).__name__}: {getattr(e, 'reason', '') or e}"
            if msg != self.tags_error:
                log(self.label, f"Không đọc được vSphere Tag ({msg}) — bỏ qua phần tag")
            self.tags_error = msg
        finally:
            if sid:
                try:
                    call("DELETE", "/rest/com/vmware/cis/session" if rest else "/api/session", sid=sid)
                except Exception:
                    pass

    def folder_path(self, ref):
        parts, cur, guard = [], ref._moId if ref is not None else None, 0
        while cur and cur in self.folders and guard < 30:
            name, par = self.folders[cur]
            if name:
                parts.append(name)
            cur, guard = par, guard + 1
        return "/".join(reversed(parts))

    def wanted(self, name):
        return (any(fnmatch.fnmatch(name, p) for p in self.cfg["include"])
                and not any(fnmatch.fnmatch(name, p) for p in self.cfg["exclude"]))

    # ---------- số liệu hiệu năng realtime (20 giây) ----------
    def fetch_perf(self, vm_objs, vdisk=False):
        """Mẫu realtime mới nhất. vdisk=True (chỉ cho VM): thêm virtualDisk.* mọi instance, cộng thành vrd / vwr."""
        pm = self.si.content.perfManager
        metric_ids = [vim.PerformanceManager.MetricId(counterId=cid, instance="") for cid in self.counter_ids.values()]
        reverse = {cid: key for key, cid in self.counter_ids.items()}
        vd = getattr(self, "vdisk_ids", {}) if vdisk else {}
        metric_ids += [vim.PerformanceManager.MetricId(counterId=cid, instance="*") for cid in vd.values()]
        vreverse = {cid: key for key, cid in vd.items()}
        out = {}
        for i in range(0, len(vm_objs), 100):
            specs = [vim.PerformanceManager.QuerySpec(entity=o, metricId=metric_ids, intervalId=20, maxSample=1)
                     for o in vm_objs[i:i + 100]]
            try:
                results = pm.QueryPerf(querySpec=specs) or []
            except vmodl.fault.InvalidArgument as e:
                log(self.label, f"QueryPerf lỗi: {e.msg}")
                continue
            for r in results:
                vals = {}
                for s in r.value:
                    if not s.value:
                        continue
                    key = reverse.get(s.id.counterId)
                    if key and s.id.instance == "":
                        vals[key] = s.value[-1]
                    vkey = vreverse.get(s.id.counterId)
                    if vkey and s.id.instance and s.value[-1] > 0:
                        vals[vkey] = vals.get(vkey, 0) + s.value[-1]
                out[r.entity._moId] = vals
        return out

    # ---------- chuyển sang định dạng portal ----------
    def build(self, p, perf):
        mem_mb = p.get("config.hardware.memoryMB") or 0
        mem_total = mem_mb * 1024 * 1024
        power_state = str(p.get("runtime.powerState") or "")
        power = {"poweredOn": "on", "poweredOff": "off", "suspended": "suspended"}.get(power_state, "on")
        on = power == "on"

        if not on:
            cpu = mem_pct = 0
        elif "cpu" in perf:
            cpu = perf["cpu"] / 100
            mem_pct = perf["mem"] / 100 if "mem" in perf else 0
        else:
            max_mhz = p.get("summary.runtime.maxCpuUsage") or 0
            cpu = (p.get("summary.quickStats.overallCpuUsage") or 0) / max_mhz * 100 if max_mhz else 0
            mem_pct = 0
        if on and "mem" not in perf:
            mem_pct = (p.get("summary.quickStats.guestMemoryUsage") or 0) / mem_mb * 100 if mem_mb else 0

        mounts = []
        disk_source = "tools"
        g = self.cfg.get("guestOps")
        gm = self.guest.mounts_for(p["_obj"]._moId, max(g["intervalSeconds"] * 3, 120)) if self.guest and g else None
        gmem = self.guest.mem_for(p["_obj"]._moId, max(g["intervalSeconds"] * 3, 120)) if self.guest and g and on else None
        if gm:
            mounts, disk_source = gm, "guest"
        for d in ([] if gm else (p.get("guest.disk") or [])):
            if d.capacity:
                used = d.capacity - d.freeSpace
                mounts.append({"mount": d.diskPath, "total": d.capacity, "used": used,
                               "percent": round(used / d.capacity * 100, 1)})
        mounts = clean_mounts(mounts)
        d_total = sum(m["total"] for m in mounts)
        d_used = sum(m["used"] for m in mounts)
        d_avail = sum(m.get("avail", m["total"] - m["used"]) for m in mounts)
        d_pct = d_used / (d_used + d_avail) * 100 if gm and d_used + d_avail else (d_used / d_total * 100 if d_total else 0)

        host_ref = p.get("runtime.host")
        topo = self.hosts.get(host_ref._moId, {}) if host_ref is not None else {}
        dcs = {h["datacenter"] for h in self.hosts.values() if h.get("datacenter")}
        only_dc = next(iter(dcs)) if len(dcs) == 1 else ""
        site = self.cfg["site"] if self.cfg["site"] != "auto" else (topo.get("datacenter") or only_dc or self.cfg["host"])

        kb = lambda k: max(0, perf.get(k, 0)) * 1024 if on else 0
        # Disk I/O: lấy số lớn hơn giữa tổng virtualDisk (đúng cho vSAN / NFS) và disk.* (VMFS, RDM)
        if "vrd" in perf or "vwr" in perf:
            perf = {**perf, "rd": max(perf.get("rd", 0), perf.get("vrd", 0)), "wr": max(perf.get("wr", 0), perf.get("vwr", 0))}
        clamp = lambda x: max(0.0, min(100.0, round(x, 1)))
        return {
            "site": site,
            "name": self.cfg["prefix"] + p["name"],
            "hostname": p.get("guest.hostName") or p["name"],
            "ip": p.get("guest.ipAddress") or "",
            "os": p.get("guest.guestFullName") or p.get("config.guestFullName") or "",
            "cores": p.get("config.hardware.numCPU") or 0,
            "uptime": p.get("summary.quickStats.uptimeSeconds") or 0,
            "source": "vcenter",
            "power": power,
            "cluster": topo.get("cluster", ""),
            "esxiHost": topo.get("name", ""),
            "datacenter": topo.get("datacenter", "") or only_dc,
            "diskSource": disk_source,
            "vcenter": self.cfg["host"],
            "cpuMhz": (p.get("summary.quickStats.overallCpuUsage") or 0) if on else 0,
            "folder": self.folder_path(p.get("parent")),
            "notes": (p.get("config.annotation") or "")[:500],
            "attributes": {self.fields.get(cv.key, str(cv.key)): getattr(cv, "value", "") for cv in (p.get("customValue") or []) if getattr(cv, "value", "")},
            "tags": self.tags.get(p["_obj"]._moId, []),
            "resourcePool": self.pools.get(p["resourcePool"]._moId, "") if p.get("resourcePool") is not None else "",
            "cpu": {"percent": clamp(cpu)},
            "mem": ({"total": gmem["total"], "used": gmem["used"], "percent": clamp(gmem["percent"])} if gmem
                    else {"total": mem_total, "used": mem_total * clamp(mem_pct) / 100, "percent": clamp(mem_pct)}),
            "memSource": "guest" if gmem else "active",
            "disk": {"total": d_total, "used": d_used, "percent": clamp(d_pct),
                     "mounts": mounts, "readRate": kb("rd"), "writeRate": kb("wr")},
            "net": {"rxRate": kb("rx"), "txRate": kb("tx")},
        }

    def schedule_guest(self, on, dry_run):
        g = self.cfg.get("guestOps")
        if not self.guest or self.guest.running or time.time() - self.guest.last_run < g["intervalSeconds"]:
            return
        fams = ({"linuxGuest"} if g.get("password") else set()) | ({"windowsGuest"} if g.get("winPassword") else set())
        targets = [(p["_obj"]._moId, p["_obj"], p.get("name", ""), p.get("guest.guestFamily")) for p in on
                   if p.get("guest.guestFamily") in fams and p.get("guest.toolsRunningStatus") == "guestToolsRunning"
                   and any(fnmatch.fnmatch(p.get("name", ""), x) for x in g["include"])
                   and not any(fnmatch.fnmatch(p.get("name", ""), x) for x in g["exclude"])]
        if not targets:
            return
        nwin = sum(1 for t in targets if t[3] == "windowsGuest")
        log(self.label, f"Đọc trong VM: bắt đầu {len(targets) - nwin} VM Linux, {nwin} VM Windows (chạy nền)")
        if dry_run:  # chạy thử: đọc 3 VM, đợi xong để in kết quả
            self.guest.run_batch(targets[:3])
        else:
            threading.Thread(target=self.guest.run_batch, args=(targets,), daemon=True).start()

    # ---------- host ESXi + datastore ----------
    def site_for(self, topo):
        dcs = {h["datacenter"] for h in self.hosts.values() if h.get("datacenter")}
        only_dc = next(iter(dcs)) if len(dcs) == 1 else ""
        return self.cfg["site"] if self.cfg["site"] != "auto" else (topo.get("datacenter") or only_dc or self.cfg["host"])

    def collect_hosts(self, vms):
        content = self.si.content
        hosts = retrieve(content, content.rootFolder, vim.HostSystem, HOST_PROPS)
        vm_count, vm_on = {}, {}
        for p in vms:
            h = p.get("runtime.host")
            if h is None:
                continue
            vm_count[h._moId] = vm_count.get(h._moId, 0) + 1
            if p.get("runtime.powerState") == vim.VirtualMachinePowerState.poweredOn:
                vm_on[h._moId] = vm_on.get(h._moId, 0) + 1
        connected = [h["_obj"] for h in hosts if str(h.get("runtime.connectionState")) == "connected"]
        perf = self.fetch_perf(connected)
        out_hosts = []
        for h in hosts:
            moid = h["_obj"]._moId
            topo = self.hosts.get(moid, {})
            pf = perf.get(moid, {})
            mhz = (h.get("summary.hardware.cpuMhz") or 0) * (h.get("summary.hardware.numCpuCores") or 0)
            cpu_used = h.get("summary.quickStats.overallCpuUsage") or 0
            mem_total = h.get("summary.hardware.memorySize") or 0
            mem_used = (h.get("summary.quickStats.overallMemoryUsage") or 0) * 1024 * 1024
            conn = str(h.get("runtime.connectionState") or "")
            kb = lambda k: max(0, pf.get(k, 0)) * 1024
            out_hosts.append({
                "site": self.site_for(topo), "name": h.get("name", ""), "cluster": topo.get("cluster", ""),
                "datacenter": topo.get("datacenter", ""), "vcenter": self.cfg["host"],
                "connection": conn, "power": str(h.get("runtime.powerState") or ""),
                "maintenance": bool(h.get("runtime.inMaintenanceMode")), "health": str(h.get("summary.overallStatus") or ""),
                "cpu": round(cpu_used / mhz * 100, 1) if mhz else 0, "cpuUsedMhz": cpu_used, "cpuTotalMhz": mhz,
                "cores": h.get("summary.hardware.numCpuCores") or 0, "threads": h.get("summary.hardware.numCpuThreads") or 0,
                "mem": round(mem_used / mem_total * 100, 1) if mem_total else 0, "memUsed": mem_used, "memTotal": mem_total,
                "rx": kb("rx"), "tx": kb("tx"), "rd": kb("rd"), "wr": kb("wr"),
                "uptime": h.get("summary.quickStats.uptime") or 0, "version": h.get("summary.config.product.fullName") or "",
                "vendor": h.get("summary.hardware.vendor") or "", "model": h.get("summary.hardware.model") or "",
                "vms": vm_count.get(moid, 0), "vmsRunning": vm_on.get(moid, 0),
            })
        out_ds = []
        for d in retrieve(content, content.rootFolder, vim.Datastore, DS_PROPS):
            mounts = [m.key._moId for m in (d.get("host") or []) if getattr(m, "key", None) is not None]
            topo = next((self.hosts[m] for m in mounts if m in self.hosts), {})
            cap = d.get("summary.capacity") or 0
            free = d.get("summary.freeSpace") or 0
            uncommitted = d.get("summary.uncommitted") or 0
            out_ds.append({
                "site": self.site_for(topo), "name": d.get("name", ""), "datacenter": topo.get("datacenter", ""), "vcenter": self.cfg["host"],
                "type": d.get("summary.type") or "", "accessible": bool(d.get("summary.accessible")),
                "maintenance": str(d.get("summary.maintenanceMode") or ""),
                "capacity": cap, "free": free, "used": cap - free,
                "percent": round((cap - free) / cap * 100, 1) if cap else 0,
                "provisioned": cap - free + uncommitted, "hosts": len(mounts), "vms": len(d.get("vm") or []),
                "hostNames": sorted({self.hosts[m]["name"] for m in mounts if m in self.hosts})[:50],
            })
        self.send_hosts({"hosts": out_hosts, "datastores": out_ds})
        self.status["hosts"] = len(out_hosts)
        self.status["datastores"] = len(out_ds)

    def send_hosts(self, body):
        """Gửi host ESXi + datastore về portal (influx_agent.py ghi đè để ghi thẳng InfluxDB)."""
        headers = {"content-type": "application/json"}
        if self.cfg.get("token"):
            headers["authorization"] = f"Bearer {self.cfg['token']}"
        req = urllib.request.Request(self.cfg["portal"].rstrip("/") + "/api/v1/hosts/report", method="POST", headers=headers,
                                     data=json.dumps(body).encode())
        with urllib.request.urlopen(req, context=portal_ctx(), timeout=30) as r:
            r.read()

    def post(self, batch):
        headers = {"content-type": "application/json"}
        if self.cfg.get("token"):
            headers["authorization"] = f"Bearer {self.cfg['token']}"
        req = urllib.request.Request(self.cfg["portal"].rstrip("/") + "/api/v1/report",
                                     data=json.dumps(batch).encode(), headers=headers, method="POST")
        with urllib.request.urlopen(req, context=portal_ctx(), timeout=30) as r:
            return json.loads(r.read() or b"{}").get("accepted", len(batch))

    def cycle(self, dry_run=False):
        if time.time() - self.topology_at > TOPOLOGY_REFRESH:
            self.refresh_topology()
        content = self.si.content
        vms = [p for p in retrieve(content, content.rootFolder, vim.VirtualMachine, VM_PROPS)
               if self.wanted(p.get("name", "")) and not (p.get("name", "").startswith("vCLS"))]
        on = [p for p in vms if p.get("runtime.powerState") == vim.VirtualMachinePowerState.poweredOn]
        self.schedule_guest(on, dry_run)
        perf = self.fetch_perf([p["_obj"] for p in on], vdisk=True)
        payloads = [self.build(p, perf.get(p["_obj"]._moId, {})) for p in vms
                    if self.cfg["sendPoweredOff"] or p.get("runtime.powerState") == vim.VirtualMachinePowerState.poweredOn]
        if dry_run:
            for x in payloads[:3]:
                print(json.dumps(x, ensure_ascii=False))
            log(self.label, f"[dry-run] {len(vms)} VM ({len(on)} đang chạy), sites: {sorted({x['site'] for x in payloads})}")
            return
        sent = failed = 0
        for i in range(0, len(payloads), 500):
            chunk = payloads[i:i + 500]
            try:
                sent += self.post(chunk)
            except Exception as e:
                failed += len(chunk)
                log(self.label, f"Không gửi được tới portal {self.cfg['portal']}: {e}")
        log(self.label, f"{len(vms)} VM ({len(on)} đang chạy) — gửi {sent}, lỗi {failed}")
        try:
            self.collect_hosts(vms)
        except Exception as e:
            log(self.label, f"Không lấy / gửi được số liệu host ESXi: {type(e).__name__}: {e}")
        self.set_status("ok" if not failed else "portal_error",
                        "" if not failed else f"Không gửi được tới portal ({failed} VM)",
                        vms=len(vms), running=len(on), sent=sent, failed=failed, lastCycle=int(time.time() * 1000),
                        datacenters=sorted({h["datacenter"] for h in self.hosts.values() if h.get("datacenter")}),
                        version=getattr(self, "vc_version", ""))

    def run(self, once=False, dry_run=False):
        backoff = 5
        if not self.cfg.get("password"):
            self.set_status("no_password", "Chưa có mật khẩu vCenter — nhập trong trang Cài đặt")
            return
        while not self.stop.is_set():
            started = self.busy_since = time.time()
            try:
                if self.si is None:
                    self.set_status("connecting", "Đang kết nối")
                    self.connect()
                self.cycle(dry_run)
                backoff = 5
            except vim.fault.InvalidLogin:
                log(self.label, "Sai tài khoản hoặc mật khẩu vCenter — dừng, chờ cập nhật mật khẩu")
                self.set_status("auth_failed", "Sai tài khoản hoặc mật khẩu vCenter")
                return
            except Exception as e:
                log(self.label, f"Lỗi ({type(e).__name__}: {e}) — thử lại sau {backoff}s")
                self.set_status("error", f"{type(e).__name__}: {e}"[:300])
                self.disconnect()
                if once:
                    return
                self.busy_since = 0
                self.stop.wait(backoff)
                backoff = min(backoff * 2, 300)
                continue
            if once:
                break
            self.busy_since = 0
            self.stop.wait(max(1, self.cfg["interval"] - (time.time() - started)))
        self.disconnect()


def make_collector(c):
    return ProxmoxCollector(c, log, portal_ctx) if c.get("type") == "proxmox" else Collector(c)


class Manager:
    """Lấy danh sách vCenter từ portal (trang Cài đặt), chạy / dừng / khởi động lại từng collector, báo trạng thái."""

    def __init__(self, local_path):
        self.local_path = local_path
        _, self.portal, self.token = read_local(local_path)
        try:
            with open(local_path, encoding="utf-8") as f:
                common = json.load(f).get("collector", {})
        except Exception:
            common = {}
        import socket
        self.hostname = os.environ.get("VMMON_HOST", "").strip()[:100] or socket.gethostname()
        self.name = os.environ.get("COLLECTOR_NAME") or common.get("name") or self.hostname
        self.running = {}   # id -> (Collector, Thread, signature)
        self.extra = {}     # id -> status cho vCenter không chạy (tắt / thiếu mật khẩu)

    def http(self, method, path, body=None):
        headers = {"content-type": "application/json"}
        if self.token:
            headers["authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(self.portal.rstrip("/") + path, method=method, headers=headers,
                                     data=json.dumps(body).encode() if body is not None else None)
        with urllib.request.urlopen(req, context=portal_ctx(), timeout=15) as r:
            return json.loads(r.read() or b"{}")

    @staticmethod
    def signature(c):
        keys = ["type", "host", "port", "user", "password", "site", "insecure", "interval", "include", "exclude", "prefix", "sendPoweredOff", "guestOps"]
        return json.dumps({k: c.get(k) for k in keys}, sort_keys=True, default=str)

    def apply(self, raw_vcs):
        wanted = {}
        self.extra = {}
        for vc in raw_vcs:
            if not split_keep(str(vc.get("id") or "")):
                continue  # vCenter nay do container khac doc (setup.sh --split)
            c = normalize_vc(vc, self.portal, self.token)
            if vc.get("enabled") is False:
                self.extra[c["id"]] = {"id": c["id"], "host": c["host"], "label": c["label"], "state": "disabled", "message": "Đã tắt"}
                continue
            if c["skip"] or not c["password"]:
                self.extra[c["id"]] = {"id": c["id"], "host": c["host"], "label": c["label"], "state": "no_password",
                                       "message": "Chưa có mật khẩu vCenter — nhập trong trang Cài đặt"}
                continue
            wanted[c["id"]] = c
        for vid in list(self.running):
            col, th, sig = self.running[vid]
            if vid not in wanted or self.signature(wanted[vid]) != sig:
                log(col.label, "Cấu hình thay đổi / bị xoá — dừng collector của vCenter này")
                col.stop.set()
                del self.running[vid]
        for vid, c in wanted.items():
            if vid not in self.running:
                col = self.make(c)
                th = threading.Thread(target=col.run, daemon=True)
                th.start()
                self.running[vid] = (col, th, self.signature(c))
                log(col.label, f"Bắt đầu theo dõi {'Proxmox' if c.get('type') == 'proxmox' else 'vCenter'} {c['host']}")

    def make(self, c):
        return make_collector(c)

    def watchdog(self):
        """Luồng một vCenter / Proxmox kẹt quá STALL_SECONDS hoặc chết bất thường: khởi động lại riêng luồng đó."""
        now = time.time()
        for vid, (col, th, sig) in list(self.running.items()):
            busy = getattr(col, "busy_since", 0)
            limit = max(STALL_SECONDS, float(col.cfg.get("interval") or 20) * 5)
            stalled = th.is_alive() and bool(busy) and now - busy > limit  # luồng đã tự dừng (sai mật khẩu…) thì không tính
            died = not th.is_alive() and not col.stop.is_set() and col.status.get("state") not in ("auth_failed", "no_password")
            if not (stalled or died):
                continue
            n = getattr(col, "restarts", 0) + 1
            why = f"treo {int(now - busy)} giây" if stalled else "luồng dừng bất thường"
            log(col.label, f"Kết nối này {why} — khởi động lại riêng nó (lần {n}), các vCenter / Proxmox khác chạy tiếp")
            col.stop.set()  # luồng cũ (nếu còn kẹt) tự thoát khi hết timeout, kết quả của nó bị bỏ
            new = self.make(col.cfg)
            new.restarts = n
            new.set_status("connecting", f"Kết nối lại sau khi {why} (lần {n})")
            new.status["restarts"] = n
            t2 = threading.Thread(target=new.run, daemon=True)
            t2.start()
            self.running[vid] = (new, t2, sig)

    def statuses(self):
        out = [col.status for col, th, _ in self.running.values()]
        return out + list(self.extra.values())

    def loop(self):
        last_cfg = None
        last_fetch = 0
        print(plain(f"Collector '{self.name}': lấy danh sách vCenter từ portal {self.portal} (thêm / sửa trong trang Cài đặt)"), flush=True)
        if SPLIT_INSTANCE:
            print(plain(f"Container rieng '{SPLIT_INSTANCE}': chi doc {', '.join(sorted(SPLIT_ONLY))}"), flush=True)
        elif SPLIT_SKIP:
            print(plain(f"Da tach {len(SPLIT_SKIP)} vCenter / Proxmox sang container rieng - container nay doc cac vCenter con lai"), flush=True)
        if ROLLING:
            print("Container tam khi cap nhat: chay song song ban cu, khong nhan yeu cau cap nhat", flush=True)
        while True:
            if time.time() - last_fetch >= 30 or last_cfg is None:
                last_fetch = time.time()
                try:
                    cfg = self.http("GET", "/api/v1/collector/config?kind=portal&name=" + urllib.parse.quote(self.name)
                                    + ("&instance=" + SPLIT_INSTANCE if SPLIT_INSTANCE else ""))  # kind: web chon agent nao doc vCenter khi 2 agent dung chung key
                    if cfg.get("collector") and cfg["collector"] != self.name:
                        log("portal", f"Portal nhận diện collector này là '{cfg['collector']}' (theo API key)")
                        self.name = cfg["collector"]
                    last_cfg = cfg.get("vcenters", [])
                    if cfg.get("paused", "") != getattr(self, "paused", ""):
                        self.paused = cfg.get("paused", "")
                        log("portal", (self.paused + " — agent này chạy chờ") if self.paused else "Web admin giao lại vCenter cho agent này")
                    self.apply(last_cfg)
                    if not SPLIT_INSTANCE:  # chi container chinh nhan yeu cau cap nhat / doi gioi han
                        handle_update(cfg)
                except Exception as e:
                    if last_cfg is None:
                        log("portal", f"Chưa lấy được cấu hình từ portal ({e}) — dùng config.json, thử lại sau 30s")
                        last_cfg = read_local(self.local_path)[0]
                        self.apply(last_cfg)
            try:
                self.watchdog()
            except Exception as e:
                log("agent", f"watchdog: {type(e).__name__}: {e}")
            try:
                self.http("POST", "/api/v1/collector/status", {"collector": self.name, "host": self.hostname,
                                                               "version": f"agent {AGENT_VERSION}",
                                                               "dir": os.environ.get("AGENT_DIR", ""), "install": os.environ.get("AGENT_INSTALL", ""),
                                                               "vcenters": self.statuses(), "container": safe_container_stats(),
                                                               "instance": SPLIT_INSTANCE, "split": sorted(SPLIT_SKIP), **update_status()})
                mark_ready(self.statuses(), last_cfg is not None)
                if not SPLIT_INSTANCE and not ROLLING:
                    upload_bundle(self.http, self.name)
            except Exception:
                pass
            time.sleep(10)

    def shutdown(self, wait=25):
        """docker stop / systemctl stop (SIGTERM): dung nhan vong moi, cho vong doc dang chay gui xong roi moi thoat."""
        for col, th, _ in list(self.running.values()):
            col.stop.set()
        end = time.time() + wait
        for col, th, _ in list(self.running.values()):
            th.join(max(0.1, end - time.time()))
        log("agent", "Da dung (SIGTERM) - vong doc dang chay da gui xong")


def main():
    ap = argparse.ArgumentParser(description="vCenter -> VM Monitor Portal")
    ap.add_argument("--config", default=str(Path(__file__).with_name("config.json")))
    ap.add_argument("--once", action="store_true", help="chạy 1 vòng rồi thoát")
    ap.add_argument("--dry-run", action="store_true", help="in số liệu ra màn hình, không gửi portal")
    ap.add_argument("--local", action="store_true", help="chỉ dùng config.json, không lấy danh sách vCenter từ portal")
    ap.add_argument("--list-vcenters", action="store_true", help="in id / host / kieu / ten container cua cac vCenter web giao cho key nay (setup.sh --split)")
    args = ap.parse_args()

    if args.list_vcenters:
        m = Manager(args.config)
        cfg = m.http("GET", "/api/v1/collector/config?kind=portal&name=" + urllib.parse.quote(m.name))
        if cfg.get("paused"):
            sys.exit(cfg["paused"])
        for vc in cfg.get("vcenters", []):
            vid = str(vc.get("id") or "")
            if _UPD_ID.match(vid) or re.match(r"^[A-Za-z0-9._:-]{1,80}$", vid):
                print("\t".join([vid, str(vc.get("host") or "?").replace("\t", " "), "proxmox" if vc.get("type") == "proxmox" else "vcenter", split_slug(vid, vc.get("host"))]))
        return

    if not (args.once or args.dry_run or args.local):
        # docker stop / systemctl stop gui SIGTERM: thoat em - vong doc dang chay gui xong roi moi thoat
        signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
        m = Manager(args.config)
        try:
            m.loop()
        except KeyboardInterrupt:
            m.shutdown()
        return

    vcs = load_config(args.config)
    if not vcs:
        sys.exit('Chưa có vCenter nào trong config.json (mục "vcenters")')
    for c in vcs:
        if not c.get("host") or not c.get("user"):
            sys.exit(f"vCenter thiếu host / user: {c}")
        if not c["password"]:
            label = c["site"] if c["site"] != "auto" else c["host"]
            if not sys.stdin.isatty():
                sys.exit(f"Thiếu mật khẩu cho {label}: đặt biến môi trường VCENTER_PASSWORD_{env_key(label)}")
            c["password"] = getpass.getpass(f"Mật khẩu vCenter {c['host']} ({c['user']}): ")
        g = c.get("guestOps")
        if g and not g.get("password") and not g.get("winPassword"):
            label = c["site"] if c["site"] != "auto" else c["host"]
            if not sys.stdin.isatty():
                sys.exit(f"Thiếu mật khẩu tài khoản HĐH cho guestOps: đặt VCENTER_GUEST_PASSWORD_{env_key(label)}")
            g["password"] = getpass.getpass(f"Mật khẩu tài khoản HĐH '{g['user']}' trên các VM Linux ({label}): ")

    print(plain(f"Collector: {len(vcs)} vCenter -> {vcs[0]['portal']}"), flush=True)
    threads = [threading.Thread(target=make_collector(c).run, args=(args.once, args.dry_run), daemon=True) for c in vcs]
    for t in threads:
        t.start()
    try:
        while any(t.is_alive() for t in threads):
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
