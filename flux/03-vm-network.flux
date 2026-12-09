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
