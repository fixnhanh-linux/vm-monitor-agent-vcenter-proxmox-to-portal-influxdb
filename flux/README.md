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
