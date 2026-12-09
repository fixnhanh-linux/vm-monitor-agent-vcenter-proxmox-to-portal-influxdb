# vm-monitor-agent-vcenter-proxmox-to-portal-influxdb

**Agent lấy số liệu CPU, RAM, Disk, mạng, Disk I/O của máy ảo từ VMware vCenter và Proxmox VE**, rồi:

- **gửi về web admin VM Monitor** (portal), hoặc
- **ghi thẳng vào InfluxDB** (định dạng Telegraf vSphere: `vsphere_*` / `proxmox_*`), không cần web admin, dùng ngay với Grafana.

Không cài gì vào máy ảo: agent đọc qua API của vCenter (cổng 443) / Proxmox (cổng 8006) bằng tài khoản **chỉ đọc**, chỉ **gọi ra**, không mở cổng nào vào trong.

## Cài nhanh

Tải [`vm-monitor-agent-vcenter-proxmox-to-portal-influxdb.zip`](../../releases/latest) ở trang Releases, giải nén rồi chạy menu:

| Máy | Lệnh |
|---|---|
| Linux | `sudo ./setup.sh` |
| Windows (PowerShell *Run as Administrator*) | `powershell -ExecutionPolicy Bypass -File .\setup.ps1` |

Menu hỏi từng bước (địa chỉ, tài khoản, mật khẩu nhập ẩn), kiểm tra kết nối, cho chọn chạy bằng **Docker** hoặc **service** (systemd / Task Scheduler), giới hạn **CPU / RAM**, rồi chạy luôn.

| Cần | |
|---|---|
| Đọc vCenter | tài khoản vCenter vai trò *Read-only* (vd `monitor@vsphere.local`) |
| Đọc Proxmox | API token, role *PVEAuditor* ở path `/` (vd `monitor@pve!portal`) |
| Chạy bằng Docker | Docker + `docker compose` |
| Chạy bằng service | Python 3.10+ (Linux: `python3-venv`), mạng ra pypi.org lần đầu để cài `pyvmomi` |

---

# Chi tiết

Agent đặt **trong mạng của mỗi site**: đọc số liệu VM / host ESXi / datastore từ **vCenter** của site (API VMware, cổng 443 — không cài gì vào VM) rồi gửi về **web admin**. Agent chỉ **gọi ra**, không mở cổng nào vào site.

Danh sách vCenter, mật khẩu vCenter, Guest Operations… khai báo trên web admin (*Cài đặt → vCenter*); agent tự lấy về mỗi 30 giây bằng API key — thêm / đổi vCenter không phải sửa gì trên máy agent.

## Mã nguồn

```
agent-docker/
├─ collector/
│  ├─ vcenter_collector.py   lấy danh sách vCenter từ web admin, đọc số liệu (pyVmomi), gửi về theo lô
│  ├─ proxmox_collector.py   đọc số liệu Proxmox VE qua API token
│  ├─ influx_agent.py        (tuỳ chọn) ghi thẳng InfluxDB, không cần web admin — xem cuối trang
│  └─ guest_df.py            (tuỳ chọn) chạy df trong VM Linux qua VMware Tools để có dung lượng ổ chính xác
├─ requirements.txt          pyvmomi
├─ Dockerfile                python:3.12-slim, chạy bằng user không phải root
├─ docker-compose.yml
├─ setup.sh / setup.ps1      menu cài đặt (Linux / Windows), windows/run-agent.ps1 chạy nền trên Windows
├─ .env.example              MONITOR_SERVER, MONITOR_TOKEN, MONITOR_INSECURE, TZ
└─ build-image.ps1           build + xuất vm-monitor-agent.tar mang sang site không có internet
```

## Số liệu lấy từ đâu

| Số liệu | Nguồn trong vCenter |
|---|---|
| CPU %, RAM %, Network, Disk đọc / ghi | bộ đếm hiệu năng realtime (mẫu 20 giây) |
| Bật / tắt, IP, hệ điều hành, vCPU, RAM | cấu hình VM + VMware Tools |
| Dung lượng từng phân vùng | VMware Tools (hoặc `df` qua Guest Operations nếu bật) |
| Cluster, host, folder, tag, attribute | inventory vCenter + vSphere Tag API |
| Host ESXi, datastore | số liệu host / datastore |

## Cài bằng menu (nhanh nhất)

| Máy | Lệnh |
|---|---|
| Linux | `sudo ./setup.sh` |
| Windows (PowerShell *Run as Administrator*) | `powershell -ExecutionPolicy Bypass -File .\setup.ps1` |

