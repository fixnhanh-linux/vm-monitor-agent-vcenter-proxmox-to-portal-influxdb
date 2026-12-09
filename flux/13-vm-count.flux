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
