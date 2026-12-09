#!/usr/bin/env bash
# Menu cài đặt VM Monitor Agent trên Linux.
#
#   sudo ./setup.sh
#
# Hai kiểu agent, mỗi kiểu chạy bằng Docker hoặc service systemd:
#   - Gửi về web admin (portal): vCenter / Proxmox khai báo trên web admin, agent tự lấy về bằng API key.
#   - Ghi thẳng InfluxDB (không cần web admin): vCenter / Proxmox khai báo ngay trong menu này.
#
# Service systemd: mã ở /opt/vm-monitor-agent, cấu hình + bí mật ở /etc/vm-monitor-agent (quyền 600 / 640),
#                  log ở /var/lib/vm-monitor-agent. Cần python3 + python3-venv, pip tải pyvmomi.
# Docker:          dùng docker-compose.yml / docker-compose.influx.yml trong thư mục này; cấu hình ghi vào
#                  .env / .env.influx / influx-agent.json cạnh script.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ETC=/etc/vm-monitor-agent
OPT=/opt/vm-monitor-agent
VAR=/var/lib/vm-monitor-agent
SVC_PORTAL=vm-monitor-collector
SVC_INFLUX=vm-monitor-influx-agent
IMAGE=vm-monitor-agent:latest
INFLUX_COMPOSE="$HERE/docker-compose.influx.yml"

[ "$(id -u)" -eq 0 ] || { echo "Chạy bằng sudo / root:  sudo $0"; exit 1; }

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'; else B=; G=; Y=; R=; C=; N=; fi
ok()   { echo "${G}✔ $*${N}"; }
warn() { echo "${Y}! $*${N}"; }
err()  { echo "${R}✘ $*${N}"; }
pause() { [ -t 0 ] && read -rp "Nhấn Enter để tiếp tục..." _ ; }

# ask VAR "câu hỏi" [mặc định]
ask() {
  local __v __d="${3:-}"
  read -rp "$2${__d:+ [$__d]}: " __v || __v=""
  printf -v "$1" '%s' "${__v:-$__d}"
}
# ask_secret VAR "câu hỏi" [cho-phép-bỏ-trống=1]
ask_secret() {
  local __v
  while :; do
    read -rsp "$2: " __v || __v=""; echo
    [ -n "$__v" ] || [ "${3:-0}" = 1 ] && break
    warn "Không được bỏ trống"
  done
  case "$__v" in *$'\n'*) err "Không hỗ trợ ký tự xuống dòng"; return 1 ;; esac
  printf -v "$1" '%s' "$__v"
}
yesno() { local a; read -rp "$1 [${2:-y}/$( [ "${2:-y}" = y ] && echo n || echo y )]: " a || a=""; a="${a:-${2:-y}}"; [[ "$a" =~ ^[YyCc] ]]; }

have_docker() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }
# ---------- giới hạn tài nguyên (CPU / RAM) ----------
limits_get() { if [ -f "$ETC/limits-$1" ]; then cat "$ETC/limits-$1"; else echo "1 512m"; fi; }
ask_limits() {  # ask_limits portal|influx docker|service
  local cur cpu mem p; cur="$(limits_get "$1")"
  echo "Giới hạn tài nguyên cho agent (bảo vệ máy khi có sự cố; vCenter vài nghìn VM nên để RAM 1g):"
  while :; do
    ask cpu "  CPU tối đa (số lõi, vd 0.5 / 1 / 2)" "${cur% *}"
    [[ "$cpu" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v c="$cpu" 'BEGIN{exit !(c>0)}' && break
    warn "Nhập số lớn hơn 0"
  done
  while :; do
    ask mem "  RAM tối đa (vd 256m / 512m / 1g)" "${cur#* }"
    [[ "$mem" =~ ^[0-9]+[mMgG]$ ]] && [ "${mem%[mMgG]}" -gt 0 ] && break
    warn "Nhập dạng 512m hoặc 1g"
  done
  mem="$(echo "$mem" | tr 'MG' 'mg')"
  install -d -m 750 "$ETC"; echo "$cpu $mem" > "$ETC/limits-$1"
  if [ "$2" = docker ]; then
    [ "$1" = portal ] && p=AGENT || p=INFLUX_AGENT
    setenv "$HERE/.env" "${p}_CPUS" "$cpu"; setenv "$HERE/.env" "${p}_MEM" "$mem"
  fi
}
mode_of() { cat "$ETC/mode-$1" 2>/dev/null || true; }      # portal | influx -> docker | service | ""
set_mode() { install -d -m 750 "$ETC"; if [ -n "$2" ]; then echo "$2" > "$ETC/mode-$1"; else rm -f "$ETC/mode-$1"; fi; }

# ---------- file KEY=VALUE (dùng chung cho systemd EnvironmentFile và docker compose env_file) ----------
setenv() {  # setenv file KEY value
  local f="$1" k="$2" v="$3" line
  case "$v" in *"'"*) line="$k=$v" ;; *) line="$k='$v'" ;; esac
  touch "$f"; chmod 600 "$f"
  grep -v "^$k=" "$f" > "$f.tmp" 2>/dev/null || true
  printf '%s\n' "$line" >> "$f.tmp"; mv "$f.tmp" "$f"; chmod 600 "$f"
}
delenv() { [ -f "$1" ] && { grep -v "^$2=" "$1" > "$1.tmp"; mv "$1.tmp" "$1"; chmod 600 "$1"; }; }
getenv() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" | tail -1 | sed "s/^'\(.*\)'$/\1/"; }

