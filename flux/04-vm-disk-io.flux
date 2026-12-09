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
