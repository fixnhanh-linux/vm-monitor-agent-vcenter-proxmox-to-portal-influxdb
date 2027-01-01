# vm-monitor-agent-vcenter-proxmox-to-portal-influxdb

**Agent lấy số liệu CPU, RAM, Disk, mạng, Disk I/O của máy ảo từ VMware vCenter và Proxmox VE**, rồi:

- **gửi về web admin VM Monitor** (portal), hoặc
- **ghi thẳng vào InfluxDB** (định dạng Telegraf vSphere: `vsphere_*` / `proxmox_*`) để vẽ bằng Grafana, không cần web admin.

Không cài gì vào máy ảo. Agent đọc qua API của vCenter (cổng 443) / Proxmox (cổng 8006) bằng tài khoản **chỉ đọc**. Agent chỉ **gọi ra**, không mở cổng nào để bên ngoài gọi vào.

## Mục lục

1. [Sơ đồ hoạt động](#1-sơ-đồ-hoạt-động)
2. [Chọn cách dùng](#2-chọn-cách-dùng)
3. [Chuẩn bị](#3-chuẩn-bị)
4. [Tải về](#4-tải-về)
5. [Cài bằng menu](#5-cài-bằng-menu-khuyên-dùng)
6. [Cài thủ công bằng Docker, build image](#6-cài-thủ-công-bằng-docker)
7. [File cấu hình](#7-file-cấu-hình)
8. [Kiểm tra agent chạy đúng](#8-kiểm-tra-agent-chạy-đúng)
9. [Grafana + truy vấn Flux](#9-grafana--truy-vấn-flux)
10. [Giới hạn CPU / RAM](#10-giới-hạn-cpu--ram)
11. [Cập nhật, gỡ cài đặt](#11-cập-nhật-gỡ-cài-đặt)
12. [Xử lý lỗi thường gặp](#12-xử-lý-lỗi-thường-gặp)
13. [Cấu trúc mã nguồn](#13-cấu-trúc-mã-nguồn)
14. [Bảo mật](#14-bảo-mật)

---

## 1. Sơ đồ hoạt động

Mỗi vCenter / Proxmox có **2 đường đi** của dữ liệu, tuỳ cách dùng.

**Cách A: vCenter → Agent → Web admin**

![vCenter → Agent → Web admin](docs/so-do-1-vcenter-web-admin.png)

**Cách B: vCenter → Agent → InfluxDB → Grafana** (không cần web admin)

![vCenter → Agent → InfluxDB → Grafana](docs/so-do-2-vcenter-influxdb.png)

Proxmox đi đúng 2 đường trên, chỉ khác cổng **8006** và đăng nhập bằng **API token**. Một agent đọc được nhiều vCenter và Proxmox cùng lúc. File gốc để sửa sơ đồ (draw.io): [`docs/so-do-1-vcenter.drawio`](docs/so-do-1-vcenter.drawio).

| Bước | Ai gọi ai | Cổng | Bao lâu một lần |
|---|---|---|---|
| Lấy cấu hình | Agent → web admin (cách A) hoặc đọc file trên máy (cách B) | cổng của web admin | 30 giây |
| Đọc số liệu | Agent → vCenter / Proxmox | 443 / 8006 | 20 giây |
| Gửi số liệu | Agent → web admin hoặc InfluxDB | cổng web admin / 8086 | 20 giây / 10 giây |

## 2. Chọn cách dùng

| | **A — Gửi về web admin** | **B — Ghi thẳng InfluxDB** |
|---|---|---|
| Khi nào dùng | Đã có web admin VM Monitor | Chỉ cần số liệu trong InfluxDB / Grafana |
| Khai báo vCenter / Proxmox | Trên web admin (*Cài đặt → vCenter / ESXi* hoặc *Proxmox*) | Bằng menu trên máy agent (file `influx-agent.json`), hoặc trên web admin nếu agent kết nối web |
| Xác thực | API key vai trò `collector` | Token InfluxDB (2.x) hoặc user / mật khẩu (1.x) |
| Cảnh báo, báo cáo, web khách | Có (trên web admin) | Không, tự làm bằng Grafana |
| Hiện trên web admin | Có, kèm số liệu VM | Tuỳ chọn: trạng thái agent + quản lý vCenter / Proxmox trên web, số liệu VM vẫn chỉ ở InfluxDB (xem [Influx Agent ở web admin](#influx-agent-ở-web-admin)) |
| Service / container | `vm-monitor-collector` | `vm-monitor-influx-agent` |

Có thể chạy **cả hai** trên cùng một máy.

## 3. Chuẩn bị

### Máy chạy agent

- Linux (Ubuntu / Debian / RHEL…) hoặc Windows 10/11 / Server.
- Đặt **trong mạng thấy được vCenter / Proxmox**, và gọi ra được web admin hoặc InfluxDB.
- Chọn một trong hai:
  - **Docker** + `docker compose` (Linux: Docker Engine, Windows: Docker Desktop).
  - **Python 3.10+**. Linux cần thêm `python3-venv`. Lần đầu cần mạng ra pypi.org để cài `pyvmomi`.
- Tài nguyên: 1 CPU, 512 MB RAM là đủ cho khoảng 2.000 VM.

### Tài khoản vCenter (chỉ đọc)

1. vSphere Client → *Administration → Single Sign On → Users and Groups* → tạo user, ví dụ `monitor@vsphere.local`.
2. *Administration → Access Control → Global Permissions* → **Add** → chọn user, role **Read-only**, tick **Propagate to children**.

### API token Proxmox (chỉ đọc)

Chạy trên shell của một node Proxmox, từng lệnh:

```bash
pveum user add monitor@pve
```

```bash
pveum acl modify / --users monitor@pve --roles PVEAuditor
```

```bash
pveum user token add monitor@pve portal --privsep 0
```

Lệnh cuối in ra **Secret** của token. Secret chỉ hiện 1 lần, lưu lại ngay. Khi agent hỏi:
- user = `monitor@pve!portal`
- mật khẩu = Secret vừa lưu.

Muốn có **ổ đĩa + IP** của VM thì tài khoản phải đọc được QEMU Guest Agent. Web báo "thiếu quyền đọc Guest Agent" thì tạo thêm role (Proxmox 9):

```bash
pveum role add VMMonAgent --privs VM.GuestAgent.Audit
```

Proxmox 8 thay bằng `--privs VM.Monitor`. Rồi gán:

```bash
pveum acl modify / --users monitor@pve --roles VMMonAgent
```

### Cách A: API key trên web admin

Web admin → *Cài đặt → Collector (agent) → ＋ Thêm collector* → đặt tên (vd `site-a`) → copy **API key**.

### Cách B: InfluxDB

- **InfluxDB 2.x / 3.x**: tạo bucket (vd `vm-monitor`) và một **API token có quyền ghi** bucket đó (*Load Data → API Tokens → Custom API Token → Write: vm-monitor*). Ghi lại tên org.
- **InfluxDB 1.x**: database (vd `vm_monitor`) + user có quyền WRITE.

## 4. Tải về

**Cách 1: git clone** (dễ cập nhật về sau)

Linux:

```bash
sudo apt install -y git
```

```bash
git clone https://github.com/fixnhanh-linux/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb.git
```

```bash
cd vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
```

Windows (PowerShell):

```powershell
git clone https://github.com/fixnhanh-linux/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb.git
```

```powershell
cd vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
```

**Cách 2: file zip**

Tải [`vm-monitor-agent-vcenter-proxmox-to-portal-influxdb.zip`](https://github.com/fixnhanh-linux/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb/releases/latest) ở trang **Releases**, rồi giải nén. Trên Linux:

```bash
unzip vm-monitor-agent-vcenter-proxmox-to-portal-influxdb.zip
```

```bash
cd vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
```

## 5. Cài bằng menu (khuyên dùng)

| Máy | Lệnh (chạy trong thư mục vừa tải) |
|---|---|
| Linux | `sudo ./setup.sh` |
| Windows (PowerShell **Run as Administrator**) | `powershell -ExecutionPolicy Bypass -File .\setup.ps1` |

Linux chạy bằng service (không dùng Docker) cần Python 3 + venv. Máy chưa có thì menu hỏi **cài ngay** (Ubuntu / Debian / RHEL), hoặc tự cài trước:

```bash
sudo apt install -y python3 python3-venv
```

Menu `setup.sh` hiện chữ **tiếng Việt không dấu**, để terminal / font không có tiếng Việt (PuTTY, console cũ) vẫn đọc được.

Màn hình menu:

```
══════════ VM Monitor Agent ══════════
  Gửi về web admin : chưa cài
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

### Mục 1: Gửi về web admin (cách A)

1. Chọn chạy bằng **Docker** hoặc **service**. Menu chỉ hỏi Docker khi máy có `docker compose`.
2. Nhập địa chỉ web admin (vd `https://monitor.example.com:3443`) và API key.
3. Menu kiểm tra key ngay. Báo ✔ là đúng.
4. Nhập giới hạn CPU / RAM. Nhấn Enter để giữ mặc định 1 CPU / 512 MB.
5. Agent chạy. Sau đó vào web admin, thêm vCenter / Proxmox và chọn **Chạy bởi collector** = tên collector.

### Mục 2: Ghi thẳng InfluxDB (cách B)

1. Chọn chạy bằng Docker hoặc service.
2. Nhập thông tin InfluxDB:
   - Phiên bản 2: URL, org, bucket, token.
   - Phiên bản 1: URL, database, user, mật khẩu.
3. Nhập tên agent và giới hạn CPU / RAM.
4. (Tuỳ chọn) **Kết nối web admin**: trả lời `y`, nhập địa chỉ web admin và API key collector. Menu kiểm tra key ngay. Agent sẽ báo trạng thái và nhận vCenter / Proxmox giao trên web. Xem [Influx Agent ở web admin](#influx-agent-ở-web-admin).
5. Menu ghi thử 1 điểm vào InfluxDB. Báo ✔ là kết nối đúng.
6. Thêm vCenter / Proxmox đầu tiên (đã kết nối web thì tuỳ chọn, có thể khai báo trên web thay vì ở đây):
   - Loại: `1` = vCenter, `2` = Proxmox.
   - Địa chỉ, cổng.
   - User: `monitor@vsphere.local` (vCenter) hoặc `monitor@pve!portal` (Proxmox).
   - Tên site, mật khẩu hoặc Secret.
7. Agent chạy. Thêm vCenter / Proxmox khác bằng **mục 3**.

Lưu ý:
- Mật khẩu và token nhập ẩn, không hiện trên màn hình và không ghi vào log.
- Muốn đổi cấu hình thì chạy lại mục đó. Câu nào nhấn Enter thì giữ giá trị cũ.

### Agent được cài vào đâu

| | Linux | Windows |
|---|---|---|
| Chạy nền | systemd: `vm-monitor-collector`, `vm-monitor-influx-agent` (user `vmagent`) | Task Scheduler (SYSTEM): *VM Monitor Agent - web admin*, *VM Monitor Agent - InfluxDB* |
| Mã + Python | `/opt/vm-monitor-agent` | `C:\VMMonitorAgent\app`, `C:\VMMonitorAgent\venv` |
| Cấu hình + mật khẩu | `/etc/vm-monitor-agent` (`*.env` quyền 600) | `C:\VMMonitorAgent\*.env` (chỉ SYSTEM + Administrators) |
| Log | `journalctl -u <service>`, `/var/lib/vm-monitor-agent` | `C:\VMMonitorAgent\data` |
| Chạy bằng Docker | `.env`, `.env.influx`, `influx-agent.json` nằm cạnh `setup.sh` | như Linux |

### Influx Agent ở web admin

Influx Agent (cách B) có thể **kết nối web admin** bằng API key collector. Khi đó một web admin quản lý được **mọi agent**, kể cả agent chỉ ghi InfluxDB:

| | Influx Agent không kết nối web | Influx Agent kết nối web |
|---|---|---|
| Khai báo vCenter / Proxmox | menu mục 3 / 4 trên máy agent | **trên web admin** (Chạy bởi collector = API key này), và / hoặc menu mục 3 / 4 |
| Thêm / sửa / tắt / xoá, đổi mật khẩu, đổi site | trên máy agent | **trên web**, agent làm theo trong 30 giây |
| Theo dõi trạng thái agent | log, `vm_agent` trong InfluxDB | thêm bảng *Collector* trên web |
| Số liệu VM | InfluxDB | vẫn **chỉ InfluxDB** (không hiện trong danh sách VM của web) |

**Bật:** menu mục 2, trả lời `y` ở câu *Báo trạng thái agent về web admin*, nhập địa chỉ web admin và API key. Menu kiểm tra key ngay. Khi đã kết nối web, menu không bắt khai báo vCenter trên máy agent nữa. Hoặc tự thêm vào `.env.influx` rồi khởi động lại agent:

```
MONITOR_SERVER=https://monitor.example.com:3443
MONITOR_TOKEN=api-key-collector
MONITOR_INSECURE=0
```

**Giao vCenter / Proxmox cho Influx Agent trên web:**
1. Web admin → *Cài đặt → vCenter / ESXi → ＋ Thêm vCenter / ESXi*, hoặc *Cài đặt → Proxmox → ＋ Thêm Proxmox*.
2. **Chạy bởi collector** = collector của Influx Agent (danh sách ghi rõ *Influx Agent — số liệu vào InfluxDB*).
3. Điền địa chỉ, tài khoản, mật khẩu, site → Lưu. Khoảng 30 giây sau agent nhận và bắt đầu ghi InfluxDB với tag `site` đúng tên vừa đặt.

Trên web, mỗi vCenter / Proxmox đó hiện trạng thái (đang chạy, lỗi, số VM, lần cập nhật) kèm nhãn **Influx Agent → InfluxDB**. Bảng *Collector* hiện agent (đang chạy / mất kết nối, máy, IP), InfluxDB đang ghi (đã ghi, chờ gửi, lỗi) và các vCenter khai báo trên máy agent.

Lưu ý:
- Cần web admin **v1.2.11 trở lên** để nhận vCenter từ web (v1.2.9–v1.2.10 chỉ hiện trạng thái).
- Không muốn nhận vCenter từ web mà chỉ báo trạng thái: thêm `INFLUX_AGENT_WEB_CONFIG=0` vào `.env.influx`.
- Một vCenter chỉ nên khai báo **một nơi** (web hoặc máy agent), tránh bị đọc 2 lần.
- Mật khẩu vCenter đi từ web xuống agent, nên địa chỉ web admin phải là **HTTPS** nếu đi qua internet.

### Agent ở mạng nội bộ, web admin public

Agent dùng IP nội bộ (sau NAT / router) vẫn đẩy được lên web admin có địa chỉ public: agent **chỉ gọi ra**, web admin không bao giờ kết nối vào agent, nên **không mở port nào ở site**.

```
  SITE (IP nội bộ, sau NAT)                    WEB ADMIN (public, HTTPS)
  vCenter / Proxmox ◄── Agent 192.168.x.x ──────► https://monitor.example.com
                          ├ mỗi 30s: hỏi danh sách vCenter + mật khẩu
                          ├ mỗi 20s: gửi số liệu (cách A)
                          └ mỗi 30s: báo trạng thái
```

1. **Web admin:** chạy HTTPS (HTTPS có sẵn ở cổng 3443, hoặc nginx / Caddy ở 443); firewall server cho vào cổng đó (biết IP public các site thì chỉ cho các IP đó); có tài khoản admin + 2FA.
2. **Kiểm tra từ máy agent** (thay địa chỉ và key):

   ```bash
   curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer <API key>" https://monitor.example.com:3443/api/v1/collector/config
   ```

   `200` = thông · `401` = mạng thông nhưng sai key · `000` = không tới được (sai địa chỉ / cổng, site chặn chiều ra, hoặc chứng chỉ tự ký: thử thêm `-k`).
3. **Cài agent bằng menu**, nhập địa chỉ public đó. Chứng chỉ tự ký thì trả lời `y` ở câu *bỏ kiểm tra HTTPS*.
4. Trên web, bảng *Collector* hiện agent **Đang chạy**; cột IP là IP public của site (sau NAT), không phải IP nội bộ của agent — bình thường.

Không có IP public: dùng Cloudflare Tunnel trên server web admin (`monitor.ten-mien.com` → `http://localhost:3000`), VPN site-to-site, hoặc Tailscale / WireGuard; agent dùng địa chỉ tương ứng. Không mở cổng 3000 bằng HTTP ra internet.

Agent chỉ dùng 4 đường dẫn: `/api/v1/collector/config`, `/api/v1/collector/status`, `/api/v1/report`, `/api/v1/hosts/report`. Có thể cho reverse proxy chỉ mở các đường dẫn này ra internet, còn trang quản trị chỉ truy cập qua mạng nội bộ / VPN.

## 6. Cài thủ công bằng Docker

Không muốn dùng menu thì làm tay như dưới. Mỗi khung là một lệnh.

### Cách A: gửi về web admin

```bash
cp .env.example .env
```

Sửa `.env`: điền `MONITOR_SERVER` (địa chỉ web admin) và `MONITOR_TOKEN` (API key).

```bash
docker compose up -d
```

```bash
docker compose logs -f
```

Thấy dòng `Portal nhận diện collector này là '...'` là xong.

### Cách B: ghi thẳng InfluxDB

```bash
cp influx-agent.example.json influx-agent.json
```

```bash
cp .env.influx.example .env.influx
```

Sửa 2 file trên (xem [mục 7](#7-file-cấu-hình)), rồi ghi thử 1 điểm:

```bash
docker compose -f docker-compose.influx.yml run --rm influx-agent --test
```

Xem trước dữ liệu sẽ ghi (không ghi thật):

```bash
docker compose -f docker-compose.influx.yml run --rm influx-agent --once --dry-run
```

Chạy nền:

```bash
docker compose -f docker-compose.influx.yml up -d
```

```bash
docker compose -f docker-compose.influx.yml logs -f
```

### Build image Docker

Không phải build riêng: `docker compose up -d` (và menu cài đặt) **tự build** image `vm-monitor-agent:latest` từ `Dockerfile` trong thư mục này nếu máy chưa có. Image dùng chung cho cách A và cách B.

Muốn build tay (vd sau khi `git pull` hoặc sửa mã), đứng trong thư mục repo, chạy:

```bash
docker build -t vm-monitor-agent:latest .
```

Rồi chạy lại container để dùng image mới, cách A:

```bash
docker compose up -d --force-recreate
```

Cách B:

```bash
docker compose -f docker-compose.influx.yml up -d --force-recreate
```

Kiểm tra image vừa build:

```bash
docker run --rm --entrypoint python vm-monitor-agent:latest /app/influx_agent.py --help
```

Image dựa trên `python:3.12-slim`, chỉ cài thêm `pyvmomi`, chạy bằng user không phải root (khoảng 200 MB). Lúc build cần mạng ra Docker Hub và pypi.org.

### Máy không có internet

Build trên máy có internet, xuất ra file `.tar`, mang sang máy không có internet rồi nạp vào.

1. Trên máy có internet, build và xuất image.

   - Linux, từng lệnh:

     ```bash
     docker build -t vm-monitor-agent:latest .
     ```

     ```bash
     docker save -o vm-monitor-agent.tar vm-monitor-agent:latest
     ```

   - Windows: chạy `build-image.ps1`, script làm cả hai bước trên:

     ```powershell
     powershell -ExecutionPolicy Bypass -File .\build-image.ps1
     ```

2. Chép sang máy không có internet: file `vm-monitor-agent.tar` và cả thư mục repo (hoặc file zip ở Releases).
3. Trên máy đó, nạp image:

   ```bash
   docker load -i vm-monitor-agent.tar
   ```

4. Chạy menu `sudo ./setup.sh` và chọn Docker, hoặc làm như phần trên. Image đã có sẵn nên không cần mạng để build.

Chạy bằng service (không dùng Docker) cần mạng ra pypi.org khi cài lần đầu để tải `pyvmomi`. Máy không có internet thì dùng Docker như trên.

## 7. File cấu hình

Dùng menu thì **không phải sửa tay** các file này. Phần dưới để hiểu và để sửa khi cần.

### `.env` (cách A)

| Biến | Ý nghĩa |
|---|---|
| `MONITOR_SERVER` | địa chỉ web admin mà agent gọi tới được (IP public / domain / VPN) |
| `MONITOR_TOKEN` | API key vai trò `collector` |
| `MONITOR_INSECURE` | `1` = bỏ kiểm tra chứng chỉ HTTPS (web admin dùng chứng chỉ tự ký) |
| `TZ` | múi giờ trong log, vd `Asia/Ho_Chi_Minh` |
| `AGENT_CPUS`, `AGENT_MEM` | giới hạn CPU / RAM container cách A, vd `1.0`, `512m` |
| `INFLUX_AGENT_CPUS`, `INFLUX_AGENT_MEM` | giới hạn CPU / RAM container cách B |

### `influx-agent.json` (cách B)

```json
{
  "name": "influx-agent-site-a",
  "influxdb": {
    "url": "http://influxdb.example.local:8086",
    "version": 2,
    "org": "my-org",
    "bucket": "vm-monitor",
    "include": [],
    "batchSeconds": 10,
    "maxBufferLines": 200000,
    "insecure": false,
    "heartbeat": true
  },
  "vcenters": [
    {
      "type": "vmware",
      "host": "vcenter.example.local",
      "user": "monitor@vsphere.local",
      "site": "site-a",
      "include": ["*"],
      "exclude": ["vCLS-*"]
    },
    {
      "type": "proxmox",
      "host": "pve1.example.local",
      "user": "monitor@pve!portal",
      "site": "site-b"
    }
  ]
}
```

- Các dòng thụt vào nằm **bên trong** khối `{ }` hoặc `[ ]` phía trên nó. Với JSON, thụt dòng chỉ để dễ đọc. Cái bắt buộc đúng là **dấu phẩy và ngoặc**: giữa các khối có dấu phẩy, khối cuối cùng **không** có.
- Mỗi khối trong `vcenters` là **một vCenter hoặc một Proxmox**.
- **Không** ghi mật khẩu vào file này.

| Khoá `influxdb` | Ý nghĩa |
|---|---|
| `url`, `version` | địa chỉ InfluxDB; `2` (mặc định, dùng cho cả 3.x) hoặc `1` |
| `org`, `bucket` | đích ghi của InfluxDB 2.x |
| `database`, `username`, `retentionPolicy` | đích ghi của InfluxDB 1.x |
| `include` | chỉ ghi các measurement này (tên `vsphere_*`). Để `[]` = ghi tất cả |
| `batchSeconds` | gộp rồi gửi mỗi N giây |
| `maxBufferLines` | số dòng tối đa giữ lại khi InfluxDB lỗi, gửi lại sau |
| `insecure` | `true` = bỏ kiểm tra chứng chỉ HTTPS của InfluxDB |
| `heartbeat` | `false` = không ghi `vm_agent` |

| Khoá mỗi vCenter / Proxmox | Ý nghĩa |
|---|---|
| `type` | `vmware` hoặc `proxmox` |
| `host`, `port` | địa chỉ; cổng mặc định 443 (vCenter) / 8006 (Proxmox) |
| `user` | vCenter: `monitor@vsphere.local`; Proxmox: `monitor@pve!portal` |
| `site` | tên site, ghi vào tag `site`; quyết định luôn tên biến mật khẩu |
| `include`, `exclude` | lọc theo tên VM, dùng được dấu `*`, vd `"exclude": ["vCLS-*", "test-*"]` |
| `interval` | đọc mỗi N giây (mặc định 20) |
| `insecure` | mặc định `true` (vCenter / Proxmox thường dùng chứng chỉ tự ký); `false` = kiểm tra chứng chỉ |
| `guestOps` | đọc dung lượng ổ bên trong VM qua VMware Tools, xem đầu file `collector/guest_df.py` |

InfluxDB chỉ nhận số liệu của **VM đang chạy** (giống Telegraf).

### `.env.influx` (cách B, mật khẩu)

```
INFLUX_TOKEN=token-ghi-bucket
VCENTER_PASSWORD_SITE_A=mat-khau-vcenter
VCENTER_PASSWORD_SITE_B=secret-cua-token-proxmox
TZ=Asia/Ho_Chi_Minh
```

- Mỗi dòng có dạng `TÊN=giá trị`, **sát lề trái, không thụt dòng**, không có dấu cách quanh `=`.
- Tên biến mật khẩu là `VCENTER_PASSWORD_` + tên site **viết hoa**; ký tự không phải chữ hoặc số đổi thành `_`. Ví dụ site `site-a` dùng biến `VCENTER_PASSWORD_SITE_A`.
- InfluxDB 1.x thì dùng `INFLUX_USERNAME` + `INFLUX_PASSWORD` thay cho `INFLUX_TOKEN`.
- (Tuỳ chọn) `MONITOR_SERVER`, `MONITOR_TOKEN`, `MONITOR_INSECURE`: kết nối web admin (báo trạng thái, nhận vCenter / Proxmox từ web); `INFLUX_AGENT_WEB_CONFIG=0` = chỉ báo trạng thái. Xem [Influx Agent ở web admin](#influx-agent-ở-web-admin).

### `docker-compose*.yml`

Không cần sửa. Nếu sửa thì nhớ: YAML **bắt buộc thụt dòng đúng**, dùng dấu cách (không dùng Tab), mỗi cấp 2 dấu cách. Muốn đổi CPU / RAM thì sửa `.env`, đừng sửa file yml.

## 8. Kiểm tra agent chạy đúng

| Việc | Service (Linux) | Docker |
|---|---|---|
| Xem log | menu mục 6, hoặc `journalctl -u vm-monitor-influx-agent -f` | menu mục 6, hoặc `docker compose -f docker-compose.influx.yml logs -f` |
| Trạng thái | `systemctl status vm-monitor-influx-agent` | `docker ps` |
| Ghi thử InfluxDB | menu mục 5 | menu mục 5 |

Windows chạy nền: log nằm trong `C:\VMMonitorAgent\data`, trạng thái xem trong Task Scheduler.

- **Cách B:** log không có dòng lỗi, và định kỳ có dòng `Đã ghi N dòng`. Trong InfluxDB → *Data Explorer* → bucket `vm-monitor`, thấy các measurement `vsphere_vm_cpu` / `proxmox_vm_cpu` / `vm_agent` là có dữ liệu.

Tag địa chỉ máy: vCenter ghi `vcenter=<địa chỉ vCenter>`. Proxmox (`proxmox_*`) ghi **`proxmox=<địa chỉ Proxmox>`** (từ agent v1.4.1), kèm `vcenter` cùng giá trị để truy vấn / dashboard cũ vẫn chạy. Lọc Proxmox theo `r["proxmox"]` chỉ thấy dữ liệu từ v1.4.1; dữ liệu trước đó lọc theo `r["vcenter"]`.
- **Cách A:** khoảng 1 phút sau, VM của vCenter xuất hiện trên web admin. Ở *Cài đặt → Collector (agent)*, collector hiện đang hoạt động.

## 9. Grafana + truy vấn Flux

1. Grafana → *Connections → Data sources → Add → InfluxDB*.
2. *Query language* = **Flux**. Điền URL, Organization, Token (token **đọc** là đủ), Default bucket = `vm-monitor`.
3. Tạo dashboard → *Add visualization* → dán nội dung một file trong thư mục [`flux/`](flux/).

👉 **Script copy sẵn** (mỗi script một khung, có nút Copy): [`flux/README.md` → Script copy sẵn](flux/README.md#script-copy-sẵn). Xem 1 VM thì chỉ sửa chữ `ten-vm`.

| File | Cho biết | Loại panel |
|---|---|---|
| `01-vm-cpu.flux` … `04-vm-disk-io.flux` | CPU %, RAM %, mạng, Disk đọc / ghi từng VM | Time series |
| `05-vm-disk-usage.flux`, `06-vm-disk-partitions.flux` | dung lượng ổ, từng phân vùng | Table |
| `07-top10-cpu.flux`, `08-top10-ram.flux` | top 10 VM dùng nhiều nhất | Bar gauge / Table |
| `09-vm-uptime.flux` | uptime từng VM | Table |
| `10-host-cpu-ram.flux` | host ESXi / node Proxmox | Time series |
| `11-datastore-usage.flux` | datastore / storage | Table |
| `12-agent-health.flux` | agent còn chạy không (đặt cảnh báo) | Table / Alert |
| `13-vm-count.flux`, `14-vm-stopped-reporting.flux` | số VM, VM ngừng báo số liệu | Stat / Table |

Giải thích **từng dòng** của một truy vấn (lọc theo vCenter, cluster, VM; đổi CPU sang RAM / mạng / disk; tạo ô chọn VM trong Grafana): xem [`flux/README.md` → Đọc hiểu từng dòng](flux/README.md#đọc-hiểu-từng-dòng-biểu-đồ-cpu-của-1-vm).

Tên measurement, field và đơn vị: xem [`flux/README.md`](flux/README.md). Mỗi truy vấn lấy cả VMware lẫn Proxmox; cách tách ghi ở đầu từng file.

## 10. Giới hạn CPU / RAM

Menu hỏi **CPU tối đa** và **RAM tối đa** (mặc định **1 CPU / 512 MB**), để agent không thể dùng hết tài nguyên của máy khi có sự cố.

| Chạy bằng | Giới hạn | Cách đổi |
|---|---|---|
| Docker | `cpus`, `mem_limit`, `pids_limit: 200` | sửa `AGENT_*` (cách A) / `INFLUX_AGENT_*` (cách B) trong `.env`, rồi `docker compose up -d` |
| systemd (Linux) | `CPUQuota`, `MemoryMax`, `TasksMax=200` | chạy lại `setup.sh`, mục 1 hoặc 2 |
| Task Scheduler (Windows) | không giới hạn được | dùng Docker nếu cần giới hạn |

Đo thực tế: 1.500 VM Proxmox, đọc mỗi 20 giây, dùng khoảng **106 MB RAM**; CPU gần 0% giữa các vòng đọc.

| Quy mô | RAM gợi ý |
|---|---|
| vài trăm VM | `256m` |
| đến khoảng 2.000 VM | `512m` |
| vài nghìn VM, hoặc bật `guestOps` cho nhiều VM | `1g` |

Vượt giới hạn RAM thì agent bị khởi động lại tự động (xem log).

## 11. Cập nhật, gỡ cài đặt

**Cập nhật từ web admin (từ v1.4.0, Linux):** web admin v1.2.16+ → *Cài đặt → Collector (agent)*: agent cũ hơn bản mới nhất có nút **Cập nhật agent → vX**. Bấm là xong:

1. Agent nhận yêu cầu khi lấy cấu hình từ web (mỗi 30 giây), ghi file yêu cầu (agent chạy quyền thấp, chỉ ghi được file này).
2. Unit `vm-monitor-agent-update.path` (root, menu cài sẵn) thấy file yêu cầu thì chạy `/usr/local/sbin/vm-monitor-agent-update`:
   - chỉ nhận tên phiên bản dạng `v1.4.1`, không nhận lệnh;
   - tải bản phát hành chính thức trên [Releases](https://github.com/fixnhanh-linux/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb/releases) của repo này, kiểm tra đúng phiên bản;
   - cập nhật mã trong thư mục agent (`git` nếu là bản clone, không thì chép đè), chạy `setup.sh --upgrade` (cài lại + khởi động lại các agent đang có, giữ cấu hình);
   - kiểm tra agent chạy lại được và đúng bản mới; lỗi thì **tự quay về bản cũ**.
3. Web hiện tiến trình: *Chờ agent nhận yêu cầu* → *Đang cập nhật* → *Đã cập nhật vX* hoặc *Cập nhật vX lỗi* (kèm lý do).

Tiến trình và log trên máy agent: `/var/lib/vm-monitor-agent-update/status.json`, `update.log` cùng thư mục, `journalctl -u vm-monitor-agent-update`.

Agent trước v1.4.0 phải cập nhật bằng lệnh **một lần** như dưới (menu cài thêm bộ cập nhật), các lần sau bấm trên web. Windows chưa có cập nhật từ web.

Cập nhật không hỏi (cài lại + khởi động lại agent đang có, giữ cấu hình): `sudo ./setup.sh --upgrade`.

**Đổi tên / chuyển thư mục agent** (v1.4.4+): `mv` thư mục rồi `cd <thư mục mới> && sudo ./setup.sh --upgrade` là xong. Tên project Docker cố định (`vm-monitor-agent`, `vm-monitor-influx-agent`) nên không phụ thuộc tên thư mục; `--upgrade` tự gỡ container cũ trùng tên, ghi lại đường dẫn cho bộ cập nhật từ web, và agent báo thư mục mới lên web admin (cột Máy). Tự chạy compose bằng tay thì thêm `-p vm-monitor-agent` (hoặc `-p vm-monitor-influx-agent` với `docker-compose.influx.yml`).

Từ v1.4.5 đổi thư mục được ngay trên web admin: Cài đặt → Collector (agent) → cột Máy → **Đổi** (chỉ dưới `/opt`, `/home`, `/srv`, thư mục mới chưa tồn tại; lỗi thì tự về thư mục cũ).

### Chống treo (v1.4.6)

Mỗi vCenter / Proxmox chạy trong **một luồng riêng**, song song, trong cùng một container / service: vCenter này chậm hay lỗi không làm chậm vCenter khác. Từ v1.4.6 thêm:

- **Timeout**: mỗi lệnh gọi vCenter / Proxmox chờ tối đa `VC_TIMEOUT` giây (mặc định 120), quá thì báo lỗi và thử lại.
- **Tự khởi động lại luồng treo**: luồng của một kết nối kẹt quá `STALL_SECONDS` giây (mặc định 600) hoặc dừng bất thường thì agent tự khởi động lại riêng luồng đó; log ghi `Ket noi nay treo ... - khoi dong lai rieng no (lan N)`. Kết nối sai mật khẩu không bị khởi động lại (chờ sửa trên web).
- Cả tiến trình chết thì Docker (`restart: unless-stopped`) / systemd (`Restart=always`) tự chạy lại.
- Log không dấu, chữ cái đầu in hoa (dễ đọc trên mọi terminal, dễ `grep`).

Đổi giá trị: thêm `VC_TIMEOUT=...` / `STALL_SECONDS=...` vào `.env` (Influx Agent: `.env.influx`) rồi `sudo ./setup.sh --upgrade`.

### Số phiên bản

Từ v1.5.0, agent và web admin dùng chung số phiên bản: web v1.5.0 đi với agent v1.5.0, web v1.5.1 đi với agent v1.5.1… (trước đó agent 1.4.x, web 1.2.x đánh số riêng).

### Cập nhật agent không mất dữ liệu (v1.5.5)

Agent cài bằng Docker được cập nhật **cuốn chiếu** (bấm **Cập nhật agent** trên web hoặc chạy `sudo ./setup.sh --upgrade`), nên dữ liệu gửi lên web admin và InfluxDB không bị đứt quãng:

1. Build image mới trong khi container cũ vẫn chạy.
2. Chạy container tạm `<tên>-next` bằng bản mới, song song với bản cũ.
3. Container tạm đọc và gửi xong vòng đầu (log có dòng `VMMON_READY`) thì mới thay container chính.
4. Container chính mới gửi được dữ liệu thì dừng container tạm.

- **Nếu bản mới lỗi** (thoát ngay khi chạy): container cũ vẫn chạy, image quay về bản cũ, việc cập nhật báo lỗi.
- **Nếu đang tách mỗi vCenter 1 container:** các container được cập nhật lần lượt, mỗi lần một cái.
- Trong lúc chạy chồng (vài chục giây), InfluxDB có thể nhận thêm vài điểm trùng của cùng VM và cùng chỉ số; biểu đồ không bị sai.
- Khi bị dừng (`docker stop` / `systemctl stop`), agent gửi xong vòng đọc đang chạy rồi mới thoát (chờ tối đa 30 giây). Agent chạy service (systemd) chỉ có phần này, nên vẫn gián đoạn vài giây khi cập nhật.
- Muốn thay thẳng như trước (nhanh hơn nhưng mất khoảng 20–60 giây dữ liệu): `sudo NO_ROLL=1 ./setup.sh --upgrade`.

### Quản lý agent từ web (v1.5.6)

Trên web admin: **Cài đặt → Collector (agent) → nút Quản lý**. Cần agent v1.5.6+ cài trên Linux bằng `setup.sh`, có bộ cập nhật. Máy agent nhận yêu cầu trong khoảng 10–30 giây.

- **Container / service đang chạy:** danh sách container (chính, tách theo vCenter `vc-*`, Influx Agent) hoặc service systemd, với trạng thái, RAM / CPU so với giới hạn, thời gian chạy và số lần khởi động lại. Danh sách cập nhật 30 giây 1 lần (timer `vm-monitor-agent-inventory`).
- **Khởi động lại / Dừng / Chạy / Log** từng container hoặc service. Log hiện 200 dòng gần nhất.
  - Container báo trạng thái về web không có nút Dừng: dừng thì web mất kết nối và không bật lại từ web được.
  - Chỉ thao tác được container / service của agent; các container khác trên máy bị từ chối.
- **Đổi kiểu cài Docker ↔ service:** giữ nguyên cấu hình. Kiểu mới chạy và gửi được dữ liệu rồi mới dừng kiểu cũ. Lệnh tay: `sudo ./setup.sh --switch portal|influx docker|service`.
- **Gỡ agent:** gỡ agent gửi web, Influx Agent hoặc tất cả.
  - Tuỳ chọn xoá luôn cấu hình (API key, mật khẩu, InfluxDB).
  - Mã nguồn agent trong thư mục vẫn giữ.
  - Lệnh tay: `sudo ./setup.sh --uninstall portal|influx|all [--purge]`.

#### Chuyển collector sang server khác

1. Bấm **Tạo lệnh chuyển sang server khác**. Máy cũ xuất cấu hình (`setup.sh --export`: file `.env`, `influx-agent.json`, giới hạn CPU / RAM, tách container) và gửi lên web admin.
2. Web hiện lệnh cài dùng cho server mới, hết hạn sau 24 giờ. Chạy trên **server mới** bằng quyền root:

   ```bash
   curl -fsSL 'https://<web admin>/api/v1/collector/join/<mã>/install.sh' | sudo bash
   # chọn kiểu khác với máy cũ:  ... | sudo bash -s -- --mode service
   ```

   Lệnh tải agent bản mới nhất từ GitHub về `/opt/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb`, rồi chạy `setup.sh --join`: cài cùng kiểu, cùng cấu hình. Server mới không có Docker thì tự cài kiểu service.
3. Máy mới gửi được dữ liệu thì web giao máy cũ tự gỡ agent (gỡ cả cấu hình). Máy cũ im lặng thì máy mới thành collector chính.

- Trong lúc chuyển, máy cũ vẫn chạy bình thường cho tới khi máy mới đã gửi dữ liệu, nên không mất dữ liệu.
- Mỗi máy có mã riêng (`/etc/vm-monitor-agent/agent-id`). Web dựa vào mã này để phân biệt máy cũ và máy mới dù dùng chung API key.
- Lệnh cài chứa mã dùng 1 lần, ai có lệnh cũng lấy được cấu hình (có API key, mật khẩu vCenter). Chỉ dán vào server mới, không gửi qua kênh công khai. Chưa dùng thì bấm **Huỷ chuyển**.
- Web admin khởi động lại thì lệnh cài đã tạo mất hiệu lực: huỷ rồi tạo lại.

### Mỗi vCenter / Proxmox 1 container (v1.5.3)

Agent gửi web admin chạy Docker có thể tách để **mỗi vCenter / Proxmox chạy trong 1 container riêng**, mỗi container có giới hạn RAM / CPU riêng. Khi tách, vCenter này chậm, treo hay hết RAM cũng không ảnh hưởng tới các vCenter khác.

- **Mặc định tự tách (web v1.5.7+):** agent gửi web admin chạy Docker (1.5.3+, có bộ cập nhật) được web tự tách mỗi vCenter / Proxmox 1 container riêng, trong khoảng 1 phút sau khi có vCenter. Thêm, xoá hay chuyển vCenter thì container riêng cũng tự tạo hoặc gỡ theo. Bấm **Gộp lại 1 container** thì web giữ gộp và không tự tách nữa; bấm **Tách** để bật lại. Agent chạy service (systemd) không tách được, vẫn chạy chung 1 tiến trình.
- **Trên web:** Cài đặt → Collector (agent) → chip **RAM** → **Tách mỗi vCenter / Proxmox 1 container** (cần agent 1.5.3+ có bộ cập nhật). Trong cùng hộp thoại có nút **Tách lại** (lấy danh sách vCenter mới nhất) và **Gộp lại 1 container**, và mỗi container có ô **Áp dụng** RAM / CPU riêng. Đổi giới hạn không khởi động lại container.
- **Bằng lệnh:** `sudo ./setup.sh --split`, gộp lại bằng `sudo ./setup.sh --unsplit`, hoặc dùng mục **9** trong menu.
- **Collector dự phòng / HA (web 1.6.5+):** cài thêm agent thứ hai cùng mạng (API key riêng), trên web chọn nó làm *Collector dự phòng* của vCenter. Collector chính im quá 90 giây thì web tự giao vCenter cho agent dự phòng; chính chạy lại ổn định 2 phút thì trả về. Không cần cấu hình gì thêm trên máy agent.
- **Tên container (1.5.9+):** đặt theo địa chỉ vCenter / Proxmox, ví dụ `pool16.example.lan` → `vm-monitor-agent-pool16`, IP `10.20.0.10` → `vm-monitor-agent-10-20-0-10`; trùng tên thì thêm `-2`, `-3`. Container chính `vm-monitor-agent` vẫn quản lý chung: nhận lệnh cập nhật, đổi giới hạn, tách / gộp từ web. Bản cũ đặt tên `vm-monitor-agent-vc-<mã>`; cập nhật lên 1.5.9 thì container được tạo lại với tên mới, giữ giới hạn RAM / CPU đã đặt (`VC_<TÊN>_MEM` / `VC_<TÊN>_CPUS` trong `.env`).

`setup.sh --split` lấy danh sách vCenter mà web admin giao cho API key này rồi sinh `docker-compose.split.yml`. Mỗi vCenter có container `vm-monitor-agent-vc-<tên>`, log ở `data/vc-<tên>/`, giới hạn đặt trong `.env` bằng `VC_<TÊN>_MEM` / `VC_<TÊN>_CPUS` (mặc định `512m` / `1.0`). Container chính `vm-monitor-agent` vẫn chạy: nó nhận yêu cầu cập nhật từ web và đọc các vCenter thêm sau trên web, cho tới khi bạn bấm **Tách lại**. Khi cập nhật agent, tất cả container được dựng lại và vẫn giữ giới hạn riêng. Influx Agent không tách.

### Tài nguyên container (v1.4.7, áp dụng từ web: v1.4.8)

Agent chạy Docker báo lên web admin RAM / CPU đang dùng so với giới hạn của chính container (đọc cgroup, giống `docker stats`). Trên web: Cài đặt → Collector (agent) → cột **Máy** → chip **RAM … / …** (vàng ≥ 75%, đỏ ≥ 90%). Bấm vào để xem chi tiết, đề xuất tăng / giảm, chỉnh bằng nút **+ / −** (RAM bước 128 MB, CPU bước 0,5 nhân).

**Áp dụng từ web (agent v1.4.8+, cài bằng `setup.sh` có bộ cập nhật):** bấm **Áp dụng**. Bộ cập nhật trên máy agent chạy `docker update` ngay trên container đang chạy — **không khởi động lại**, agent vẫn lấy số liệu và đẩy InfluxDB / web liên tục — rồi ghi vào `.env` và `/etc/vm-monitor-agent/limits-*` để giữ khi cập nhật agent. Bộ cập nhật từ chối nếu RAM mới thấp hơn 1,3 lần RAM đang dùng (tránh container bị tắt vì hết RAM). Web chỉ gửi số RAM / CPU, không gửi lệnh.

Agent cũ hơn: **Copy** lệnh chạy trên máy agent. Lệnh ghi giới hạn vào `.env` cạnh `docker-compose.yml` rồi tạo lại container (dừng vài giây, giữ nguyên khi cập nhật agent):

| Agent | Biến trong `.env` | Mặc định |
|---|---|---|
| Agent web | `AGENT_MEM`, `AGENT_CPUS` | `512m`, `1.0` |
| Influx Agent | `INFLUX_AGENT_MEM`, `INFLUX_AGENT_CPUS` | `512m`, `1.0` |

Log Docker tối đa 30 MB (10 MB × 3), `data/collector.log` 5 MB × 3. Agent chạy service (không Docker) không có giới hạn container.

**Agent web + Influx Agent dùng chung API key** (v1.4.3+): web admin chọn agent nào đọc vCenter (Cài đặt → Collector (agent) → ô *vCenter của key này do … đọc*). Agent được đặt chạy chờ ghi log một dòng và dừng các vCenter do web giao; agent bản cũ vẫn nhận như trước.

**Máy đang chạy bản Docker cũ cài tay** (thư mục `/opt/vm-monitor-agent` có `.env`, `docker-compose.yml`): giải nén bản mới vào thư mục khác (vd `/opt/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb`), chạy `sudo ./setup.sh` → mục 1 → Enter hết. Từ v1.4.2 menu tự lấy địa chỉ web và API key từ `.env` cũ, tự gỡ container cũ `vm-monitor-agent`, và nhận cả `docker-compose` (bản tách rời) lẫn `docker compose`.

**Cập nhật (cài bằng git clone):**

```bash
cd vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
```

```bash
git pull
```

```bash
sudo ./setup.sh
```

Chọn lại mục đã cài (1 hoặc 2). Câu hỏi nào cũng nhấn Enter để giữ cấu hình cũ. Mã mới được chép vào và agent khởi động lại.

**Cập nhật (cài bằng zip):** tải zip mới, giải nén **đè lên** thư mục cũ, rồi chạy lại menu như trên. Zip không chứa `.env`, `.env.influx`, `influx-agent.json`, nên cấu hình cũ được giữ nguyên.

**Gỡ:** chạy menu, chọn **mục 8**. Menu gỡ service / container, rồi hỏi có xoá luôn cấu hình và mật khẩu đã lưu không.

## 12. Xử lý lỗi thường gặp

| Lỗi trong log / menu | Nguyên nhân | Cách sửa |
|---|---|---|
| `CERTIFICATE_VERIFY_FAILED` khi gọi web admin | web admin dùng chứng chỉ tự ký | `MONITOR_INSECURE=1` trong `.env` |
| web admin trả `401` | API key sai hoặc đã bị xoá | tạo key mới trên web admin, chạy lại menu mục 1 |
| Không kết nối được / timeout | firewall chặn chiều ra | mở chiều ra tới vCenter 443, Proxmox 8006, web admin, InfluxDB 8086 |
| vCenter báo sai đăng nhập (`InvalidLogin`) | sai user / mật khẩu, hoặc sai tên biến `VCENTER_PASSWORD_<SITE>` | kiểm tra tên site, nhập lại bằng menu mục 3 |
| Proxmox `401` | sai Secret, hoặc user thiếu phần `!portal` | user phải là `monitor@pve!portal` |
| Proxmox đọc được 0 VM | token tạo có privilege separation | tạo lại token với `--privsep 0` |
| InfluxDB `401` / `403` | token không có quyền ghi bucket | tạo token *Write* cho đúng bucket |
| InfluxDB `404` (bucket not found) | sai tên bucket hoặc org | sửa `org`, `bucket` trong `influx-agent.json` |
| Container khởi động lại liên tục | vượt giới hạn RAM | tăng `INFLUX_AGENT_MEM` / `AGENT_MEM` |
| Grafana không có dữ liệu host / datastore | `include` không chứa các measurement đó | để `"include": []` |

## 13. Cấu trúc mã nguồn

```
.
├─ collector/
│  ├─ vcenter_collector.py    đọc vCenter (pyVmomi), gửi về web admin theo lô
│  ├─ proxmox_collector.py    đọc Proxmox VE qua API token
│  ├─ influx_agent.py         ghi thẳng InfluxDB (cách B)
│  └─ guest_df.py             đọc dung lượng ổ trong VM Linux qua VMware Tools (tuỳ chọn)
├─ flux/                      14 truy vấn Flux cho Grafana
├─ docs/                      sơ đồ (PNG + file draw.io)
├─ influx/                    chạy Influx Agent bằng systemd / Windows mà không dùng menu
├─ windows/run-agent.ps1      chạy nền trên Windows (Task Scheduler gọi file này)
├─ setup.sh / setup.ps1       menu cài đặt Linux / Windows (setup.sh --upgrade: cập nhật không hỏi)
├─ agent-update.sh            bộ cập nhật từ web admin (root, chạy bởi vm-monitor-agent-update.path)
├─ Dockerfile                 python:3.12-slim, chạy bằng user không phải root
├─ docker-compose.yml         cách A
├─ docker-compose.influx.yml  cách B
├─ .env.example, .env.influx.example, influx-agent.example.json   file mẫu
├─ build-image.ps1            build + xuất image cho máy không có internet
└─ requirements.txt           pyvmomi
```

## 14. Bảo mật

- Tài khoản vCenter / Proxmox chỉ cần quyền **chỉ đọc**.
- Mật khẩu và token chỉ nằm trong `.env` / `.env.influx`. Khi cài bằng menu:
  - Linux: file quyền 600.
  - Windows: chỉ SYSTEM và Administrators đọc được.
- Các file chứa bí mật nằm trong `.gitignore`, nên không lên git.
- Service Linux chạy bằng user `vmagent`, không phải root. Container chạy bằng user không phải root.
- Agent chỉ gọi ra, không mở cổng nào.
- Cập nhật từ web: agent (quyền thấp) chỉ ghi được file yêu cầu; bộ cập nhật (root) chỉ nhận tên phiên bản, chỉ tải bản phát hành của repo này, kiểm tra đúng phiên bản rồi mới cài. Web không gửi được lệnh tuỳ ý xuống máy agent.
- Cách A: xoá collector trên web admin thì API key mất hiệu lực ngay.
