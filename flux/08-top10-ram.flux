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
