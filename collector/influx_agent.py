#!/usr/bin/env python3
"""
VM Monitor Influx Agent: lấy số liệu VM / host / datastore từ VMware vCenter và Proxmox VE rồi ghi THẲNG vào InfluxDB.
Không cần web admin / portal. Dùng lại vcenter_collector.py + proxmox_collector.py (cùng thư mục).

Định dạng ghi giống plugin vSphere của Telegraf, giống portal khi chọn schema "telegraf":
  VMware : vsphere_vm_cpu|mem|net|virtualDisk|disk|sys, vsphere_host_*, vsphere_datastore_disk
  Proxmox: proxmox_vm_*, proxmox_node_*, proxmox_storage_disk
  tag platform = vmware | proxmox. Dashboard Grafana / truy vấn Flux đang dùng chạy tiếp được.
  Thêm vm_agent (mỗi 60 s): trạng thái agent theo từng vCenter / Proxmox, dùng để cảnh báo agent ngừng chạy.

Cài đặt:  pip install pyvmomi
Cấu hình: influx-agent.json (xem influx-agent.example.json)
Chạy:     python influx_agent.py --config influx-agent.json
Thử:      python influx_agent.py --config influx-agent.json --test           (ghi thử 1 điểm vào InfluxDB)
          python influx_agent.py --config influx-agent.json --once --dry-run (in line protocol, không ghi)

Bí mật nên để trong biến môi trường, không ghi vào file:
  INFLUX_TOKEN (InfluxDB 2.x/3.x) hoặc INFLUX_PASSWORD (1.x)
  VCENTER_PASSWORD_<SITE> / VCENTER_PASSWORD: mật khẩu vCenter, hoặc Secret của API token Proxmox
  VCENTER_GUEST_PASSWORD_<SITE>: mật khẩu tài khoản trong VM khi bật guestOps (giống collector)

Kết nối web admin (tuỳ chọn): MONITOR_SERVER + MONITOR_TOKEN (API key collector), MONITOR_INSECURE=1 nếu chứng chỉ tự ký.
  - báo trạng thái agent về web (Cài đặt → vCenter → Collector), không gửi số liệu VM;
  - nhận thêm vCenter / Proxmox gán cho collector này trên web (kể cả mật khẩu), mỗi 30 s — thêm / sửa / xoá ngay trên web.
    Tắt nhận từ web: INFLUX_AGENT_WEB_CONFIG=0.
"""

import argparse
import base64
import gzip
import json
import os
import re
import signal
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

os.environ.setdefault("COLLECTOR_LOG", str(Path(__file__).with_name("data") / "influx-agent.log"))

import vcenter_collector as vc  # noqa: E402  (đặt COLLECTOR_LOG trước khi import)
from proxmox_collector import ProxmoxCollector  # noqa: E402

log = vc.log
VERSION = vc.AGENT_VERSION  # cùng phiên bản với bản phát hành repo agent


# ---------- line protocol (giống lib/influx.js của portal) ----------
def esc_tag(s):
    s = re.sub(r"[\r\n]+", " ", str("" if s is None else s))
    s = re.sub(r"\\+$", "", s)
    s = re.sub(r"\\(?=[,= ])", "/", s)
    s = re.sub(r"([,= ])", r"\\\1", s)
    return s or "-"


def num(v):
    try:
        x = float(v)
        return x if x == x and x not in (float("inf"), float("-inf")) else 0.0
    except (TypeError, ValueError):
        return 0.0


def ffloat(v):
    s = "%.3f" % num(v)
    s = s.rstrip("0").rstrip(".")
    return "0" if s in ("", "-0") else s


def fint(v):
    return f"{int(round(num(v)))}i"


def fkb(b):
    return fint(num(b) / 1024)


def tag_set(d):
    return ",".join(f"{k}={esc_tag(d[k])}" for k in sorted(d) if d[k] not in (None, ""))


MAP_INCLUDE = [(re.compile(r"^proxmox_vm_"), "vsphere_vm_"), (re.compile(r"^proxmox_node_"), "vsphere_host_"),
               (re.compile(r"^proxmox_storage_disk$"), "vsphere_datastore_disk")]