# ---------- python (máy có python3, hoặc mượn python trong image agent) ----------
pyrun() {  # pyrun <thư mục cần mount> -- <tham số>; mã python đọc từ stdin
  local dir="$1"; shift
  if command -v python3 >/dev/null 2>&1; then python3 - "$@"
  elif have_docker && docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker run --rm -i --user 0 -v "$dir:$dir" --entrypoint python "$IMAGE" - "$@"
  else err "Cần python3 (hoặc image $IMAGE) để sửa influx-agent.json"; return 1; fi
}

# Sửa influx-agent.json: init | add | list | remove
JSON_TOOL='
import json, os, re, sys
act, path = sys.argv[1], sys.argv[2]
a = sys.argv[3:]
def load():
    try:
        with open(path, encoding="utf-8") as f: return json.load(f)
    except FileNotFoundError: return {"vcenters": []}
def save(d):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f: json.dump(d, f, ensure_ascii=False, indent=2); f.write("\n")
    os.replace(tmp, path)
d = load()
if act == "init":
    name, url, ver, org, bucket, db, user, insecure = a
    ic = dict(d.get("influxdb") or {})
    ic.update({"url": url, "version": int(ver), "insecure": insecure == "1"})
    if ver == "1":
        ic.update({"database": db}); ic.pop("org", None); ic.pop("bucket", None)
        if user: ic["username"] = user
    else:
        ic.update({"org": org, "bucket": bucket}); ic.pop("database", None); ic.pop("username", None)
    ic.setdefault("include", []); ic.setdefault("batchSeconds", 10); ic.setdefault("heartbeat", True)
    d["name"], d["influxdb"] = name, ic
    d.setdefault("vcenters", [])
    save(d)
elif act == "add":
    typ, host, port, user, site = a
    vcs = [v for v in d.get("vcenters", []) if not (str(v.get("host")).lower() == host.lower() and int(v.get("port") or 0) == int(port))]
    v = {"type": typ, "host": host, "port": int(port), "user": user, "site": site}
    if typ == "vmware": v.update({"include": ["*"], "exclude": ["vCLS-*"]})
    vcs.append(v); d["vcenters"] = vcs; save(d)
    print("VCENTER_PASSWORD_" + re.sub(r"[^A-Za-z0-9]", "_", site).upper())
elif act == "list":
    for i, v in enumerate(d.get("vcenters", []), 1):
        t, h, p, u, st = v.get("type", "vmware"), v.get("host"), v.get("port", ""), v.get("user"), v.get("site", "auto")
        off = "  (đã tắt)" if v.get("enabled") is False else ""
        print(f"{i}) {t:8} {h}:{p}  user={u}  site={st}{off}")
elif act == "remove":
    def key_of(v):
        lbl = v.get("site") if v.get("site", "auto") != "auto" else v.get("host")
        return "VCENTER_PASSWORD_" + re.sub(r"[^A-Za-z0-9]", "_", str(lbl)).upper()
    vcs = d.get("vcenters", []); i = int(a[0]) - 1 if a[0].isdigit() else -1
    if 0 <= i < len(vcs):
        v = vcs.pop(i); save(d)
        k = key_of(v)
        print("KEEP" if any(key_of(x) == k for x in vcs) else k)
