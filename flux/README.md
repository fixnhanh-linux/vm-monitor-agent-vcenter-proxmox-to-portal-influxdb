# Truy vấn Flux cho dữ liệu VM Monitor

Dùng với dữ liệu agent (hoặc portal, schema *telegraf*) ghi vào InfluxDB: VMware `vsphere_*`, Proxmox `proxmox_*`, tag `platform` = `vmware` / `proxmox`.
👉 **Muốn copy ngay:** xem [Script copy sẵn](#script-copy-sẵn) ở cuối trang (A: 1 VM, chỉ sửa tên VM; B: tất cả VM, dán nguyên văn).

Mỗi truy vấn lấy **cả VMware lẫn Proxmox**; muốn tách thì sửa regex trong dòng `filter` (ghi chú ở đầu từng file).

| File | Cho biết |
|---|---|
| `01-vm-cpu.flux` | CPU % từng VM theo thời gian |
| `02-vm-ram.flux` | RAM % từng VM theo thời gian |
| `03-vm-network.flux` | Mạng nhận / gửi từng VM (byte/giây) |
| `04-vm-disk-io.flux` | Disk đọc / ghi từng VM (byte/giây) |
| `05-vm-disk-usage.flux` | Dung lượng ổ hiện tại của từng VM (bảng, đầy nhất lên đầu) |
| `06-vm-disk-partitions.flux` | Dung lượng từng phân vùng (ổ C:, /, /data …) của từng VM |
| `07-top10-cpu.flux` | Top 10 VM dùng CPU nhiều nhất (trung bình trong khoảng thời gian đang chọn) |
| `08-top10-ram.flux` | Top 10 VM dùng RAM nhiều nhất (trung bình trong khoảng thời gian đang chọn) |
| `09-vm-uptime.flux` | Uptime từng VM (ngày), VM mới khởi động lên đầu |
| `10-host-cpu-ram.flux` | CPU % và RAM % của host ESXi / node Proxmox theo thời gian |
| `11-datastore-usage.flux` | Dung lượng datastore (VMware) / storage (Proxmox) hiện tại |
| `12-agent-health.flux` | Agent còn chạy không: trạng thái mới nhất của từng agent / vCenter / Proxmox |
| `13-vm-count.flux` | Số VM đang báo số liệu (5 phút gần nhất), theo nền tảng và site |
| `14-vm-stopped-reporting.flux` | VM có số liệu trong 24 giờ qua nhưng 10 phút nay không còn (VM đã tắt, bị xoá hoặc mất kết nối) |

## Cách dùng

- **Grafana**: thêm nguồn dữ liệu *InfluxDB*, *Query language* = **Flux** (URL, organization, token, bucket mặc định).
  Tạo panel → dán nội dung file. File 01–04, 10 dùng *Time series*; các file còn lại dùng *Table* hoặc *Bar gauge*.
- **InfluxDB UI**: *Data Explorer* → *Script Editor* → dán → *Submit*.
- **Dòng lệnh**: file có `v.timeRangeStart` / `v.windowPeriod` (01–04, 07, 08, 10) cần khai báo thời gian, ví dụ:
  ```
  influx query --org my-org "option v = {timeRangeStart: -1h, timeRangeStop: now(), windowPeriod: 1m}
  $(cat 01-vm-cpu.flux)"
  ```
  Các file còn lại chạy thẳng: `influx query --org my-org --file 05-vm-disk-usage.flux`.

## Đọc hiểu từng dòng: biểu đồ CPU của 1 VM

Truy vấn dưới đây là dạng mà **Query Builder** của InfluxDB (*Data Explorer*) tạo ra khi bạn bấm chọn lần lượt bucket → vCenter → cluster → VM → measurement → field. Bấm **Script Editor** để thấy code này, rồi copy sang Grafana. Giá trị trong ví dụ là giá trị mẫu; thay bằng vCenter, cluster, tên VM của bạn.

```flux
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r["vcenter"] == "vcenter.example.local")
  |> filter(fn: (r) => r["clustername"] == "CLUSTER-01")
  |> filter(fn: (r) => r["vmname"] == "web-01")
  |> filter(fn: (r) => r["_measurement"] == "vsphere_vm_cpu")
  |> filter(fn: (r) => r["_field"] == "usage_average")
  |> filter(fn: (r) => r["cpu"] == "instance-total")
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "%")
```

| Dòng | Nghĩa | Sửa khi nào |
|---|---|---|
| `from(bucket: "vm-monitor")` | đọc dữ liệu từ bucket `vm-monitor` | bucket của bạn tên khác |
| `\|> range(start: v.timeRangeStart, stop: v.timeRangeStop)` | chỉ lấy dữ liệu trong khoảng thời gian đang chọn ở góc trên Grafana (Last 1 hour, Last 7 days…) | muốn cố định: `range(start: -24h)` |
| `\|> filter(... r["vcenter"] == "...")` | chỉ lấy VM của vCenter / Proxmox này (tag `vcenter` = địa chỉ đã khai báo) | có nhiều vCenter cùng tên VM; chỉ 1 vCenter thì bỏ dòng này cũng được |
| `\|> filter(... r["clustername"] == "...")` | chỉ lấy VM trong cluster này | thường bỏ được, vì tên VM đã đủ để lọc |
| `\|> filter(... r["vmname"] == "...")` | chỉ lấy **1 VM** | đổi tên VM; nhiều VM: `r["vmname"] == "web-01" or r["vmname"] == "web-02"`; theo mẫu tên: `r["vmname"] =~ /^web-/` |
| `\|> filter(... r["_measurement"] == "vsphere_vm_cpu")` | bảng số liệu CPU của VM VMware | Proxmox: `proxmox_vm_cpu`; RAM: `vsphere_vm_mem`; mạng: `vsphere_vm_net`; disk: `vsphere_vm_virtualDisk` |
| `\|> filter(... r["_field"] == "usage_average")` | cột **CPU %** (0–100) | CPU theo MHz: `usagemhz_average` |
| `\|> filter(... r["cpu"] == "instance-total")` | tổng tất cả vCPU của VM (không tách từng nhân) | **giữ nguyên**: bỏ đi thì biểu đồ bị nhân đôi / sai |
| `\|> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)` | gộp các điểm 20 giây thành từng khung (Grafana tự chọn độ rộng theo khoảng thời gian), lấy **trung bình**; khung không có dữ liệu thì bỏ qua | muốn thấy đỉnh: `fn: max`; khung cố định: `every: 5m` |
| `\|> yield(name: "%")` | đặt tên cho kết quả. Chỉ là nhãn, không đổi số liệu | đặt tên dễ hiểu, vd `"cpu_percent"` |

**Lưu ý**

- `r["vmname"]` và `r.vmname` là một. Tên có dấu `-` hoặc dấu cách thì dùng dạng `r["..."]`.
- So sánh `==` phân biệt hoa / thường và phải **đúng từng ký tự**. Sai một ký tự là biểu đồ trống (*No data*).
- Thứ tự các dòng `filter` không ảnh hưởng kết quả. Các dòng `filter` phải nằm **sau** `range` và **trước** `aggregateWindow`.
- Mỗi dòng bắt đầu bằng `|>` ("đưa kết quả dòng trên xuống dòng này"). Thụt dòng chỉ để dễ đọc, không bắt buộc.

**Grafana: đổi VM bằng menu chọn thay vì sửa code**

1. Dashboard → *Settings → Variables → New variable*:
   - Name: `vm`
   - Type: *Query*
   - Data source: InfluxDB
   - Query:
     ```flux
     import "influxdata/influxdb/schema"
     schema.tagValues(bucket: "vm-monitor", tag: "vmname")
     ```
   - Bật *Multi-value* nếu muốn chọn nhiều VM.
2. Trong truy vấn, đổi dòng lọc tên VM thành:
   ```flux
   |> filter(fn: (r) => contains(value: r["vmname"], set: ${vm:json}))
   ```
3. Góc trên dashboard hiện ô chọn VM. Chọn VM nào, biểu đồ đổi theo VM đó.

**Đơn vị trong Grafana:** panel bên phải → *Standard options → Unit* → `Percent (0-100)`; *Min* = 0, *Max* = 100.

## Tên measurement / field / tag

| Measurement | Field chính | Đơn vị |
|---|---|---|
| `vsphere_vm_cpu` / `proxmox_vm_cpu` (tag `cpu=instance-total`) | `usage_average`, `usagemhz_average` | %, MHz |
| `vsphere_vm_mem` / `proxmox_vm_mem` | `usage_average`, `active_average`, `granted_average` | %, KB |
| `vsphere_vm_net` / `proxmox_vm_net` (tag `interface=instance-total`) | `bytesRx_average`, `bytesTx_average` | KB/s |
| `vsphere_vm_virtualDisk` / `proxmox_vm_virtualDisk` (tag `disk=instance-total`) | `read_average`, `write_average` | KB/s |
| `vsphere_vm_disk` / `proxmox_vm_disk` (tag `disk=instance-total` hoặc tên phân vùng) | `capacity_latest`, `used_latest`, `usage_average` | KB, % |
| `vsphere_vm_sys` / `proxmox_vm_sys` | `uptime_latest` | giây |
| `vsphere_host_*` / `proxmox_node_*` | `usage_average` (cpu, mem), … | % |
| `vsphere_datastore_disk` / `proxmox_storage_disk` | `capacity_latest`, `used_latest`, `provisioned_latest` | KB |
| `vm_agent` (chỉ Influx Agent) | `ok`, `vms`, `running`, `hosts`, `datastores`, `pending` | |

Tag chung: `vcenter`, `platform`, `site`, `dcname`, `clustername`, `esxhostname` (host ESXi / node Proxmox), `vmname`, `guest` (hệ điều hành).
Host / datastore chỉ có khi InfluxDB **include** để trống (ghi tất cả) hoặc có chọn các measurement đó.

## Script copy sẵn

Bấm nút **Copy** ở góc phải mỗi khung code → dán vào Grafana (panel → *Query* → ô code Flux) hoặc InfluxDB *Data Explorer → Script Editor*.
Bucket không phải `vm-monitor` thì sửa chữ `vm-monitor` ở dòng đầu.

### A. Xem 1 VM: chỉ sửa chữ `ten-vm`

Thay `ten-vm` bằng tên VM **đúng từng ký tự** như trong vCenter / Proxmox (phân biệt hoa / thường). Dùng được cho cả VMware và Proxmox.

**A1. CPU % của 1 VM** (Unit: Percent (0-100))

```flux
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/)
  |> filter(fn: (r) => r._field == "usage_average" and r.cpu == "instance-total")
  |> filter(fn: (r) => r.vmname == "ten-vm")
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "cpu_percent")
```

**A2. RAM % của 1 VM** (Unit: Percent (0-100))

```flux
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_mem$/)
  |> filter(fn: (r) => r._field == "usage_average")
  |> filter(fn: (r) => r.vmname == "ten-vm")
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "ram_percent")
```

**A3. Mạng nhận / gửi của 1 VM** (Unit: bytes/sec(IEC))

```flux
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_net$/)
  |> filter(fn: (r) => r.interface == "instance-total")
  |> filter(fn: (r) => r._field == "bytesRx_average" or r._field == "bytesTx_average")
  |> filter(fn: (r) => r.vmname == "ten-vm")
  |> map(fn: (r) => ({r with _value: float(v: r._value) * 1024.0}))
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "network")
```

**A4. Disk đọc / ghi của 1 VM** (Unit: bytes/sec(IEC))

```flux
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_virtualDisk$/)
  |> filter(fn: (r) => r.disk == "instance-total")
  |> filter(fn: (r) => r._field == "read_average" or r._field == "write_average")
  |> filter(fn: (r) => r.vmname == "ten-vm")
  |> map(fn: (r) => ({r with _value: float(v: r._value) * 1024.0}))
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "disk_io")
```

**A5. Dung lượng từng phân vùng của 1 VM** (Panel: Table (hoặc Bar gauge, cột used_percent))

```flux
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_disk$/)
  |> filter(fn: (r) => r.disk != "instance-total")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "usage_average")
  |> filter(fn: (r) => r.vmname == "ten-vm")
  |> last()
  |> group(columns: ["disk"])
  |> pivot(rowKey: ["disk"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({
      partition: r.disk,
      size_gb: if exists r.capacity_latest then float(v: r.capacity_latest) / 1048576.0 else 0.0,
      used_gb: if exists r.used_latest then float(v: r.used_latest) / 1048576.0 else 0.0,
      used_percent: if exists r.usage_average then float(v: r.usage_average) else 0.0,
  }))
```

Muốn chọn VM bằng ô chọn trên dashboard thay vì sửa code: tạo biến `vm` (xem *Đọc hiểu từng dòng* ở trên), rồi đổi dòng `r.vmname == "ten-vm"` thành `contains(value: r.vmname, set: ${vm:json})`.

### B. Xem tất cả VM: dán nguyên văn, không cần sửa

Cùng nội dung với các file `.flux` trong thư mục này.

#### 01-vm-cpu.flux — CPU % từng VM theo thời gian

```flux
// CPU % từng VM theo thời gian
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Chỉ VMware: đổi regex thành /^vsphere_vm_cpu$/ · chỉ Proxmox: /^proxmox_vm_cpu$/
// Lọc 1 VM / 1 site: bỏ // ở dòng tương ứng.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/ and r._field == "usage_average" and r.cpu == "instance-total")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  // |> filter(fn: (r) => r.site == "site-a")
  |> group(columns: ["site", "vmname"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "cpu_percent")
```

#### 02-vm-ram.flux — RAM % từng VM theo thời gian

```flux
// RAM % từng VM theo thời gian
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// VMware: RAM "active" do ESXi đo, hoặc RAM trong HĐH nếu bật Đọc trong VM. Proxmox: RAM trong VM (balloon) nếu có.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_mem$/ and r._field == "usage_average")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  |> group(columns: ["site", "vmname"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "ram_percent")
```

#### 03-vm-network.flux — Mạng nhận / gửi từng VM (byte/giây)

```flux
// Mạng nhận / gửi từng VM (byte/giây)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Field gốc là KB/s; nhân 1024 ra byte/s (Grafana chọn đơn vị "bytes/sec(IEC)").
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_net$/ and r.interface == "instance-total")
  |> filter(fn: (r) => r._field == "bytesRx_average" or r._field == "bytesTx_average")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  |> map(fn: (r) => ({r with _value: float(v: r._value) * 1024.0}))
  |> group(columns: ["site", "vmname", "_field"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "network_bytes_per_sec")
```

#### 04-vm-disk-io.flux — Disk đọc / ghi từng VM (byte/giây)

```flux
// Disk đọc / ghi từng VM (byte/giây)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Field gốc là KB/s; nhân 1024 ra byte/s.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_virtualDisk$/ and r.disk == "instance-total")
  |> filter(fn: (r) => r._field == "read_average" or r._field == "write_average")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  |> map(fn: (r) => ({r with _value: float(v: r._value) * 1024.0}))
  |> group(columns: ["site", "vmname", "_field"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "disk_io_bytes_per_sec")
```

#### 05-vm-disk-usage.flux — Dung lượng ổ hiện tại của từng VM (bảng, đầy nhất lên đầu)

```flux
// Dung lượng ổ hiện tại của từng VM (bảng, đầy nhất lên đầu)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Tổng các ổ của VM (disk = instance-total). Từng phân vùng: xem 06-vm-disk-partitions.flux.
// Grafana: panel Table.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_disk$/ and r.disk == "instance-total")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "usage_average")
  |> last()
  |> group(columns: ["site", "vmname", "platform"])
  |> pivot(rowKey: ["site", "vmname", "platform"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({
      site: r.site, vm: r.vmname, platform: r.platform,
      size_gb: if exists r.capacity_latest then float(v: r.capacity_latest) / 1048576.0 else 0.0,
      used_gb: if exists r.used_latest then float(v: r.used_latest) / 1048576.0 else 0.0,
      used_percent: if exists r.usage_average then float(v: r.usage_average) else 0.0,
  }))
  |> sort(columns: ["used_percent"], desc: true)
```

#### 06-vm-disk-partitions.flux — Dung lượng từng phân vùng (ổ C:, /, /data …) của từng VM

```flux
// Dung lượng từng phân vùng (ổ C:, /, /data …) của từng VM
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Lọc phân vùng đầy trên 80 %: bỏ // ở dòng cuối.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_disk$/ and r.disk != "instance-total")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "usage_average")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  |> last()
  |> group(columns: ["site", "vmname", "disk"])
  |> pivot(rowKey: ["site", "vmname", "disk"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({
      site: r.site, vm: r.vmname, partition: r.disk,
      size_gb: if exists r.capacity_latest then float(v: r.capacity_latest) / 1048576.0 else 0.0,
      used_gb: if exists r.used_latest then float(v: r.used_latest) / 1048576.0 else 0.0,
      used_percent: if exists r.usage_average then float(v: r.usage_average) else 0.0,
  }))
  |> sort(columns: ["used_percent"], desc: true)
  // |> filter(fn: (r) => r.used_percent > 80.0)
```

#### 07-top10-cpu.flux — Top 10 VM dùng CPU nhiều nhất (trung bình trong khoảng thời gian đang chọn)

```flux
// Top 10 VM dùng CPU nhiều nhất (trung bình trong khoảng thời gian đang chọn)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/ and r._field == "usage_average" and r.cpu == "instance-total")
  |> group(columns: ["site", "vmname", "platform"])
  |> mean()
  |> group()
  |> top(n: 10, columns: ["_value"])
  |> rename(columns: {_value: "cpu_percent", vmname: "vm"})
```

#### 08-top10-ram.flux — Top 10 VM dùng RAM nhiều nhất (trung bình trong khoảng thời gian đang chọn)

```flux
// Top 10 VM dùng RAM nhiều nhất (trung bình trong khoảng thời gian đang chọn)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_mem$/ and r._field == "usage_average")
  |> group(columns: ["site", "vmname", "platform"])
  |> mean()
  |> group()
  |> top(n: 10, columns: ["_value"])
  |> rename(columns: {_value: "ram_percent", vmname: "vm"})
```

#### 09-vm-uptime.flux — Uptime từng VM (ngày), VM mới khởi động lên đầu

```flux
// Uptime từng VM (ngày), VM mới khởi động lên đầu
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_sys$/ and r._field == "uptime_latest")
  |> last()
  |> group()
  |> map(fn: (r) => ({site: r.site, vm: r.vmname, platform: r.platform, uptime_days: float(v: r._value) / 86400.0}))
  |> sort(columns: ["uptime_days"])
```

#### 10-host-cpu-ram.flux — CPU % và RAM % của host ESXi / node Proxmox theo thời gian

```flux
// CPU % và RAM % của host ESXi / node Proxmox theo thời gian
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Cần ghi measurement host: InfluxDB include rỗng (ghi tất cả) hoặc có vsphere_host_cpu, vsphere_host_mem.
from(bucket: "vm-monitor")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere_host|proxmox_node)_(cpu|mem)$/ and r._field == "usage_average")
  |> filter(fn: (r) => not exists r.cpu or r.cpu == "instance-total")
  |> map(fn: (r) => ({r with metric: if r._measurement =~ /_cpu$/ then "cpu_percent" else "ram_percent"}))
  |> group(columns: ["esxhostname", "metric"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
  |> yield(name: "host_usage")
```

#### 11-datastore-usage.flux — Dung lượng datastore (VMware) / storage (Proxmox) hiện tại

```flux
// Dung lượng datastore (VMware) / storage (Proxmox) hiện tại
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Cần ghi measurement datastore: InfluxDB include rỗng hoặc có vsphere_datastore_disk.
// over_provisioned_percent > 100 = đã cấp phát (thin) nhiều hơn dung lượng thật.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement == "vsphere_datastore_disk" or r._measurement == "proxmox_storage_disk")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "provisioned_latest")
  |> last()
  |> group(columns: ["site", "dsname", "platform"])
  |> pivot(rowKey: ["site", "dsname", "platform"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => {
      cap = if exists r.capacity_latest then float(v: r.capacity_latest) else 0.0
      used = if exists r.used_latest then float(v: r.used_latest) else 0.0
      prov = if exists r.provisioned_latest then float(v: r.provisioned_latest) else 0.0
      return {
        site: r.site, datastore: r.dsname, platform: r.platform,
        size_tb: cap / 1073741824.0, used_tb: used / 1073741824.0,
        used_percent: if cap > 0.0 then used / cap * 100.0 else 0.0,
        over_provisioned_percent: if cap > 0.0 then prov / cap * 100.0 else 0.0,
      }
  })
  |> sort(columns: ["used_percent"], desc: true)
```

#### 12-agent-health.flux — Agent còn chạy không: trạng thái mới nhất của từng agent / vCenter / Proxmox

```flux
// Agent còn chạy không: trạng thái mới nhất của từng agent / vCenter / Proxmox
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Chỉ có khi dùng Influx Agent (measurement vm_agent, ghi mỗi 60 giây).
// age_seconds > 180 hoặc ok = 0 → agent ngừng / lỗi kết nối: đặt cảnh báo Grafana trên cột này.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement == "vm_agent")
  |> filter(fn: (r) => r._field == "ok" or r._field == "vms" or r._field == "running" or r._field == "pending")
  |> group(columns: ["agent", "vcenter", "_field"])
  |> last()
  |> group(columns: ["agent", "vcenter"])
  |> pivot(rowKey: ["agent", "vcenter", "_time"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({r with age_seconds: (int(v: now()) - int(v: r._time)) / 1000000000}))
  |> keep(columns: ["agent", "vcenter", "ok", "vms", "running", "pending", "age_seconds"])
```

#### 13-vm-count.flux — Số VM đang báo số liệu (5 phút gần nhất), theo nền tảng và site

```flux
// Số VM đang báo số liệu (5 phút gần nhất), theo nền tảng và site
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
from(bucket: "vm-monitor")
  |> range(start: -5m)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/ and r._field == "usage_average" and r.cpu == "instance-total")
  |> group(columns: ["platform", "site", "vmname"])
  |> last()
  |> group(columns: ["platform", "site"])
  |> count()
  |> rename(columns: {_value: "vms"})
```

#### 14-vm-stopped-reporting.flux — VM có số liệu trong 24 giờ qua nhưng 10 phút nay không còn (VM đã tắt, bị xoá hoặc mất kết nối)

```flux
// VM có số liệu trong 24 giờ qua nhưng 10 phút nay không còn (VM đã tắt, bị xoá hoặc mất kết nối)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Telegraf / agent chỉ ghi VM đang chạy, nên VM tắt cũng nằm trong danh sách này.
import "date"

from(bucket: "vm-monitor")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/ and r._field == "usage_average" and r.cpu == "instance-total")
  |> group(columns: ["platform", "site", "vmname"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._time < date.sub(d: 10m, from: now()))
  |> map(fn: (r) => ({platform: r.platform, site: r.site, vm: r.vmname, last_seen: r._time}))
  |> sort(columns: ["last_seen"], desc: true)
```