class InfluxSink:
    """Bộ đệm + gửi InfluxDB: gom lô, nén gzip, giữ lại khi lỗi để gửi lại (giới hạn maxBufferLines)."""

    def __init__(self, cfg, agent_name, dry_run=False):
        self.c = cfg
        self.agent = agent_name
        self.dry = dry_run
        self.lock = threading.Lock()
        self.buf = []
        self.stats = {"written": 0, "failed": 0, "dropped": 0, "lastOk": 0, "lastError": ""}
        self.last_err_log = 0
        self.platforms = {}   # vcenter host -> vmware | proxmox
        self.stop = threading.Event()

    # ----- ghi -----
    def push(self, line, check=True):
        if check:
            inc = self.c.get("include") or []
            m = line[:line.index(",")]
            for rx, rep in MAP_INCLUDE:
                m = rx.sub(rep, m)
            if inc and m not in inc:
                return
        with self.lock:
            if len(self.buf) >= int(self.c.get("maxBufferLines") or 200000):
                self.buf.pop(0)
                self.stats["dropped"] += 1
            self.buf.append(line)

    def platform(self, host):
        return self.platforms.get(str(host or "").lower(), "vmware")

    def add_vms(self, payloads):
        t = int(time.time())
        for p in payloads or []:
            self.vm(p, t)

    def vm(self, p, t):
        if (p.get("power") or "on") != "on":
            return  # Telegraf chỉ báo VM đang chạy
        cpu, mem, disk, net = p.get("cpu") or {}, p.get("mem") or {}, p.get("disk") or {}, p.get("net") or {}
        pf = self.platform(p.get("vcenter"))
        base = {"vcenter": p.get("vcenter"), "platform": pf, "dcname": p.get("datacenter"), "clustername": p.get("cluster"),
                "esxhostname": p.get("esxiHost"), "vmname": p.get("name"), "source": p.get("name"), "guest": p.get("os"),
                "site": p.get("site"), "proxmox": p.get("vcenter") if pf == "proxmox" else None}  # Proxmox: tag riêng tên proxmox (vcenter giữ để tương thích)
        tags = tag_set(base)
        P = "proxmox_vm_" if pf == "proxmox" else "vsphere_vm_"
        mhz = num(p.get("cpuMhz"))
        self.push(f"{P}cpu,{tag_set({**base, 'cpu': 'instance-total'})} usage_average={ffloat(cpu.get('percent'))}"
                  + (f",usagemhz_average={fint(mhz)}" if mhz else "") + f" {t}")
        used, total = num(mem.get("used")), num(mem.get("total"))
        self.push(f"{P}mem,{tags} usage_average={ffloat(mem.get('percent'))}"
                  + (f",active_average={fkb(used)}" if used else "") + (f",granted_average={fkb(total)}" if total else "") + f" {t}")
        rx, tx = num(net.get("rxRate")), num(net.get("txRate"))
        self.push(f"{P}net,{tag_set({**base, 'interface': 'instance-total'})} bytesRx_average={fkb(rx)},bytesTx_average={fkb(tx)},usage_average={fkb(rx + tx)} {t}")
        self.push(f"{P}virtualDisk,{tag_set({**base, 'disk': 'instance-total'})} read_average={fkb(disk.get('readRate'))},write_average={fkb(disk.get('writeRate'))} {t}")
        if num(p.get("uptime")):
            self.push(f"{P}sys,{tags} uptime_latest={fint(p.get('uptime'))} {t}")

        def cap(total_, used_, d):
            if num(total_) > 0:
                self.push(f"{P}disk,{tag_set({**base, 'disk': d})} capacity_latest={fkb(total_)},used_latest={fkb(used_)},"
                          f"usage_average={ffloat(num(used_) / num(total_) * 100)} {t}")
        cap(disk.get("total"), disk.get("used"), "instance-total")
        for m in disk.get("mounts") or []:
            if m and m.get("mount"):
                cap(m.get("total"), m.get("used"), m["mount"])

    def add_hosts(self, body):
        t = int(time.time())
        for h in (body or {}).get("hosts") or []:
            if h.get("connection") and h["connection"] != "connected":
                continue
            pf = self.platform(h.get("vcenter"))
            base = {"vcenter": h.get("vcenter"), "platform": pf, "dcname": h.get("datacenter"), "clustername": h.get("cluster"),
                    "esxhostname": h.get("name"), "source": h.get("name"), "site": h.get("site"),
                    "proxmox": h.get("vcenter") if pf == "proxmox" else None}
            tags = tag_set(base)
            P = "proxmox_node_" if pf == "proxmox" else "vsphere_host_"
            self.push(f"{P}cpu,{tag_set({**base, 'cpu': 'instance-total'})} usage_average={ffloat(h.get('cpu'))},usagemhz_average={fint(h.get('cpuUsedMhz'))} {t}")
            self.push(f"{P}mem,{tags} usage_average={ffloat(h.get('mem'))},consumed_average={fkb(h.get('memUsed'))},totalCapacity_average={fint(num(h.get('memTotal')) / 1048576)} {t}")
            rx, tx = num(h.get("rx")), num(h.get("tx"))
            self.push(f"{P}net,{tag_set({**base, 'interface': 'instance-total'})} bytesRx_average={fkb(rx)},bytesTx_average={fkb(tx)},usage_average={fkb(rx + tx)} {t}")
            self.push(f"{P}disk,{tag_set({**base, 'disk': 'instance-total'})} read_average={fkb(h.get('rd'))},write_average={fkb(h.get('wr'))} {t}")
            if num(h.get("uptime")):
                self.push(f"{P}sys,{tags} uptime_latest={fint(h.get('uptime'))} {t}")
        for d in (body or {}).get("datastores") or []:
            pf = self.platform(d.get("vcenter"))
            tags = tag_set({"vcenter": d.get("vcenter"), "platform": pf, "dcname": d.get("datacenter"), "dsname": d.get("name"),
                            "source": d.get("name"), "site": d.get("site"), "disk": "instance-total",
                            "proxmox": d.get("vcenter") if pf == "proxmox" else None})
            meas = "proxmox_storage_disk" if pf == "proxmox" else "vsphere_datastore_disk"
            self.push(f"{meas},{tags} capacity_latest={fkb(d.get('capacity'))},used_latest={fkb(d.get('used'))},provisioned_latest={fkb(d.get('provisioned'))} {t}")

    def heartbeat(self, statuses):
        if self.c.get("heartbeat") is False:
            return
        t = int(time.time())
        for s in statuses:
            ok = 1 if s.get("state") == "ok" else 0
            tags = tag_set({"agent": self.agent, "vcenter": s.get("host"), "platform": s.get("platform"), "site": s.get("label"),
                            "state": s.get("state")})
            self.push(f"vm_agent,{tags} ok={ok}i,vms={fint(s.get('vms'))},running={fint(s.get('running'))},"
                      f"hosts={fint(s.get('hosts'))},datastores={fint(s.get('datastores'))},pending={fint(len(self.buf))}"
                      + f" {t}", check=False)

    # ----- gửi -----
    def write_url(self):
        base = str(self.c["url"]).rstrip("/")
        if int(self.c.get("version") or 2) == 1:
            q = {"db": self.c.get("database") or "vm_monitor", "precision": "s"}
            if self.c.get("retentionPolicy"):
                q["rp"] = self.c["retentionPolicy"]
            return f"{base}/write?{urllib.parse.urlencode(q)}"
        q = {"org": self.c.get("org") or "", "bucket": self.c.get("bucket") or "vm-monitor", "precision": "s"}
        return f"{base}/api/v2/write?{urllib.parse.urlencode(q)}"

    def headers(self):
        h = {"content-type": "text/plain; charset=utf-8", "content-encoding": "gzip"}
        if int(self.c.get("version") or 2) == 1:
            if self.c.get("username"):
                h["authorization"] = "Basic " + base64.b64encode(f"{self.c['username']}:{self.c.get('password') or ''}".encode()).decode()
        elif self.c.get("token"):
            h["authorization"] = f"Token {self.c['token']}"
        return h

    def ssl_ctx(self):
        if str(self.c["url"]).startswith("https") and self.c.get("insecure"):
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            return ctx
        return None

    def send(self, lines):
        req = urllib.request.Request(self.write_url(), data=gzip.compress("\n".join(lines).encode()), headers=self.headers(), method="POST")
        with urllib.request.urlopen(req, context=self.ssl_ctx(), timeout=15) as r:
            r.read()

    def flush(self):
        while True:
            with self.lock:
                lines = self.buf[:5000]
            if not lines:
                return True
            if self.dry:
                for ln in lines:
                    print(ln)
                with self.lock:
                    del self.buf[:len(lines)]
                continue
            try:
                self.send(lines)
                with self.lock:
                    del self.buf[:len(lines)]
                self.stats["written"] += len(lines)
                self.stats["lastOk"] = time.time()
            except urllib.error.HTTPError as e:
                text = e.read()[:300].decode(errors="replace")
                if e.code in (400, 422):  # sai định dạng: bỏ lô để không kẹt mãi
                    with self.lock:
                        del self.buf[:len(lines)]
                    self.stats["dropped"] += len(lines)
                self.fail(f"HTTP {e.code} {text}")
                return False
            except Exception as e:
                self.fail(f"{type(e).__name__}: {e}")
                return False

    def fail(self, msg):
        self.stats["failed"] += 1
        self.stats["lastError"] = msg
        if time.time() - self.last_err_log > 60:
            self.last_err_log = time.time()
            log("influxdb", f"Ghi lỗi ({len(self.buf)} dòng chờ gửi lại): {msg}")

    def loop(self):
        every = float(self.c.get("batchSeconds") or 10)
        while not self.stop.wait(every):
            if not self.flush():
                self.stop.wait(30)

    def test(self):
        self.send([f"vmportal_test,source=influx-agent,agent={esc_tag(self.agent)} value=1i {int(time.time())}"])