elif act == "count":
    print(len(d.get("vcenters", [])))
'

# ---------- đường dẫn cấu hình theo kiểu chạy ----------
influx_cfg() { [ "$(mode_of influx)" = docker ] && echo "$HERE/influx-agent.json" || echo "$ETC/influx-agent.json"; }
influx_env() { [ "$(mode_of influx)" = docker ] && echo "$HERE/.env.influx" || echo "$ETC/influx.env"; }

# ---------- service systemd ----------
install_code() {
  if ! command -v python3 >/dev/null 2>&1 || ! python3 -m venv -h >/dev/null 2>&1 || ! python3 -c 'import ensurepip' 2>/dev/null; then
    err "Cần python3 + venv. Cài:  Ubuntu / Debian: apt install -y python3 python3-venv   ·   RHEL / Rocky: dnf install -y python3"
    return 1
  fi
  id vmagent >/dev/null 2>&1 || useradd --system --home "$VAR" --shell /usr/sbin/nologin vmagent
  install -d -m 755 "$OPT"
  install -d -o vmagent -g vmagent -m 750 "$VAR"
  install -d -o root -g vmagent -m 750 "$ETC"
  install -m 644 "$HERE"/collector/*.py "$OPT/"
  if [ ! -x "$OPT/venv/bin/python" ] || ! "$OPT/venv/bin/python" -c 'import pyVmomi' 2>/dev/null; then
    echo "Tạo môi trường Python + cài pyvmomi (cần tải từ pypi.org)..."
    python3 -m venv "$OPT/venv" && "$OPT/venv/bin/pip" install -q --disable-pip-version-check -r "$HERE/requirements.txt" \
      || { err "Không cài được pyvmomi (máy không ra được internet?)"; return 1; }
  fi
  ok "Đã cài mã agent vào $OPT"
}
write_unit() {  # write_unit tên mô-tả env-file lệnh log portal|influx
  local lim cpu mem; lim="$(limits_get "$6")"; cpu="${lim% *}"; mem="${lim#* }"
  cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$2
After=network-online.target
Wants=network-online.target

[Service]
User=vmagent
WorkingDirectory=$OPT
EnvironmentFile=$3
Environment=PYTHONUNBUFFERED=1 COLLECTOR_LOG=$VAR/$5
ExecStart=$OPT/venv/bin/python $4
Restart=always
RestartSec=10
MemoryMax=$(echo "$mem" | tr 'mg' 'MG')
CPUQuota=$(awk -v c="$cpu" 'BEGIN{printf "%d%%", c*100}')
TasksMax=200
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$VAR
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

# ---------- 1. agent gửi về web admin ----------
setup_portal() {
  echo; echo "${B}Agent gửi về web admin${N}: vCenter / Proxmox khai báo trên web admin (Cài đặt → vCenter), agent tự lấy về."
  echo "Trước tiên: web admin → Cài đặt → vCenter → ＋ Thêm collector cho site ở xa → copy API key."
  local mode; mode="$(choose_mode portal)" || return
  local envf; [ "$mode" = docker ] && envf="$HERE/.env" || envf="$ETC/portal.env"
  local url key ins name
  ask url "Địa chỉ web admin (vd https://monitor.congty.vn:3443)" "$(getenv "$envf" MONITOR_SERVER)"
  [ -n "$url" ] || { err "Thiếu địa chỉ web admin"; return; }
  url="${url%/}"
  if [ -n "$(getenv "$envf" MONITOR_TOKEN)" ]; then ask_secret key "API key collector (Enter = giữ key cũ)" 1 || return; else ask_secret key "API key collector" || return; fi
  [ -n "$key" ] || key="$(getenv "$envf" MONITOR_TOKEN)"
  ins=0; case "$url" in https:*) yesno "Web admin dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?" n && ins=1 ;; esac
  check_portal "$url" "$key" "$ins" || { yesno "Vẫn tiếp tục cài?" n || return; }
  ask_limits portal "$mode"

  [ "$mode" = service ] && { install_code || return; }
  setenv "$envf" MONITOR_SERVER "$url"
  setenv "$envf" MONITOR_TOKEN "$key"
  setenv "$envf" MONITOR_INSECURE "$ins"
  [ -n "$(getenv "$envf" TZ)" ] || setenv "$envf" TZ "Asia/Ho_Chi_Minh"
  if [ "$mode" = docker ]; then
    install -d -o 10001 -m 755 "$HERE/data"
    (cd "$HERE" && docker compose up -d --build) || { err "docker compose lỗi"; return; }
  else
    write_unit "$SVC_PORTAL" "VM Monitor collector (gửi về web admin)" "$envf" "$OPT/vcenter_collector.py" collector.log portal
    systemctl enable "$SVC_PORTAL" >/dev/null 2>&1; systemctl restart "$SVC_PORTAL"
  fi
  set_mode portal "$mode"
  ok "Đã chạy agent gửi về web admin ($mode). Thêm vCenter / Proxmox trên web admin, chọn 'Chạy bởi collector' = tên API key."
  sleep 4; show_logs portal 15
}
check_portal() {  # url key insecure
  command -v curl >/dev/null 2>&1 || { warn "Không có curl — bỏ qua bước kiểm tra kết nối"; return 0; }
  local k=(); [ "$3" = 1 ] && k=(-k)
  local code; code="$(curl -s "${k[@]}" -m 15 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $2" "$1/api/v1/collector/config?name=setup-check")"
  case "$code" in
    200) ok "Kết nối web admin OK, API key hợp lệ"; return 0 ;;
    401|403) err "Web admin từ chối API key (HTTP $code) — kiểm tra lại key (vai trò collector)"; return 1 ;;
    000) err "Không kết nối được $1 (sai địa chỉ / tường lửa / chứng chỉ HTTPS)"; return 1 ;;
    *) warn "Web admin trả HTTP $code"; return 1 ;;
  esac
}

influx_portal() {  # tuỳ chọn: Influx Agent báo trạng thái về web admin (không gửi số liệu VM)
  local envf="$1" cur purl="" pkey="" pins=0 def=n
  cur="$(getenv "$envf" MONITOR_SERVER)"; [ -n "$cur" ] && def=y
  if ! yesno "Báo trạng thái agent về web admin (hiện trong Cài đặt → vCenter → Collector)?" "$def"; then
    delenv "$envf" MONITOR_SERVER; delenv "$envf" MONITOR_TOKEN; delenv "$envf" MONITOR_INSECURE; return 0
  fi
  echo "  Web admin → Cài đặt → vCenter → ＋ Thêm collector cho site ở xa → copy API key."
  ask purl "Địa chỉ web admin (vd https://monitor.example.com:3443)" "$cur"; purl="${purl%/}"
  [ -n "$purl" ] || { warn "Thiếu địa chỉ — bỏ qua báo trạng thái"; return 0; }
  if [ -n "$(getenv "$envf" MONITOR_TOKEN)" ]; then ask_secret pkey "API key collector (Enter = giữ key cũ)" 1 || return 0
  else ask_secret pkey "API key collector" || return 0; fi
  [ -n "$pkey" ] || pkey="$(getenv "$envf" MONITOR_TOKEN)"
  case "$purl" in https:*) local d2=n; [ "$(getenv "$envf" MONITOR_INSECURE)" = 1 ] && d2=y
    yesno "Web admin dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?" "$d2" && pins=1 ;; esac
  check_portal "$purl" "$pkey" "$pins" || yesno "Vẫn lưu?" n || return 0
  setenv "$envf" MONITOR_SERVER "$purl"; setenv "$envf" MONITOR_TOKEN "$pkey"; setenv "$envf" MONITOR_INSECURE "$pins"
}

# ---------- 2. agent ghi thẳng InfluxDB ----------
setup_influx() {
  echo; echo "${B}Influx Agent${N}: đọc vCenter / Proxmox rồi ghi thẳng InfluxDB (vsphere_* / proxmox_*), không cần web admin."
  local mode; mode="$(choose_mode influx)" || return
  set_mode influx "$mode"
  local cfg envf; cfg="$(influx_cfg)"; envf="$(influx_env)"
  if [ "$mode" = service ]; then install_code || { set_mode influx ""; return; }
  else
    (cd "$HERE" && docker compose -f "$INFLUX_COMPOSE" build) || { err "Không build được image"; set_mode influx ""; return; }
  fi
  local ver url org bucket db user name ins=0 tok
  ask ver "Phiên bản InfluxDB (2 = 2.x/3.x token, 1 = 1.x database)" "2"
  ask url "URL InfluxDB (vd http://10.0.0.5:8086)" ""
  [ -n "$url" ] || { err "Thiếu URL"; return; }
  url="${url%/}"
  org=""; bucket=""; db=""; user=""
  if [ "$ver" = 1 ]; then
    ask db "Database" "vm_monitor"; ask user "Username (bỏ trống nếu không bật auth)" ""
    if [ -n "$user" ]; then ask_secret tok "Mật khẩu InfluxDB" || return; setenv "$envf" INFLUX_PASSWORD "$tok"; fi
    delenv "$envf" INFLUX_TOKEN
  else
    ask org "Organization" ""; ask bucket "Bucket" "vm-monitor"
    if [ -n "$(getenv "$envf" INFLUX_TOKEN)" ]; then ask_secret tok "Token ghi bucket (Enter = giữ token cũ)" 1 || return; else ask_secret tok "Token ghi bucket" || return; fi
    [ -n "$tok" ] && setenv "$envf" INFLUX_TOKEN "$tok"
    delenv "$envf" INFLUX_PASSWORD
  fi
  case "$url" in https:*) yesno "InfluxDB dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?" n && ins=1 ;; esac
  ask name "Tên agent (tag agent trong vm_agent)" "$(hostname)"
  ask_limits influx "$mode"
  influx_portal "$envf"
  [ -n "$(getenv "$envf" TZ)" ] || setenv "$envf" TZ "Asia/Ho_Chi_Minh"
  pyrun "$(dirname "$cfg")" init "$cfg" "$name" "$url" "$ver" "$org" "$bucket" "$db" "$user" "$ins" <<<"$JSON_TOOL" || return
  fix_perms
  ok "Đã lưu $cfg"
  influx_test || { yesno "Ghi thử lỗi — vẫn tiếp tục?" n || return; }
  if [ "$(pyrun "$(dirname "$cfg")" count "$cfg" <<<"$JSON_TOOL")" = 0 ]; then
    if [ -n "$(getenv "$envf" MONITOR_SERVER)" ]; then
      echo "vCenter / Proxmox có thể khai báo trên web admin (Chạy bởi collector = API key này) hoặc thêm trên máy agent."
      if yesno "Thêm vCenter / Proxmox trên máy agent ngay bây giờ?" n; then
        add_conn norestart || true
        while yesno "Thêm kết nối khác?" n; do add_conn norestart || true; done
      fi
    else
      echo "Thêm vCenter / Proxmox đầu tiên:"
      add_conn norestart || true
      while yesno "Thêm kết nối khác?" n; do add_conn norestart || true; done
    fi
  fi
  influx_start
}
influx_test() {
  echo "Ghi thử 1 điểm vmportal_test vào InfluxDB..."
  if [ "$(mode_of influx)" = docker ]; then
    (cd "$HERE" && docker compose -f "$INFLUX_COMPOSE" run --rm -T influx-agent --test)
  else
    (set -a; . "$(influx_env)"; set +a; runuser -u vmagent -- "$OPT/venv/bin/python" "$OPT/influx_agent.py" --config "$(influx_cfg)" --test)
  fi
}
influx_start() {
  if [ "$(pyrun "$(dirname "$(influx_cfg)")" count "$(influx_cfg)" <<<"$JSON_TOOL")" = 0 ]; then
    if [ -z "$(getenv "$(influx_env)" MONITOR_SERVER)" ]; then
      warn "Chưa có vCenter / Proxmox nào — thêm bằng mục 3 (hoặc kết nối web admin ở mục 2) rồi agent sẽ chạy"; return
    fi
    echo "Chưa có vCenter / Proxmox trên máy agent — agent sẽ nhận các vCenter / Proxmox giao trên web admin."
  fi
  if [ "$(mode_of influx)" = docker ]; then
    install -d -o 10001 -m 755 "$HERE/data"
    (cd "$HERE" && docker compose -f "$INFLUX_COMPOSE" up -d --force-recreate) || { err "docker compose lỗi"; return; }
  else
    write_unit "$SVC_INFLUX" "VM Monitor Influx Agent (vCenter / Proxmox -> InfluxDB)" "$(influx_env)" \
      "$OPT/influx_agent.py --config $(influx_cfg)" influx-agent.log influx
    systemctl enable "$SVC_INFLUX" >/dev/null 2>&1; systemctl restart "$SVC_INFLUX"
  fi
  ok "Influx Agent đang chạy ($(mode_of influx))"
  sleep 5; show_logs influx 12
}
fix_perms() {
  local cfg envf; cfg="$(influx_cfg)"; envf="$(influx_env)"
  if [ "$(mode_of influx)" = docker ]; then chmod 644 "$cfg"; else chown root:vmagent "$cfg"; chmod 640 "$cfg"; fi
  [ -f "$envf" ] && chmod 600 "$envf"
}

# ---------- 3. thêm / xoá vCenter, Proxmox cho Influx Agent ----------
need_influx() { [ -n "$(mode_of influx)" ] || { warn "Chưa cài Influx Agent — chọn mục 2 trước"; return 1; }; }
add_conn() {
  need_influx || return 1
  local t typ host port user site pw key def_port def_user
  ask t "Loại: 1 = VMware vCenter, 2 = Proxmox VE" "1"
  if [ "$t" = 2 ]; then typ=proxmox; def_port=8006; def_user='monitor@pve!portal'
    echo "  Proxmox: Datacenter → Permissions → API Tokens → Add (bỏ tick Privilege Separation), gán role PVEAuditor ở path /."
  else typ=vmware; def_port=443; def_user='monitor@vsphere.local'; fi
  ask host "Địa chỉ (IP / tên miền)" ""; [ -n "$host" ] || { err "Thiếu địa chỉ"; return 1; }
  ask port "Cổng" "$def_port"
  [[ "$port" =~ ^[0-9]+$ ]] || { err "Cổng không hợp lệ"; return 1; }
  ask user "Tài khoản$( [ $typ = proxmox ] && echo ' (user@realm!tokenid)')" "$def_user"
  while :; do
    ask site "Tên site (chữ, số, - . _; dùng làm tag site)" ""
    [[ "$site" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && break
    warn "Tên site chỉ gồm chữ không dấu, số, - . _"
  done
  ask_secret pw "$( [ $typ = proxmox ] && echo 'Secret của API token' || echo 'Mật khẩu vCenter')" || return 1
  local cfg; cfg="$(influx_cfg)"
  key="$(pyrun "$(dirname "$cfg")" add "$cfg" "$typ" "$host" "$port" "$user" "$site" <<<"$JSON_TOOL")" || return 1
  setenv "$(influx_env)" "$key" "$pw"
  fix_perms
  ok "Đã thêm $typ $host (site $site); mật khẩu lưu ở $(influx_env) ($key)"
  [ "${1:-}" = norestart ] || influx_start
}
list_conn() { need_influx || return 1; local cfg; cfg="$(influx_cfg)"; echo "${B}Kết nối của Influx Agent${N} ($cfg):"; pyrun "$(dirname "$cfg")" list "$cfg" <<<"$JSON_TOOL"; }
remove_conn() {
  list_conn || return
  local i key cfg; cfg="$(influx_cfg)"
  ask i "Số thứ tự cần xoá (Enter = huỷ)" ""; [ -n "$i" ] || return
  key="$(pyrun "$(dirname "$cfg")" remove "$cfg" "$i" <<<"$JSON_TOOL")"
  [ -n "$key" ] || { err "Không có mục $i"; return; }
  [ "$key" = KEEP ] || delenv "$(influx_env)" "$key"
  ok "Đã xoá"; influx_start
}

# ---------- chọn Docker / service ----------
choose_mode() {  # in ra docker | service
  local cur; cur="$(mode_of "$1")"
  if [ -n "$cur" ]; then echo "  Đang cài kiểu: $cur — chạy lại để cập nhật cấu hình." >&2; echo "$cur"; return; fi
  if have_docker; then
    local m; read -rp "Chạy bằng: 1 = Docker, 2 = service systemd [1]: " m >&2 || m=""
    [ "${m:-1}" = 2 ] && echo service || echo docker
  else
    echo "  Không thấy Docker (docker compose) — cài dạng service systemd." >&2; echo service
  fi
}

# ---------- trạng thái, log, gỡ ----------
state_of() {
  case "$(mode_of "$1")" in
    docker) local n; [ "$1" = portal ] && n=vm-monitor-agent || n=vm-monitor-influx-agent
            echo "docker: $(docker inspect -f '{{.State.Status}}' "$n" 2>/dev/null || echo 'chưa chạy')" ;;
    service) local s; [ "$1" = portal ] && s=$SVC_PORTAL || s=$SVC_INFLUX; echo "service $s: $(systemctl is-active "$s" 2>/dev/null)" ;;
    *) echo "chưa cài" ;;
  esac
}
show_logs() {  # show_logs portal|influx [dòng]
  local n="${2:-40}"
  case "$(mode_of "$1")" in
    docker) docker logs --tail "$n" "$( [ "$1" = portal ] && echo vm-monitor-agent || echo vm-monitor-influx-agent )" 2>&1 ;;
    service) journalctl -u "$( [ "$1" = portal ] && echo $SVC_PORTAL || echo $SVC_INFLUX )" -n "$n" --no-pager -o cat 2>/dev/null ;;
    *) echo "($1: chưa cài)" ;;
  esac
}
restart_agent() {
  case "$(mode_of "$1")" in
    docker) if [ "$1" = portal ]; then (cd "$HERE" && docker compose up -d --force-recreate); else influx_start; fi ;;
    service) systemctl restart "$( [ "$1" = portal ] && echo $SVC_PORTAL || echo $SVC_INFLUX )" ;;
  esac
}
pick_kind() { local k; ask k "Agent nào: 1 = gửi web admin, 2 = Influx Agent" "${1:-1}"; [ "$k" = 2 ] && echo influx || echo portal; }
uninstall() {
  local k; k="$(pick_kind)"
  [ -n "$(mode_of "$k")" ] || { warn "$k chưa cài"; return; }
  yesno "Gỡ agent $k ($(mode_of "$k"))?" n || return
  if [ "$(mode_of "$k")" = docker ]; then
    if [ "$k" = portal ]; then (cd "$HERE" && docker compose down); else (cd "$HERE" && docker compose -f "$INFLUX_COMPOSE" down); fi
  else
    local s; [ "$k" = portal ] && s=$SVC_PORTAL || s=$SVC_INFLUX
    systemctl disable --now "$s" 2>/dev/null; rm -f "/etc/systemd/system/$s.service"; systemctl daemon-reload
  fi
  if yesno "Xoá luôn cấu hình + mật khẩu đã lưu của agent này?" n; then
    if [ "$k" = portal ]; then rm -f "$ETC/portal.env" "$HERE/.env"; else rm -f "$ETC/influx.env" "$ETC/influx-agent.json" "$HERE/.env.influx" "$HERE/influx-agent.json"; fi
  fi
  set_mode "$k" ""
  if [ -z "$(mode_of portal)$(mode_of influx)" ] && [ -d "$OPT" ] && yesno "Không còn agent dạng service nào — xoá $OPT và $VAR?" n; then
    rm -rf "$OPT" "$VAR"
  fi
  ok "Đã gỡ $k"
}

# ---------- menu ----------
while :; do
  echo
  echo "${B}${C}══════════ VM Monitor Agent ══════════${N}"
  echo "  Gửi về web admin : $(state_of portal)"
  echo "  Influx Agent     : $(state_of influx)"
  echo "${C}──────────────────────────────────────${N}"
  echo "  1) Cài / cập nhật agent GỬI VỀ WEB ADMIN (portal)"
  echo "  2) Cài / cập nhật agent GHI THẲNG INFLUXDB (không cần web admin)"
  echo "  3) Influx Agent: thêm vCenter / Proxmox"
  echo "  4) Influx Agent: xem / xoá vCenter, Proxmox"
  echo "  5) Influx Agent: ghi thử InfluxDB"
  echo "  6) Xem log"
  echo "  7) Khởi động lại agent"
  echo "  8) Gỡ cài đặt"
  echo "  0) Thoát"
  read -rp "Chọn: " c || exit 0
  case "$c" in
    1) setup_portal; pause ;;
    2) setup_influx; pause ;;
    3) add_conn; pause ;;
    4) remove_conn; pause ;;
    5) need_influx && influx_test; pause ;;
    6) k="$(pick_kind)"; show_logs "$k" 40; pause ;;
    7) k="$(pick_kind)"; restart_agent "$k" && ok "Đã khởi động lại"; pause ;;
    8) uninstall; pause ;;
    0|q|Q) exit 0 ;;
    *) warn "Chọn 0-8" ;;
  esac
done