```
══════════ VM Monitor Agent ══════════
  Gửi về web admin : service vm-monitor-collector: active
  Influx Agent     : chưa cài
──────────────────────────────────────
  1) Cài / cập nhật agent GỬI VỀ WEB ADMIN (portal)
  2) Cài / cập nhật agent GHI THẲNG INFLUXDB (không cần web admin)
  3) Influx Agent: thêm vCenter / Proxmox
  4) Influx Agent: xem / xoá vCenter, Proxmox
  5) Influx Agent: ghi thử InfluxDB
  6) Xem log
  7) Khởi động lại agent
  8) Gỡ cài đặt
  0) Thoát
```

- **1 — Gửi về web admin**: hỏi địa chỉ web admin + API key collector, kiểm tra key rồi chạy. vCenter / Proxmox khai báo trên web admin.
- **2 — Ghi thẳng InfluxDB**: hỏi InfluxDB (2.x token hoặc 1.x database), ghi thử 1 điểm, thêm vCenter / Proxmox đầu tiên rồi chạy.
- Cả hai đều hỏi giới hạn **CPU / RAM** (mặc định 1 CPU / 512 MB), xem mục *Giới hạn tài nguyên*.
- Mỗi kiểu chọn **Docker** (khi máy có `docker compose`) hoặc **chạy nền**:

| | Linux | Windows |
|---|---|---|
| Chạy nền | service systemd `vm-monitor-collector` / `vm-monitor-influx-agent`, user `vmagent` | Task Scheduler (tài khoản SYSTEM): *VM Monitor Agent - web admin* / *- InfluxDB* |
| Mã + Python venv | `/opt/vm-monitor-agent` | `C:\VMMonitorAgent\app`, `C:\VMMonitorAgent\venv` |
| Cấu hình + bí mật | `/etc/vm-monitor-agent` (`*.env` quyền 600) | `C:\VMMonitorAgent\*.env` (chỉ SYSTEM + Administrators) |
| Log | `journalctl -u <service>`, `/var/lib/vm-monitor-agent` | `C:\VMMonitorAgent\data` |
| Cần | python3 + python3-venv | Python 3.10+ (python.org) |
| Docker | `.env` / `.env.influx` / `influx-agent.json` cạnh script | như Linux (Docker Desktop) |

Chạy nền cần tải `pyvmomi` từ pypi.org lần đầu; máy không có internet thì dùng Docker với image nạp từ `vm-monitor-agent.tar`.
Mật khẩu nhập ẩn, không hiện trên màn hình và không ghi vào log. Chạy lại menu để đổi cấu hình (Enter = giữ mật khẩu / token cũ).

## Truy vấn Flux (Grafana / InfluxDB)

Thư mục [`flux/`](flux/) có 14 truy vấn dùng ngay cho dữ liệu agent ghi vào InfluxDB: CPU, RAM, mạng, Disk I/O, dung lượng ổ và phân vùng, top 10 VM, uptime, host, datastore, agent còn chạy không, VM ngừng báo số liệu. Xem [`flux/README.md`](flux/README.md).

## Giới hạn tài nguyên (CPU / RAM)

Menu cài đặt hỏi **CPU tối đa** và **RAM tối đa** (mặc định **1 CPU / 512 MB**) để agent không thể ăn hết máy khi có sự cố.

| Chạy bằng | Giới hạn | Đổi |
|---|---|---|
| Docker | `cpus`, `mem_limit`, `pids_limit: 200` trong compose | `AGENT_CPUS` / `AGENT_MEM` (web admin), `INFLUX_AGENT_CPUS` / `INFLUX_AGENT_MEM` (Influx Agent) trong `.env` cạnh compose → `docker compose up -d` |
| systemd (Linux) | `CPUQuota`, `MemoryMax`, `TasksMax=200` trong unit | chạy lại `setup.sh` mục 1 / 2 |
| Task Scheduler (Windows) | không giới hạn | dùng Docker nếu cần giới hạn |

Đo thử: Influx Agent quét **1.500 VM** Proxmox mỗi 20 giây dùng khoảng **106 MB RAM**, CPU gần 0% giữa các vòng; InfluxDB sập vẫn giữ bộ đệm, RAM tăng chậm (`maxBufferLines` mặc định 200.000 dòng ≈ 60 MB).
Gợi ý: vài trăm VM `256m`; đến khoảng 2.000 VM `512m`; vCenter vài nghìn VM hoặc bật *Đọc trong VM* cho nhiều VM `1g`. Vượt giới hạn RAM thì agent bị khởi động lại (xem log).

## Triển khai một site

1. Web admin → *Cài đặt → vCenter → ＋ Thêm collector cho site ở xa* → đặt tên (vd `site-hn`) → copy **API key**.
2. Trên máy có Docker trong mạng site (thấy được vCenter, gọi ra được web admin):
   ```bash
   cp .env.example .env      # điền MONITOR_SERVER, MONITOR_TOKEN
   docker compose up -d       # tự build image từ thư mục này
   docker compose logs -f     # thấy "Portal nhận diện collector này là 'site-hn'" là xong
   ```
   Máy không có internet: trên máy khác chạy `build-image.ps1`, mang `vm-monitor-agent.tar` sang rồi `docker load -i vm-monitor-agent.tar`.