# ---------- collector ghi vào InfluxDB thay vì portal ----------
class VCenterToInflux(vc.Collector):
    def __init__(self, cfg, sink):
        super().__init__(cfg)
        self.sink = sink

    def post(self, batch):
        self.sink.add_vms(batch)
        return len(batch)

    def send_hosts(self, body):
        self.sink.add_hosts(body)


class ProxmoxToInflux(ProxmoxCollector):
    def __init__(self, cfg, sink):
        super().__init__(cfg, log, vc.portal_ctx)
        self.sink = sink

    def post(self, path, body):
        if path.endswith("/hosts/report"):
            self.sink.add_hosts(body)
            return {}
        self.sink.add_vms(body)
        return {"accepted": len(body)}


class WebConfig(vc.Manager):
    """vCenter / Proxmox khai báo trên web admin (Chạy bởi collector = API key này): lấy về mỗi 30 s, chạy / dừng / đổi theo web."""

    def __init__(self, portal, token, name, sink):
        self.portal, self.token, self.sink = portal.rstrip("/"), token, sink
        self.hostname = os.environ.get("VMMON_HOST", "").strip()[:100] or socket.gethostname()
        self.name = name
        self.running, self.extra = {}, {}
        self.ok = None

    def make(self, c):
        pf = "proxmox" if c.get("type") == "proxmox" else "vmware"
        self.sink.platforms[str(c["host"]).lower()] = pf
        col = ProxmoxToInflux(c, self.sink) if pf == "proxmox" else VCenterToInflux(c, self.sink)
        col.status["platform"] = pf
        return col

    def sync(self):
        try:
            cfg = self.http("GET", "/api/v1/collector/config?kind=influx&name=" + urllib.parse.quote(self.name))  # kind: web chon agent nao doc vCenter khi 2 agent dung chung key
        except Exception as e:
            if self.ok is not False:
                log("portal", f"Không lấy được danh sách vCenter / Proxmox từ web admin ({type(e).__name__}: {e}) — giữ nguyên, thử lại sau 30s")
            self.ok = False
            return
        vc.handle_update(cfg)
        vcs = cfg.get("vcenters") or []
        if cfg.get("paused", "") != getattr(self, "paused", ""):
            self.paused = cfg.get("paused", "")
            log("portal", (self.paused + " — Influx Agent chạy chờ (vCenter khai báo trên máy này vẫn chạy)") if self.paused else "Web admin giao lại vCenter cho Influx Agent")
        if self.ok is not True:
            log("portal", f"Web admin giao {len(vcs)} vCenter / Proxmox cho collector '{cfg.get('collector', self.name)}'")
        self.ok = True
        self.apply(vcs)

    def stop_all(self):
        for col, _, _ in self.running.values():
            col.stop.set()


