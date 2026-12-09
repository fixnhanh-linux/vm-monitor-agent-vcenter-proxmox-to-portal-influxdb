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
