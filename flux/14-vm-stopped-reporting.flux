// VM có số liệu trong 24 giờ qua nhưng 10 phút nay không còn (VM đã tắt, bị xoá hoặc mất kết nối)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Telegraf / agent chỉ ghi VM đang chạy, nên VM tắt cũng nằm trong danh sách này.
import "date"

from(bucket: "vm-monitor")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_cpu$/ and r._field == "usage_average" and r.cpu == "instance-total")
  |> group(columns: ["platform", "site", "vmname"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._time < date.sub(d: 10m, from: now()))
  |> map(fn: (r) => ({platform: r.platform, site: r.site, vm: r.vmname, last_seen: r._time}))
  |> sort(columns: ["last_seen"], desc: true)
