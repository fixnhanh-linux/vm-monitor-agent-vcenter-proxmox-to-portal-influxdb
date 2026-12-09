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
