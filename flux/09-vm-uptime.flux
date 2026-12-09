// Uptime từng VM (ngày), VM mới khởi động lên đầu
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_sys$/ and r._field == "uptime_latest")
  |> last()
  |> group()
  |> map(fn: (r) => ({site: r.site, vm: r.vmname, platform: r.platform, uptime_days: float(v: r._value) / 86400.0}))
  |> sort(columns: ["uptime_days"])