class PortalReporter:
    """Mỗi 30 s báo trạng thái (agent sống, từng vCenter / Proxmox, InfluxDB) về web admin. Không gửi số liệu VM."""

    KEYS = ("host", "label", "platform", "state", "message", "vms", "running", "hosts", "datastores", "lastCycle")

    def __init__(self, url, token, name, sink, cols, target, web=None):
        self.url, self.token, self.name, self.sink, self.cols, self.target, self.web = url.rstrip("/"), token, name, sink, cols, target, web
        self.ok = None

    def body(self):
        st = self.sink.stats
        return {"collector": self.name, "host": self.hostname, "version": f"influx-agent {VERSION}", "mode": "influx",
                "dir": os.environ.get("AGENT_DIR", ""), "install": os.environ.get("AGENT_INSTALL", ""),
                "influx": {"target": self.target, "written": st.get("written", 0), "pending": len(self.sink.buf),
                           "dropped": st.get("dropped", 0), "lastError": st.get("lastError") or ""},
                "vcenters": [dict({k: c.status.get(k) for k in self.KEYS}, id="influx-" + str(c.cfg["host"]).lower())
                             for c in self.cols]
                            + ([dict(st) for st in self.web.statuses()] if self.web else []),
                "container": vc.safe_container_stats(), **vc.update_status()}

    def http(self, method, path, body=None):
        req = urllib.request.Request(self.url + path, data=json.dumps(body).encode() if body is not None else None, method=method,
                                     headers={"content-type": "application/json", "authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(req, context=vc.portal_ctx(), timeout=30) as r:
            return json.loads(r.read() or b"{}")

    def send(self):
        req = urllib.request.Request(self.url + "/api/v1/collector/status", data=json.dumps(self.body()).encode(), method="POST",
                                     headers={"content-type": "application/json", "authorization": f"Bearer {self.token}"})
        try:
            with urllib.request.urlopen(req, context=vc.portal_ctx(), timeout=15) as r:
                got = json.loads(r.read() or b"{}")
            if self.ok is not True:
                log("portal", f"Đã báo trạng thái về web admin {self.url} (collector '{got.get('collector', self.name)}')")
            self.ok = True
            if not vc.ROLLING:
                vc.upload_bundle(self.http, self.name)
        except urllib.error.HTTPError as e:
            if self.ok is not False:
                log("portal", f"Web admin từ chối báo trạng thái: HTTP {e.code}" + (" — API key sai hoặc đã thu hồi" if e.code == 401 else ""))
            self.ok = False
        except Exception as e:
            if self.ok is not False:
                log("portal", f"Không báo được trạng thái về web admin: {type(e).__name__}: {e}")
            self.ok = False


def safe_target(ic):
    u = urllib.parse.urlsplit(str(ic.get("url") or ""))
    host = u.hostname or ""
    if u.port:
        host += f":{u.port}"
    return f"{u.scheme}://{host} ({ic.get('org', '')}/{ic.get('bucket') or ic.get('database') or 'vm-monitor'})".replace(" (/", " (")


def load(path):
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    ic = dict(data.get("influxdb") or {})
    ic["url"] = os.environ.get("INFLUX_URL") or ic.get("url") or ""
    ic["token"] = os.environ.get("INFLUX_TOKEN") or ic.get("token") or ""
    ic["password"] = os.environ.get("INFLUX_PASSWORD") or ic.get("password") or ""
    for k, env in (("org", "INFLUX_ORG"), ("bucket", "INFLUX_BUCKET"), ("database", "INFLUX_DATABASE"), ("username", "INFLUX_USERNAME")):
        if os.environ.get(env):
            ic[k] = os.environ[env]
    name = os.environ.get("AGENT_NAME") or data.get("name") or socket.gethostname()
    vcs = [vc.normalize_vc(v, "", "") for v in (data.get("vcenters") or []) if v.get("enabled") is not False]
    return name, ic, vcs


def main():
    ap = argparse.ArgumentParser(description="vCenter / Proxmox -> InfluxDB (không cần portal)")
    ap.add_argument("--config", default=str(Path(__file__).with_name("influx-agent.json")))
    ap.add_argument("--once", action="store_true", help="chạy 1 vòng, ghi rồi thoát")
    ap.add_argument("--dry-run", action="store_true", help="in line protocol ra màn hình, không ghi InfluxDB")
    ap.add_argument("--test", action="store_true", help="ghi thử 1 điểm vmportal_test vào InfluxDB rồi thoát")
    args = ap.parse_args()

    if not Path(args.config).exists():
        sys.exit(f"Không thấy file cấu hình {args.config} (chép từ influx-agent.example.json)")
    name, ic, vcs = load(args.config)
    if not ic["url"] and not args.dry_run:
        sys.exit('Thiếu influxdb.url trong cấu hình (hoặc biến INFLUX_URL)')
    sink = InfluxSink(ic, name, dry_run=args.dry_run)
    if args.test:
        try:
            sink.test()
            print(f"Ghi thử thành công vào {sink.write_url().split('?')[0]} ({ic.get('org', '')}/{ic.get('bucket') or ic.get('database')})")
        except urllib.error.HTTPError as e:
            sys.exit(f"Ghi thử lỗi: HTTP {e.code} {e.read()[:300].decode(errors='replace')}")
        except Exception as e:
            sys.exit(f"Ghi thử lỗi: {type(e).__name__}: {e}")
        return
    portal_url, portal_token = os.environ.get("MONITOR_SERVER", "").strip(), os.environ.get("MONITOR_TOKEN", "").strip()
    web_cfg = bool(portal_url and portal_token) and os.environ.get("INFLUX_AGENT_WEB_CONFIG", "1") != "0" and not (args.once or args.dry_run)
    if not vcs and not web_cfg:
        sys.exit('Chưa có vCenter / Proxmox nào trong cấu hình (mục "vcenters"), và chưa kết nối web admin (MONITOR_SERVER + MONITOR_TOKEN)')

    cols = []
    for c in vcs:
        if not c.get("host") or not c.get("user"):
            sys.exit(f"Thiếu host / user: {c.get('host') or c}")
        if not c["password"]:
            log(c["label"], f"Thiếu mật khẩu / token secret: đặt biến môi trường VCENTER_PASSWORD_{vc.env_key(c['label'])} — bỏ qua")
            continue
        pf = "proxmox" if c.get("type") == "proxmox" else "vmware"
        sink.platforms[str(c["host"]).lower()] = pf
        col = ProxmoxToInflux(c, sink) if pf == "proxmox" else VCenterToInflux(c, sink)
        col.status["platform"] = pf
        cols.append(col)
    if not cols and not web_cfg:
        sys.exit("Không có kết nối nào đủ thông tin để chạy")

    target = "màn hình (dry-run)" if args.dry_run else safe_target(ic)
    log("agent", f"Influx Agent {VERSION} '{name}': {len(cols)} kết nối trong file cấu hình"
        + (", + vCenter / Proxmox giao trên web admin" if web_cfg else "") + f" -> {target}")
    web = WebConfig(portal_url, portal_token, name, sink) if web_cfg else None
    reporter = PortalReporter(portal_url, portal_token, name, sink, cols, target, web) if portal_url and portal_token and not args.dry_run else None
    if portal_url and not portal_token:
        log("portal", "Có MONITOR_SERVER nhưng thiếu MONITOR_TOKEN (API key collector) — không báo trạng thái về web admin")
    threads = []
    for col in cols:
        th = threading.Thread(target=col.run, args=(args.once, False), daemon=True)
        th.start()
        threads.append(th)
        log(col.label, f"Bắt đầu theo dõi {'Proxmox' if col.status['platform'] == 'proxmox' else 'vCenter'} {col.cfg['host']}")

    if args.once:
        for th in threads:
            th.join()
        sink.heartbeat([dict(col.status, platform=col.status["platform"]) for col in cols])
        ok = sink.flush()
        if reporter:
            reporter.send()
        if not args.dry_run:
            log("agent", f"Đã ghi {sink.stats['written']} dòng" + ("" if ok else f", lỗi: {sink.stats['lastError']}"))
        sys.exit(0 if ok else 1)

    # docker stop / systemctl stop gửi SIGTERM: thoát êm để ghi nốt bộ đệm
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    flusher = threading.Thread(target=sink.loop, daemon=True)
    flusher.start()
    last_hb, last_report, last_portal, last_web = 0, time.time(), 0, 0
    try:
        while True:
            now = time.time()
            if web and now - last_web >= 30:
                last_web = now
                web.sync()
                try:
                    web.watchdog()
                except Exception as e:
                    log("agent", f"watchdog: {type(e).__name__}: {e}")
            if reporter and now - last_portal >= 30 and now - last_web >= 3:
                last_portal = now
                threading.Thread(target=reporter.send, daemon=True).start()
            time.sleep(5)
            now = time.time()
            if not args.dry_run:  # cap nhat cuon chieu: bao san sang khi vong doc dau da ghi het vao InfluxDB
                vc.mark_ready([col.status for col in cols] + (web.statuses() if web else []), not sink.buf)
            if now - last_hb >= 60:
                last_hb = now
                sink.heartbeat([col.status for col in cols] + ([dict(st, platform=st.get("platform") or "") for st in web.statuses()] if web else []))
            if now - last_report >= 600 and not args.dry_run:
                last_report = now
                st = sink.stats
                log("influxdb", f"Đã ghi {st['written']} dòng, chờ gửi {len(sink.buf)}, bỏ {st['dropped']}"
                    + (f", lỗi gần nhất: {st['lastError']}" if st["lastError"] else ""))
    except KeyboardInterrupt:
        pass
    finally:
        for col in cols:
            col.stop.set()
        if web:
            web.stop_all()
        sink.stop.set()
        sink.flush()


if __name__ == "__main__":
    main()