3. Web admin → thêm / sửa vCenter của site → **Chạy bởi collector** = `site-hn` → nhập mật khẩu vCenter → Lưu.

| Biến | Ý nghĩa |
|---|---|
| `MONITOR_SERVER` | địa chỉ web admin mà agent gọi tới được (IP public / domain / VPN) |
| `MONITOR_TOKEN` | API key vai trò `collector` (tên collector = tên key) |
| `MONITOR_INSECURE` | `1` = không kiểm tra chứng chỉ HTTPS (web admin dùng chứng chỉ tự ký) |
| `TZ` | múi giờ trong log |

Cập nhật: build image mới → `docker compose up -d`. Thu hồi: xoá collector trên web admin, key mất hiệu lực ngay.

## Influx Agent — ghi thẳng InfluxDB, không cần web admin

Dùng khi chỉ cần số liệu trong **InfluxDB / Grafana**, không cần portal: `collector/influx_agent.py` dùng lại collector vCenter + Proxmox ở trên, nhưng **ghi thẳng InfluxDB** thay vì gửi về web admin.

- Định dạng giống plugin vSphere của Telegraf (giống portal khi chọn schema "telegraf"): VMware `vsphere_vm_*`, `vsphere_host_*`, `vsphere_datastore_disk`; Proxmox `proxmox_vm_*`, `proxmox_node_*`, `proxmox_storage_disk`; tag `platform`. Dashboard Grafana / truy vấn Flux đang dùng chạy tiếp được.
- `vm_agent` (mỗi 60 s): `ok`, `vms`, `running`, `hosts`, `datastores`, `pending` theo từng vCenter / Proxmox, dùng để cảnh báo agent ngừng chạy.
- InfluxDB 2.x / 3.x (token) và 1.x (database, user). Lỗi mạng thì giữ trong bộ đệm (`maxBufferLines`) và gửi lại.
- Không có các tính năng của portal: khách hàng, cảnh báo, báo cáo, web khách.

| File | Dùng cho |
|---|---|
| `influx-agent.example.json` | cấu hình: InfluxDB + danh sách vCenter / Proxmox (`type`: `vmware` / `proxmox`) |
| `.env.influx.example` | bí mật: `INFLUX_TOKEN` (hoặc `INFLUX_USERNAME` + `INFLUX_PASSWORD`), `VCENTER_PASSWORD_<SITE>` |
| `docker-compose.influx.yml` | chạy bằng Docker (cùng image `vm-monitor-agent`) |
| `influx/vm-monitor-influx-agent.service` | Linux systemd, không dùng Docker |
| `influx/run-influx-agent.ps1` | Windows, không dùng Docker |

Docker:

```bash
cp influx-agent.example.json influx-agent.json     # sửa InfluxDB + vCenter / Proxmox
cp .env.influx.example .env.influx                 # điền token, mật khẩu
docker compose -f docker-compose.influx.yml run --rm influx-agent --test             # ghi thử 1 điểm
docker compose -f docker-compose.influx.yml run --rm influx-agent --once --dry-run   # in line protocol, không ghi
docker compose -f docker-compose.influx.yml up -d && docker compose -f docker-compose.influx.yml logs -f
```

Không dùng Docker: `pip install pyvmomi`, rồi `python collector/influx_agent.py --config influx-agent.json` (biến môi trường như `.env.influx`). Hướng dẫn cài service ở đầu `influx/vm-monitor-influx-agent.service` và `influx/run-influx-agent.ps1`.

| Cấu hình `influxdb` | Ý nghĩa |
|---|---|
| `url`, `version` | `http://influxdb:8086`; `2` (mặc định) hoặc `1` |
| `org`, `bucket` / `database`, `retentionPolicy` | đích ghi (2.x / 1.x) |
| `include` | chỉ ghi các measurement này (tên `vsphere_*`; Proxmox tương ứng cũng được ghi). Rỗng = ghi tất cả |
| `batchSeconds`, `maxBufferLines` | gửi mỗi N giây; số dòng tối đa giữ lại khi InfluxDB lỗi |
| `insecure` | `true` = bỏ kiểm tra chứng chỉ HTTPS của InfluxDB |
| `heartbeat` | `false` = không ghi `vm_agent` |

Mỗi mục trong `vcenters` dùng các khoá giống collector: `host`, `port`, `user`, `site`, `include`, `exclude`, `prefix`, `interval`, `sendPoweredOff`, `guestOps`. Proxmox: `user` = `monitor@pve!portal`, mật khẩu = Secret của API token.
