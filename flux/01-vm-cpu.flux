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
