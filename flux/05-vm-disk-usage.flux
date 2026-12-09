// Dung lượng ổ hiện tại của từng VM (bảng, đầy nhất lên đầu)
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Tổng các ổ của VM (disk = instance-total). Từng phân vùng: xem 06-vm-disk-partitions.flux.
// Grafana: panel Table.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_disk$/ and r.disk == "instance-total")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "usage_average")
  |> last()
  |> group(columns: ["site", "vmname", "platform"])
  |> pivot(rowKey: ["site", "vmname", "platform"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({
      site: r.site, vm: r.vmname, platform: r.platform,
      size_gb: if exists r.capacity_latest then float(v: r.capacity_latest) / 1048576.0 else 0.0,
      used_gb: if exists r.used_latest then float(v: r.used_latest) / 1048576.0 else 0.0,
      used_percent: if exists r.usage_average then float(v: r.usage_average) else 0.0,
  }))
  |> sort(columns: ["used_percent"], desc: true)
