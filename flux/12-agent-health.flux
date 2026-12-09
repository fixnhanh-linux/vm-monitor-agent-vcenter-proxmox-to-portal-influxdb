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
