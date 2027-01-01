"""
Proxmox VE -> VM Monitor Portal (chạy trong collector, cùng định dạng số liệu với vCenter).

Đăng nhập bằng API token chỉ đọc (không cần mật khẩu root):
  Datacenter → Permissions → API Tokens → Add: user monitor@pve, Token ID "portal", bỏ tick Privilege Separation
  (hoặc giữ tick và gán quyền cho chính token), rồi Permissions → Add → path "/", role PVEAuditor.
  Trong portal: Tài khoản = "monitor@pve!portal", Mật khẩu = Secret của token.
  Có thể dùng user/mật khẩu thường (root@pam) nếu không ghi "!" trong tài khoản (không khuyến khích).

Nguồn số liệu:
  GET /cluster/resources            -> VM (qemu), container (lxc), node, storage: CPU, RAM, mạng, Disk I/O (cộng dồn -> tự tính tốc độ)
  GET /nodes/<n>/qemu/<id>/status/current -> RAM đo trong VM (driver VirtIO Balloon: total_mem - free_mem)
  GET /nodes/<n>/qemu/<id>/agent/...      -> dung lượng ổ, IP, tên HĐH (QEMU Guest Agent, không cần tài khoản trong VM)
  Container LXC: RAM và dung lượng đĩa do Proxmox đo trực tiếp (đúng như trong container).
"""
import fnmatch
import json
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

AGENT_REFRESH = 300      # giây: đọc lại ổ đĩa / IP qua guest agent
AGENT_RETRY = 300        # chưa đọc được guest agent: hỏi lại sau 5 phút
AGENT_RETRY_SLOW = 900   # đã lỗi liên tục AGENT_SLOW_AFTER lần (VM không cài agent): giãn ra 15 phút
AGENT_SLOW_AFTER = 12
TOPOLOGY_REFRESH = 600

# Mount không phải ổ thật: lớp container (docker/podman/k8s), snap, hệ thống ảo
SKIP_MOUNT_PREFIX = ("/var/lib/docker", "/var/lib/containers", "/var/lib/kubelet", "/var/lib/rancher",
                     "/var/lib/lxd", "/var/lib/snapd", "/snap", "/var/snap", "/run", "/proc", "/sys", "/dev",
                     "/boot/efi", "/var/lib/rkt")


def clean_mounts(mounts):
    """Chỉ giữ ổ chính + ổ phụ thật:
    - bỏ mount của docker / k8s / snap / /run ...
    - bỏ mount bind (cùng ổ gắn nhiều chỗ: total + used trùng nhau) - giữ đường dẫn ngắn nhất
    - ổ chính (/ hoặc C:) đứng đầu, ổ phụ xếp theo tên."""
    out, seen = [], {}
    for m in sorted(mounts or [], key=lambda x: (len(str(x.get("mount") or "")), str(x.get("mount") or ""))):
        p = str(m.get("mount") or "")
        if p != "/" and any(p == s or p.startswith(s + "/") for s in SKIP_MOUNT_PREFIX):
            continue
        key = (m.get("total"), m.get("used"))
        if key in seen:
            continue
        seen[key] = p
        out.append(m)

    def main_first(x):
        p = str(x.get("mount") or "").upper()
        return (0 if p in ("/", "C:\\", "C:") else 1, p)
    return sorted(out, key=main_first)


def agent_reason(e):
    """Vì sao không đọc được guest agent -> mã ngắn gửi web:
    perm (token thiếu quyền), off (chưa bật trong Options), down (agent không trả lời), blocked (lệnh bị chặn trong VM), error."""
    if isinstance(e, AuthError):
        return "perm"
    msg = str(getattr(e, "reason", "") or e).lower()
    if getattr(e, "code", 0) == 403 or "permission" in msg:
        return "perm"
    if "no qemu guest agent configured" in msg:
        return "off"
    if "disabled" in msg or "not allowed" in msg or "not found" in msg:
        return "blocked"
    if "not running" in msg or "timeout" in msg or "timed out" in msg or getattr(e, "code", 0) in (595, 596, 599):
        return "down"
    return "error"


class AuthError(Exception):
    pass


