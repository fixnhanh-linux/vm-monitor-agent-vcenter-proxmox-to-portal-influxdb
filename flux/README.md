# Truy vấn Flux cho dữ liệu VM Monitor

Dùng với dữ liệu agent (hoặc portal, schema *telegraf*) ghi vào InfluxDB: VMware `vsphere_*`, Proxmox `proxmox_*`, tag `platform` = `vmware` / `proxmox`.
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
