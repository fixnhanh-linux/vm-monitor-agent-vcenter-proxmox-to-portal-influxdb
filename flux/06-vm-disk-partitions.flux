// Dung lượng từng phân vùng (ổ C:, /, /data …) của từng VM
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Lọc phân vùng đầy trên 80 %: bỏ // ở dòng cuối.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement =~ /^(vsphere|proxmox)_vm_disk$/ and r.disk != "instance-total")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "usage_average")
  // |> filter(fn: (r) => r.vmname == "ten-vm")
  |> last()
  |> group(columns: ["site", "vmname", "disk"])
  |> pivot(rowKey: ["site", "vmname", "disk"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => ({
      site: r.site, vm: r.vmname, partition: r.disk,
      size_gb: if exists r.capacity_latest then float(v: r.capacity_latest) / 1048576.0 else 0.0,
      used_gb: if exists r.used_latest then float(v: r.used_latest) / 1048576.0 else 0.0,
      used_percent: if exists r.usage_average then float(v: r.usage_average) else 0.0,
  }))
  |> sort(columns: ["used_percent"], desc: true)
  // |> filter(fn: (r) => r.used_percent > 80.0)