class ProxmoxCollector:
    def __init__(self, cfg, log, portal_ctx):
        self.cfg = cfg
        self.log = lambda msg: log(self.label, msg)
        self.portal_ctx = portal_ctx
        self.label = cfg["site"] if cfg["site"] != "auto" else cfg["host"]
        self.stop = threading.Event()
        self.ticket = None           # (cookie, csrf) khi đăng nhập bằng mật khẩu
        self.login_at = 0
        self.cluster = ""
        self.version = ""
        self.topology_at = 0
        self.prev = {}               # id -> (ts, {netin, netout, diskread, diskwrite})
        self.agent = {}              # vmid -> {"at": ts, "mounts": [...], "ip": "", "os": "", "ok": bool, "why": mã lý do, "fails": số lần lỗi liền}
        self.agent_pool = ThreadPoolExecutor(max_workers=4)  # đọc guest agent chạy nền
        self.agent_pending = set()
        self.status = {"id": cfg.get("id"), "host": cfg["host"], "label": self.label, "state": "connecting",
                       "message": "Đang kết nối", "vms": 0, "running": 0, "sent": 0, "failed": 0, "lastCycle": 0,
                       "type": "proxmox"}

    def set_status(self, state, message="", **kw):
        self.status.update(state=state, message=message, **kw)

    # ---------- API ----------
    def ssl_ctx(self):
        if self.cfg.get("insecure", True):
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            return ctx
        return None

    def base(self):
        return f"https://{self.cfg['host']}:{self.cfg.get('port') or 8006}/api2/json"

    def login(self):
        user = self.cfg["user"]
        if "!" in user:  # API token: không cần đăng nhập
            return
        data = urllib.parse.urlencode({"username": user, "password": self.cfg["password"]}).encode()
        req = urllib.request.Request(self.base() + "/access/ticket", data=data, method="POST")
        try:
            with urllib.request.urlopen(req, context=self.ssl_ctx(), timeout=30) as r:
                d = json.loads(r.read())["data"]
        except urllib.error.HTTPError as e:
            if e.code == 401:
                raise AuthError() from e
            raise
        self.ticket = (d["ticket"], d["CSRFPreventionToken"])
        self.login_at = time.time()

    def get(self, path, timeout=30):
        headers = {}
        if "!" in self.cfg["user"]:
            headers["Authorization"] = f"PVEAPIToken={self.cfg['user']}={self.cfg['password']}"
        elif self.ticket:
            headers["Cookie"] = "PVEAuthCookie=" + urllib.parse.quote(self.ticket[0])
        req = urllib.request.Request(self.base() + path, headers=headers)
        try:
            with urllib.request.urlopen(req, context=self.ssl_ctx(), timeout=timeout) as r:
                return json.loads(r.read() or b"{}").get("data")
        except urllib.error.HTTPError as e:
            if e.code == 401:
                raise AuthError() from e
            raise

    # ---------- topology ----------
    def refresh_topology(self):
        try:
            st = self.get("/cluster/status") or []
            self.cluster = next((x.get("name", "") for x in st if x.get("type") == "cluster"), "")
        except AuthError:
            raise
        except Exception:
            self.cluster = ""
        try:
            self.version = "Proxmox VE " + str((self.get("/version") or {}).get("version", ""))
        except AuthError:
            raise
        except Exception:
            pass
        self.topology_at = time.time()

    def wanted(self, name):
        return (any(fnmatch.fnmatch(name, p) for p in self.cfg["include"])
                and not any(fnmatch.fnmatch(name, p) for p in self.cfg["exclude"]))

    def site(self):
        return self.cfg["site"] if self.cfg["site"] != "auto" else (self.cluster or self.cfg["host"])

    # ---------- RAM trong VM (balloon) + guest agent ----------
    def vm_details(self, r):
        """RAM trong VM + hẹn đọc guest agent (chạy nền, không làm chậm vòng lấy số liệu).
        Proxmox 9: /cluster/resources đã có mem = RAM đo trong VM (balloon), memhost = phía host -> không gọi thêm.
        Proxmox 8: gọi status/current từng VM để lấy ballooninfo."""
        node, vmid = r["node"], r["vmid"]
        out = {}
        agent_flag = None
        if "memhost" in r:
            if r.get("mem") is not None and abs((r.get("memhost") or 0) - (r.get("mem") or 0)) > 1024 * 1024:
                out["mem"] = {"total": r.get("maxmem") or 0, "used": r.get("mem") or 0}
        else:
            try:
                cur = self.get(f"/nodes/{node}/qemu/{vmid}/status/current", timeout=15) or {}
            except AuthError:
                raise
            except Exception:
                cur = {}
            b = cur.get("ballooninfo") or {}
            total, free = b.get("total_mem"), b.get("free_mem")
            if total and free is not None and 0 <= free <= total:
                out["mem"] = {"total": total, "used": total - free}
            agent_flag = cur.get("agent")
        a = self.agent.get(vmid)
        wait = AGENT_REFRESH if not a or a.get("ok") else AGENT_RETRY_SLOW if a.get("fails", 0) >= AGENT_SLOW_AFTER else AGENT_RETRY
        due = not a or time.time() - a["at"] > wait
        if agent_flag == 0 and not a:
            out["why"] = "off"
        if due and agent_flag != 0 and vmid not in self.agent_pending:
            self.agent_pending.add(vmid)
            self.agent_pool.submit(self.read_agent, node, vmid)
        return out

    def read_agent(self, node, vmid):
        a = {"at": time.time(), "ok": False, "mounts": [], "ip": "", "os": "", "why": "", "fails": 0}
        try:
            fs = (self.get(f"/nodes/{node}/qemu/{vmid}/agent/get-fsinfo", timeout=15) or {}).get("result") or []
            seen = set()
            for f in fs:
                tot, used = f.get("total-bytes"), f.get("used-bytes")
                mnt = f.get("mountpoint") or f.get("name") or ""
                if not tot or used is None or mnt in seen or f.get("type") in ("squashfs", "tmpfs", "overlay", "iso9660", "UDF"):
                    continue
                seen.add(mnt)
                a["mounts"].append({"mount": mnt, "total": tot, "used": used, "percent": round(used / tot * 100, 1)})
            a["ok"] = True
            if not clean_mounts(a["mounts"]):
                a["why"] = "empty"
            try:
                nets = (self.get(f"/nodes/{node}/qemu/{vmid}/agent/network-get-interfaces", timeout=15) or {}).get("result") or []
                ips = [ip.get("ip-address") for n in nets if n.get("name") not in ("lo", "Loopback Pseudo-Interface 1")
                       for ip in (n.get("ip-addresses") or []) if ip.get("ip-address-type") == "ipv4"
                       and not str(ip.get("ip-address", "")).startswith(("127.", "169.254."))]
                a["ip"] = ips[0] if ips else ""
                info = (self.get(f"/nodes/{node}/qemu/{vmid}/agent/get-osinfo", timeout=15) or {}).get("result") or {}
                a["os"] = info.get("pretty-name") or info.get("name") or ""
            except Exception:
                pass
        except Exception as e:
            a["why"] = agent_reason(e)
        finally:
            old = self.agent.get(vmid) or {}
            if not a["ok"] and old.get("ok"):  # lỗi tạm thời: giữ số cũ, thử lại sau 5 phút
                a = {**old, "at": time.time() - AGENT_REFRESH + 60}
            elif not a["ok"]:
                a["fails"] = old.get("fails", 0) + 1
                if a["why"] != old.get("why"):
                    self.log(f"VM {vmid}: chưa đọc được ổ đĩa qua guest agent ({a['why']}) - hỏi lại mỗi 5 phút")
            self.agent[vmid] = a
            self.agent_pending.discard(vmid)

    # ---------- build ----------
    def rates(self, key, r, on):
        now = time.time()
        cur = {k: float(r.get(k) or 0) for k in ("netin", "netout", "diskread", "diskwrite")}
        prev = self.prev.get(key)
        self.prev[key] = (now, cur)
        if not on or not prev or now - prev[0] <= 0:
            return {k: 0 for k in cur}
        dt = now - prev[0]
        return {k: max(0.0, (cur[k] - prev[1][k]) / dt) for k in cur}

    def build(self, r, det):
        kind = r["type"]
        on = r.get("status") == "running"
        clamp = lambda x: max(0.0, min(100.0, round(x, 1)))
        rt = self.rates(r["id"], r, on)
        maxmem = r.get("maxmem") or 0
        mem_src = "host"
        mem_used = (r.get("mem") or 0) if on else 0
        if kind == "lxc":
            mem_src = "guest"
        elif det.get("mem"):
            maxmem, mem_used, mem_src = det["mem"]["total"], det["mem"]["used"], "balloon"
        a = (self.agent.get(r["vmid"]) or {}) if kind == "qemu" else {}
        mounts = clean_mounts(a.get("mounts"))
        disk_src = "agent" if mounts else "proxmox"
        if kind == "lxc" and r.get("maxdisk"):
            mounts = [{"mount": "/", "total": r["maxdisk"], "used": r.get("disk") or 0,
                       "percent": round((r.get("disk") or 0) / r["maxdisk"] * 100, 1)}]
            disk_src = "guest"
        d_total = sum(m["total"] for m in mounts)
        d_used = sum(m["used"] for m in mounts)
        tags = [t for t in str(r.get("tags") or "").replace(",", ";").split(";") if t]
        return {
            "site": self.site(),
            "name": self.cfg["prefix"] + (r.get("name") or f"{kind}-{r['vmid']}"),
            "hostname": r.get("name") or "",
            "ip": a.get("ip", ""),
            "os": a.get("os") or ("Container LXC" if kind == "lxc" else ""),
            "cores": int(r.get("maxcpu") or 0),
            "uptime": r.get("uptime") or 0,
            "source": "proxmox",
            "power": "on" if on else ("suspended" if r.get("status") == "paused" else "off"),
            "cluster": self.cluster,
            "esxiHost": r.get("node", ""),
            "datacenter": self.cluster,
            "diskSource": disk_src,
            "diskReason": (a.get("why") or det.get("why") or "") if on and not mounts else "",
            "vcenter": self.cfg["host"],
            "folder": r.get("pool") or "",
            "notes": f"{'VM' if kind == 'qemu' else 'CT'} {r['vmid']}",
            "attributes": {"VMID": str(r["vmid"]), "Loại": "VM (QEMU)" if kind == "qemu" else "Container (LXC)"},
            "tags": tags,
            "resourcePool": r.get("pool") or "",
            "cpu": {"percent": clamp((r.get("cpu") or 0) * 100) if on else 0},
            "mem": {"total": maxmem, "used": mem_used, "percent": clamp(mem_used / maxmem * 100) if maxmem and on else 0},
            "memSource": mem_src,
            "disk": {"total": d_total, "used": d_used, "percent": clamp(d_used / d_total * 100) if d_total else 0,
                     "mounts": mounts, "readRate": rt["diskread"], "writeRate": rt["diskwrite"]},
            "net": {"rxRate": rt["netin"], "txRate": rt["netout"]},
        }

    # ---------- gửi portal ----------
    def post(self, path, body):
        headers = {"content-type": "application/json"}
        if self.cfg.get("token"):
            headers["authorization"] = f"Bearer {self.cfg['token']}"
        req = urllib.request.Request(self.cfg["portal"].rstrip("/") + path, data=json.dumps(body).encode(),
                                     headers=headers, method="POST")
        with urllib.request.urlopen(req, context=self.portal_ctx(), timeout=30) as r:
            return json.loads(r.read() or b"{}")

    def hosts_payload(self, res, vms):
        cnt, on = {}, {}
        for r in vms:
            cnt[r["node"]] = cnt.get(r["node"], 0) + 1
            if r.get("status") == "running":
                on[r["node"]] = on.get(r["node"], 0) + 1
        hosts = []
        for n in (x for x in res if x.get("type") == "node"):
            online = n.get("status") == "online"
            mt, mu = n.get("maxmem") or 0, n.get("mem") or 0
            hosts.append({
                "site": self.site(), "name": n.get("node", ""), "cluster": self.cluster, "datacenter": self.cluster,
                "vcenter": self.cfg["host"], "connection": "connected" if online else "disconnected",
                "power": "poweredOn" if online else "unknown", "maintenance": False, "health": "green" if online else "red",
                "cpu": round((n.get("cpu") or 0) * 100, 1), "cpuUsedMhz": 0, "cpuTotalMhz": 0,
                "cores": int(n.get("maxcpu") or 0), "threads": int(n.get("maxcpu") or 0),
                "mem": round(mu / mt * 100, 1) if mt else 0, "memUsed": mu, "memTotal": mt,
                "rx": 0, "tx": 0, "rd": 0, "wr": 0, "uptime": n.get("uptime") or 0, "version": self.version,
                "vendor": "", "model": "Proxmox node", "vms": cnt.get(n.get("node"), 0), "vmsRunning": on.get(n.get("node"), 0),
            })
        ds = {}
        for s in (x for x in res if x.get("type") == "storage"):
            key = s.get("storage") if s.get("shared") else f"{s.get('storage')}@{s.get('node')}"
            cap, used = s.get("maxdisk") or 0, s.get("disk") or 0
            d = ds.get(key)
            if d:
                d["hosts"] += 1
                d["hostNames"].append(s.get("node", ""))
                continue
            ds[key] = {
                "site": self.site(), "name": key, "datacenter": self.cluster, "vcenter": self.cfg["host"],
                "type": s.get("plugintype") or "", "accessible": s.get("status") == "available", "maintenance": "",
                "capacity": cap, "free": cap - used, "used": used, "percent": round(used / cap * 100, 1) if cap else 0,
                "provisioned": used, "hosts": 1, "vms": 0, "hostNames": [s.get("node", "")],
            }
        return {"hosts": hosts, "datastores": list(ds.values())}

    # ---------- vòng lặp ----------
    def cycle(self, dry_run=False):
        if time.time() - self.topology_at > TOPOLOGY_REFRESH:
            self.refresh_topology()
        res = self.get("/cluster/resources") or []
        vms = [r for r in res if r.get("type") in ("qemu", "lxc") and not r.get("template") and self.wanted(r.get("name") or "")]
        running = [r for r in vms if r.get("status") == "running"]
        qemu_on = [r for r in running if r["type"] == "qemu"]
        with ThreadPoolExecutor(max_workers=8) as ex:
            dets = dict(zip([r["id"] for r in qemu_on], ex.map(self.vm_details, qemu_on)))
        payloads = [self.build(r, dets.get(r["id"], {})) for r in vms if self.cfg["sendPoweredOff"] or r.get("status") == "running"]
        if dry_run:
            for x in payloads[:3]:
                print(json.dumps(x, ensure_ascii=False))
            self.log(f"[dry-run] {len(vms)} VM/CT ({len(running)} đang chạy)")
            return
        sent = failed = 0
        for i in range(0, len(payloads), 500):
            chunk = payloads[i:i + 500]
            try:
                sent += self.post("/api/v1/report", chunk).get("accepted", len(chunk))
            except Exception as e:
                failed += len(chunk)
                self.log(f"Không gửi được tới portal {self.cfg['portal']}: {e}")
        guest = sum(1 for p in payloads if p["memSource"] in ("balloon", "guest") and p["power"] == "on")
        self.log(f"{len(vms)} VM/CT ({len(running)} đang chạy, {guest} có RAM đo trong máy) — gửi {sent}, lỗi {failed}")
        try:
            hp = self.hosts_payload(res, vms)
            self.post("/api/v1/hosts/report", hp)
            self.status["hosts"], self.status["datastores"] = len(hp["hosts"]), len(hp["datastores"])
        except Exception as e:
            self.log(f"Không gửi được số liệu node Proxmox: {type(e).__name__}: {e}")
        self.set_status("ok" if not failed else "portal_error",
                        "" if not failed else f"Không gửi được tới portal ({failed} VM)",
                        vms=len(vms), running=len(running), sent=sent, failed=failed, lastCycle=int(time.time() * 1000),
                        datacenters=[self.cluster] if self.cluster else [], version=self.version)

    def run(self, once=False, dry_run=False):
        backoff = 5
        if not self.cfg.get("password"):
            self.set_status("no_password", "Chưa có API token / mật khẩu Proxmox — nhập trong trang Cài đặt")
            return
        logged_in = False
        while not self.stop.is_set():
            started = self.busy_since = time.time()
            try:
                if not logged_in:
                    self.set_status("connecting", "Đang kết nối")
                    self.login()
                    self.refresh_topology()
                    logged_in = True
                    self.log(f"Đã kết nối {self.version or 'Proxmox VE'}" + (f", cluster {self.cluster}" if self.cluster else ""))
                self.cycle(dry_run)
                backoff = 5
                if self.ticket and time.time() - self.login_at > 3600:
                    logged_in = False  # ticket Proxmox hết hạn sau 2 giờ: đăng nhập lại
            except AuthError:
                self.log("Sai API token / tài khoản Proxmox hoặc thiếu quyền — dừng, chờ cập nhật trong Cài đặt")
                self.set_status("auth_failed", "Sai API token / tài khoản Proxmox")
                return
            except Exception as e:
                self.log(f"Lỗi ({type(e).__name__}: {e}) — thử lại sau {backoff}s")
                self.set_status("error", f"{type(e).__name__}: {e}"[:300])
                logged_in = False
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
