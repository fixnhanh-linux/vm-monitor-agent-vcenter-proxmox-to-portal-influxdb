// Dung lượng datastore (VMware) / storage (Proxmox) hiện tại
// Dữ liệu do VM Monitor Agent / portal ghi (định dạng Telegraf vSphere): VMware = vsphere_*, Proxmox = proxmox_*.
// Dùng nguyên văn trong Grafana (nguồn InfluxDB, ngôn ngữ Flux) hoặc InfluxDB → Data Explorer → Script Editor.
// Đổi "vm-monitor" nếu bucket tên khác.
// Cần ghi measurement datastore: InfluxDB include rỗng hoặc có vsphere_datastore_disk.
// over_provisioned_percent > 100 = đã cấp phát (thin) nhiều hơn dung lượng thật.
from(bucket: "vm-monitor")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement == "vsphere_datastore_disk" or r._measurement == "proxmox_storage_disk")
  |> filter(fn: (r) => r._field == "capacity_latest" or r._field == "used_latest" or r._field == "provisioned_latest")
  |> last()
  |> group(columns: ["site", "dsname", "platform"])
  |> pivot(rowKey: ["site", "dsname", "platform"], columnKey: ["_field"], valueColumn: "_value")
  |> group()
  |> map(fn: (r) => {
      cap = if exists r.capacity_latest then float(v: r.capacity_latest) else 0.0
      used = if exists r.used_latest then float(v: r.used_latest) else 0.0
      prov = if exists r.provisioned_latest then float(v: r.provisioned_latest) else 0.0
      return {
        site: r.site, datastore: r.dsname, platform: r.platform,
        size_tb: cap / 1073741824.0, used_tb: used / 1073741824.0,
        used_percent: if cap > 0.0 then used / cap * 100.0 else 0.0,
        over_provisioned_percent: if cap > 0.0 then prov / cap * 100.0 else 0.0,
      }
  })
  |> sort(columns: ["used_percent"], desc: true)
