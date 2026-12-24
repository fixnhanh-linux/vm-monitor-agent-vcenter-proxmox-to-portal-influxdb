#!/usr/bin/env bash
# Menu cai dat VM Monitor Agent tren Linux.
#
#   sudo ./setup.sh
#
# Hai kieu agent, moi kieu chay bang Docker hoac service systemd:
#   - Gui ve web admin (portal): vCenter / Proxmox khai bao tren web admin, agent tu lay ve bang API key.
#   - Ghi thang InfluxDB (khong can web admin): vCenter / Proxmox khai bao ngay trong menu nay.
#
# Service systemd: ma o /opt/vm-monitor-agent, cau hinh + bi mat o /etc/vm-monitor-agent (quyen 600 / 640),
#                  log o /var/lib/vm-monitor-agent. Can python3 + python3-venv, pip tai pyvmomi.
# Docker:          dung docker-compose.yml / docker-compose.influx.yml trong thu muc nay; cau hinh ghi vao
#                  .env / .env.influx / influx-agent.json canh script.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ETC=/etc/vm-monitor-agent
OPT=/opt/vm-monitor-agent
VAR=/var/lib/vm-monitor-agent
SVC_PORTAL=vm-monitor-collector
SVC_INFLUX=vm-monitor-influx-agent
IMAGE=vm-monitor-agent:latest
INFLUX_COMPOSE="$HERE/docker-compose.influx.yml"
SPLIT_COMPOSE="$HERE/docker-compose.split.yml"   # sudo ./setup.sh --split: moi vCenter / Proxmox 1 container (file sinh tu dong)

[ "$(id -u)" -eq 0 ] || { echo "Chay bang sudo / root:  sudo $0"; exit 1; }

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'; else B=; G=; Y=; R=; C=; N=; fi
ok()   { echo "${G}✔ $*${N}"; }
warn() { echo "${Y}! $*${N}"; }
err()  { echo "${R}✘ $*${N}"; }
pause() { [ -t 0 ] && read -rp "Nhan Enter de tiep tuc..." _ ; }
eof() { echo >&2; echo "${R}x Het dau vao (stdin da dong) - thoat${N}" >&2; exit 1; }  # tranh lap vo han khi khong con gi de doc

# ask VAR "cau hoi" [mac dinh]
ask() {
  local __v __d="${3:-}"
  [ -n "${AUTO:-}" ] && { printf -v "$1" '%s' "$__d"; return 0; }  # AUTO=1: khong hoi, lay mac dinh (bo cap nhat / cai tu web)
  read -rp "$2${__d:+ [$__d]}: " __v || [ -n "$__v" ] || eof
  printf -v "$1" '%s' "${__v:-$__d}"
}
# ask_secret VAR "cau hoi" [cho-phep-bo-trong=1]
ask_secret() {
  local __v
  while :; do
    read -rsp "$2: " __v || [ -n "$__v" ] || eof; echo
    [ -n "$__v" ] || [ "${3:-0}" = 1 ] && break
    warn "Khong duoc bo trong"
  done
  case "$__v" in *$'\n'*) err "Khong ho tro ky tu xuong dong"; return 1 ;; esac
  printf -v "$1" '%s' "$__v"
}
yesno() { [ -n "${AUTO:-}" ] && { [[ "${2:-y}" =~ ^[YyCc] ]]; return; }; local a; read -rp "$1 [${2:-y}/$( [ "${2:-y}" = y ] && echo n || echo y )]: " a || [ -n "$a" ] || eof; a="${a:-${2:-y}}"; [[ "$a" =~ ^[YyCc] ]]; }

# docker compose (plugin) hoac docker-compose (ban tach roi, may cu)
# ten project co dinh (khong theo ten thu muc) -> doi ten / chuyen thu muc agent roi ./setup.sh --upgrade la xong
dc() {
  local p=vm-monitor-agent a
  for a in "$@"; do [ "$a" = "$INFLUX_COMPOSE" ] && p=vm-monitor-influx-agent; done
  # da tach container theo vCenter: moi lenh compose cua agent web deu kem file split (cap nhat, khoi dong lai, go)
  [ "$p" = vm-monitor-agent ] && [ -f "$SPLIT_COMPOSE" ] && set -- -f "$HERE/docker-compose.yml" -f "$SPLIT_COMPOSE" "$@"
  if docker compose version >/dev/null 2>&1; then docker compose -p "$p" "$@"; else docker-compose -p "$p" "$@"; fi
}
# ghi thu muc + kieu cai vao file env cua agent -> agent bao len web admin (cot May)
stamp_dir() { setenv "$1" AGENT_DIR "$HERE"; setenv "$1" AGENT_INSTALL "$2"; setenv "$1" VMMON_AGENT_ID "$(agent_id)"; setenv "$1" VMMON_HOST "$(host_name)"; }
# ten may that (trong Docker, hostname la ma container)
host_name() { hostname -f 2>/dev/null | grep -E '^[A-Za-z0-9._-]{1,100}$' || hostname 2>/dev/null | tr -cd 'A-Za-z0-9._-' | head -c 100; }
# ma may agent (1.5.6+): web phan biet may cu / may moi khi chuyen collector sang server khac
agent_id() {
  local f="$ETC/agent-id"
  install -d -m 750 "$ETC"
  if ! [ -s "$f" ]; then
    { tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N | sha256sum; } | tr -dc 'a-f0-9' | head -c 16 > "$f"; chmod 644 "$f"
  fi
  cat "$f"
}
have_docker() { command -v docker >/dev/null 2>&1 && { docker compose version >/dev/null 2>&1 || docker-compose version >/dev/null 2>&1; }; }
# ---------- gioi han tai nguyen (CPU / RAM) ----------
limits_get() { if [ -f "$ETC/limits-$1" ]; then cat "$ETC/limits-$1"; else echo "1 512m"; fi; }
ask_limits() {  # ask_limits portal|influx docker|service
  local cur cpu mem p; cur="$(limits_get "$1")"
  echo "Gioi han tai nguyen cho agent (bao ve may khi co su co; vCenter vai nghin VM nen de RAM 1g):"
  while :; do
    ask cpu "  CPU toi da (so loi, vd 0.5 / 1 / 2)" "${cur% *}"
    [[ "$cpu" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v c="$cpu" 'BEGIN{exit !(c>0)}' && break
    warn "Nhap so lon hon 0"
  done
  while :; do
    ask mem "  RAM toi da (vd 256m / 512m / 1g)" "${cur#* }"
    [[ "$mem" =~ ^[0-9]+[mMgG]$ ]] && [ "${mem%[mMgG]}" -gt 0 ] && break
    warn "Nhap dang 512m hoac 1g"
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

# ---------- file KEY=VALUE (dung chung cho systemd EnvironmentFile va docker compose env_file) ----------
setenv() {  # setenv file KEY value
  local f="$1" k="$2" v="$3" line
  case "$v" in *"'"*) line="$k=$v" ;; *) line="$k='$v'" ;; esac
  touch "$f"; chmod 600 "$f"
  grep -v "^$k=" "$f" > "$f.tmp" 2>/dev/null || true
  printf '%s\n' "$line" >> "$f.tmp"; mv "$f.tmp" "$f"; chmod 600 "$f"
}
delenv() { [ -f "$1" ] && { grep -v "^$2=" "$1" > "$1.tmp"; mv "$1.tmp" "$1"; chmod 600 "$1"; }; }
getenv() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" | tail -1 | tr -d '\r' | sed "s/^'\(.*\)'$/\1/"; }

# ---------- python (may co python3, hoac muon python trong image agent) ----------
pyrun() {  # pyrun <thu muc can mount[:thu muc khac...]> <tham so>; ma python doc tu stdin
  local dir="$1" d vols=(); shift
  if command -v python3 >/dev/null 2>&1; then python3 - "$@"
  elif have_docker && docker image inspect "$IMAGE" >/dev/null 2>&1; then
    local IFS=:; for d in $dir; do [ -n "$d" ] && vols+=(-v "$d:$d"); done; unset IFS
    docker run --rm -i --user 0 "${vols[@]}" --entrypoint python "$IMAGE" - "$@"
  else err "Can python3 (hoac image $IMAGE) de sua influx-agent.json"; return 1; fi
}

# Sua influx-agent.json: init | add | list | remove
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
        off = "  (da tat)" if v.get("enabled") is False else ""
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

# ---------- duong dan cau hinh theo kieu chay ----------
influx_cfg() { [ "$(mode_of influx)" = docker ] && echo "$HERE/influx-agent.json" || echo "$ETC/influx-agent.json"; }
influx_env() { [ "$(mode_of influx)" = docker ] && echo "$HERE/.env.influx" || echo "$ETC/influx.env"; }

# ---------- service systemd ----------
install_code() {
  py_ok() { command -v python3 >/dev/null 2>&1 && python3 -m venv -h >/dev/null 2>&1 && python3 -c 'import ensurepip' 2>/dev/null; }
  if ! py_ok; then
    warn "May chua co python3 + venv (agent can de chay)."
    if command -v apt-get >/dev/null 2>&1 && yesno "Cai ngay: apt-get install -y python3 python3-venv ?" y; then
      echo "Dang cai python3 + venv..."; { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 python3-venv; } >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1 && yesno "Cai ngay: dnf install -y python3 ?" y; then
      echo "Dang cai python3..."; dnf install -y -q python3 >/dev/null 2>&1 || true
    fi
  fi
  if ! py_ok; then
    err "Can python3 + venv. Cai:  Ubuntu / Debian: apt install -y python3 python3-venv   -   RHEL / Rocky: dnf install -y python3"
    return 1
  fi
  id vmagent >/dev/null 2>&1 || useradd --system --home "$VAR" --shell /usr/sbin/nologin vmagent
  install -d -m 755 "$OPT"
  install -d -o vmagent -g vmagent -m 750 "$VAR"
  install -d -o root -g vmagent -m 750 "$ETC"
  install -m 644 "$HERE"/collector/*.py "$OPT/"
  if [ ! -x "$OPT/venv/bin/python" ] || ! "$OPT/venv/bin/python" -c 'import pyVmomi' 2>/dev/null; then
    echo "Tao moi truong Python + cai pyvmomi (can tai tu pypi.org)..."
    python3 -m venv "$OPT/venv" && "$OPT/venv/bin/pip" install -q --disable-pip-version-check -r "$HERE/requirements.txt" \
      || { err "Khong cai duoc pyvmomi (may khong ra duoc internet?)"; return 1; }
  fi
  ok "Da cai ma agent vao $OPT"
}
write_unit() {  # write_unit ten mo-ta env-file lenh log portal|influx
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

# ---------- bo cap nhat tu web admin (root, chay khi agent ghi file yeu cau) ----------
UPD_ST=/var/lib/vm-monitor-agent-update
install_updater() {
  [ -d /run/systemd/system ] || { warn "Khong co systemd - bo qua cap nhat agent tu web (cap nhat bang lenh)"; return 0; }
  # danh sach container / service cua agent cho web (Cai dat -> vCenter / Proxmox -> Collector): 30 giay 1 lan
  cat > /etc/systemd/system/vm-monitor-agent-inventory.service <<EOF
[Unit]
Description=VM Monitor Agent - danh sach container / service bao len web admin

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vm-monitor-agent-update --inventory
EOF
  cat > /etc/systemd/system/vm-monitor-agent-inventory.timer <<EOF
[Unit]
Description=VM Monitor Agent - danh sach container / service (30 giay)

[Timer]
OnBootSec=20s
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  install -m 755 "$HERE/agent-update.sh" /usr/local/sbin/vm-monitor-agent-update || return 0
  printf 'HERE=%s\n' "$HERE" > "$ETC/updater.conf"; chmod 644 "$ETC/updater.conf"
  install -d -m 755 "$UPD_ST"
  [ -f "$UPD_ST/status.json" ] || { echo '{"state":"idle"}' > "$UPD_ST/status.json"; chmod 644 "$UPD_ST/status.json"; }
  local paths="PathExists=$VAR/update-request"
  if [ "$(mode_of portal)" = docker ] || [ "$(mode_of influx)" = docker ]; then paths="$paths
PathExists=$HERE/data/update-request"; fi
  cat > /etc/systemd/system/vm-monitor-agent-update.path <<EOF
[Unit]
Description=VM Monitor Agent - cho yeu cau cap nhat tu web admin

[Path]
$paths

[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/vm-monitor-agent-update.service <<EOF
[Unit]
Description=VM Monitor Agent - cap nhat theo yeu cau tu web admin

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vm-monitor-agent-update
TimeoutStartSec=20min
EOF
  systemctl daemon-reload
  systemctl enable vm-monitor-agent-update.path >/dev/null 2>&1; systemctl restart vm-monitor-agent-update.path
  systemctl enable --now vm-monitor-agent-inventory.timer >/dev/null 2>&1 || true
  /usr/local/sbin/vm-monitor-agent-update --inventory >/dev/null 2>&1 || true
}
remove_updater() {
  systemctl disable --now vm-monitor-agent-update.path vm-monitor-agent-inventory.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/vm-monitor-agent-update.path /etc/systemd/system/vm-monitor-agent-update.service \
        /etc/systemd/system/vm-monitor-agent-inventory.service /etc/systemd/system/vm-monitor-agent-inventory.timer
  rm -f /usr/local/sbin/vm-monitor-agent-update "$ETC/updater.conf"
  rm -rf /var/lib/vm-monitor-agent-update
  systemctl daemon-reload
}

# Cap nhat khong hoi (bo cap nhat goi sau khi da thay ma moi): cai lai + chay lai cac agent dang co, giu cau hinh
# ---------- cap nhat cuon chieu (Docker): khong mat diem du lieu ----------
# 1. build image moi trong khi container cu van chay
# 2. container tam <ten>-next chay ban moi song song (cung cau hinh, VMMON_ROLLING=1: khong nhan yeu cau cap nhat)
# 3. container tam bao VMMON_READY (vong doc dau da gui xong) -> moi thay container chinh; ban moi loi -> giu ban cu
# 4. container chinh moi bao VMMON_READY -> dung container tam (thoat em, gui not vong dang doc)
# NO_ROLL=1 sudo ./setup.sh --upgrade: thay thang nhu truoc (nhanh hon, mat ~20-60 giay du lieu)
ROLL_WAIT="${ROLL_WAIT:-180}"
roll_ready() {  # roll_ready <container> <giay>: 0 = san sang, 1 = het gio, 2 = container da dung
  local i
  for i in $(seq 1 $(( $2 / 3 ))); do
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || return 2
    docker logs "$1" 2>&1 | grep -q VMMON_READY && return 0
    sleep 3
  done
  return 1
}
drop_containers() {  # drop_containers <project> [service]: go container compose cua agent (ke ca cai v1 da doi ten <ma>_<ten>), tru container tam
  local ids; ids="$(docker ps -aq --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.oneoff=False" ${2:+--filter "label=com.docker.compose.service=$2"})"
  [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1 || true
}
roll_up() {  # compose up 1 service; loi (docker-compose v1 khong tao lai duoc container) -> go container cu, tao moi
  local svc=$1 cn=$2 fr="$3" pj=vm-monitor-agent
  dc ${CF[@]+"${CF[@]}"} up -d --no-build $fr "$svc" && return 0
  [ "$cn" = vm-monitor-influx-agent ] && pj=vm-monitor-influx-agent
  warn "docker compose khong tao lai duoc $cn - go container cu roi tao moi"
  drop_containers "$pj" "$svc"
  dc ${CF[@]+"${CF[@]}"} up -d --no-build "$svc"
}
roll_one() {  # roll_one <service> <container> [co --force-recreate]   (file compose: mang CF)
  local svc=$1 cn=$2 fr="${3:-}" nx="$2-next" r
  docker rm -f "$nx" >/dev/null 2>&1 || true
  if [ -n "${NO_ROLL:-}" ] || [ "$(docker inspect -f '{{.State.Running}}' "$cn" 2>/dev/null)" != true ]; then
    roll_up "$svc" "$cn" "$fr"; return
  fi
  echo "  $cn: chay ban moi song song ($nx), cho vong doc dau gui xong..."
  if ! dc ${CF[@]+"${CF[@]}"} run -d --no-deps --name "$nx" -e VMMON_ROLLING=1 "$svc" >/dev/null; then
    warn "Khong chay duoc container tam - thay thang $cn"; roll_up "$svc" "$cn" "$fr"; return
  fi
  roll_ready "$nx" "$ROLL_WAIT"; r=$?
  if [ "$r" = 2 ]; then
    err "Ban moi dung ngay khi chay ($nx) - giu nguyen $cn ban cu. Log:"; docker logs --tail 15 "$nx" 2>&1 | sed 's/^/    /'
    docker rm -f "$nx" >/dev/null 2>&1
    docker tag vm-monitor-agent:prev vm-monitor-agent:latest 2>/dev/null || true  # image latest ve lai ban dang chay
    return 1
  fi
  [ "$r" = 1 ] && warn "$nx chua bao san sang sau ${ROLL_WAIT}s (vCenter cham / khong vao duoc?) - van thay $cn"
  if ! roll_up "$svc" "$cn" "$fr"; then docker rm -f "$nx" >/dev/null 2>&1; return 1; fi
  if [ "$r" = 0 ]; then
    roll_ready "$cn" "$ROLL_WAIT"; [ $? = 0 ] || warn "$cn moi chua bao san sang sau ${ROLL_WAIT}s - van dung container tam"
  fi
  docker stop -t 30 "$nx" >/dev/null 2>&1; docker rm -f "$nx" >/dev/null 2>&1
  docker tag vm-monitor-agent:latest vm-monitor-agent:good 2>/dev/null || true
  ok "$cn: da len ban moi (cap nhat cuon chieu, khong mat diem du lieu)"
}
keep_image() {  # :prev = image cua container dang chay (ban moi loi thi tra latest ve day); khong tag duoc -> ban chay tot gan nhat (:good)
  local id; id="$(docker inspect -f '{{.Image}}' "$1" 2>/dev/null)"
  { [ -n "$id" ] && docker tag "$id" vm-monitor-agent:prev 2>/dev/null; } || docker tag vm-monitor-agent:good vm-monitor-agent:prev 2>/dev/null || true
}
roll_portal() {  # agent web + cac container tach theo vCenter, lan luot tung cai
  local CF=() rc=0 s c
  keep_image vm-monitor-agent
  (cd "$HERE" && dc build) || return 1
  cd "$HERE" || return 1
  roll_one agent vm-monitor-agent || rc=1
  if [ "$rc" = 0 ] && [ -f "$SPLIT_COMPOSE" ]; then
    while read -r s c; do [ -n "$c" ] && { roll_one "$s" "$c" || rc=1; }; done < <(awk '/^  [a-z0-9-]+:/{s=$1; sub(":","",s)} /container_name:/{print s, $2}' "$SPLIT_COMPOSE")
  fi
  [ "$rc" = 0 ] && dc up -d --no-build --remove-orphans >/dev/null 2>&1
  return $rc
}
roll_influx() {
  local CF=(-f "$INFLUX_COMPOSE")
  keep_image vm-monitor-influx-agent
  (cd "$HERE" && dc ${CF[@]+"${CF[@]}"} build) || return 1
  cd "$HERE" && roll_one influx-agent vm-monitor-influx-agent --force-recreate
}

upgrade_all() {
  local rc=0
  case "$(mode_of portal)" in
    docker) install -d -o 10001 -m 755 "$HERE/data"; old_container docker; stamp_dir "$HERE/.env" docker
            roll_portal || rc=1 ;;
    service) stamp_dir "$ETC/portal.env" service
             if install_code; then
               write_unit "$SVC_PORTAL" "VM Monitor collector (gui ve web admin)" "$ETC/portal.env" "$OPT/vcenter_collector.py" collector.log portal
               systemctl restart "$SVC_PORTAL" || rc=1
             else rc=1; fi ;;
  esac
  case "$(mode_of influx)" in
    docker) install -d -o 10001 -m 755 "$HERE/data"; old_container docker vm-monitor-influx-agent; stamp_dir "$(influx_env)" docker
            roll_influx || rc=1 ;;
    service) stamp_dir "$(influx_env)" service
             if install_code; then
               write_unit "$SVC_INFLUX" "VM Monitor Influx Agent (vCenter / Proxmox -> InfluxDB)" "$(influx_env)" "$OPT/influx_agent.py --config $(influx_cfg)" influx-agent.log influx
               systemctl restart "$SVC_INFLUX" || rc=1
             else rc=1; fi ;;
  esac
  install_updater
  return $rc
}

# ---------- 1. agent gui ve web admin ----------
# container vm-monitor-agent khong thuoc thu muc nay (ban Docker cu cai tay): go di, agent moi thay the
# hoac thuoc project ten khac (ban truoc 1.4.4 dat ten project theo ten thu muc / da doi ten thu muc)
old_container() {  # old_container <docker|service> [ten container]
  local cn="${2:-vm-monitor-agent}" pj wd
  command -v docker >/dev/null 2>&1 || return 0
  docker inspect "$cn" >/dev/null 2>&1 || return 0
  pj="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$cn" 2>/dev/null)"
  wd="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$cn" 2>/dev/null)"
  [ "$1" = docker ] && [ "$pj" = "$cn" ] && return 0
  [ "$1" = docker ] && [ "$wd" = "$HERE" ] && echo "  Chuyen $cn sang ten project co dinh '$cn'" \
    || warn "Go container cu $cn (${wd:-cai tay}) - agent moi ($1) thay the"
  docker rm -f "$cn" >/dev/null 2>&1 || true
}

setup_portal() {
  echo; echo "${B}Agent gui ve web admin${N}: vCenter / Proxmox khai bao tren web admin (Cai dat -> vCenter), agent tu lay ve."
  echo "Truoc tien: web admin -> Cai dat -> vCenter -> + Them collector cho site o xa -> copy API key."
  local mode; mode="$(choose_mode portal)" || return
  local envf; [ "$mode" = docker ] && envf="$HERE/.env" || envf="$ETC/portal.env"
  local url key ins name src f
  # cau hinh cu: file cua kieu dang cai, hoac .env canh setup.sh, hoac .env cua ban Docker cu (/opt/vm-monitor-agent)
  src="$envf"
  if [ -z "$(getenv "$envf" MONITOR_SERVER)" ]; then
    for f in "$HERE/.env" "$OPT/.env"; do
      if [ -n "$(getenv "$f" MONITOR_SERVER)" ]; then src="$f"; echo "  Lay cau hinh cu tu $f (Enter = giu nguyen)."; break; fi
    done
  fi
  ask url "Dia chi web admin (vd https://monitor.congty.vn:3443)" "$(getenv "$src" MONITOR_SERVER)"
  [ -n "$url" ] || { err "Thieu dia chi web admin"; return; }
  url="${url%/}"
  if [ -n "$(getenv "$src" MONITOR_TOKEN)" ]; then ask_secret key "API key collector (Enter = giu key cu)" 1 || return; else ask_secret key "API key collector" || return; fi
  [ -n "$key" ] || key="$(getenv "$src" MONITOR_TOKEN)"
  ins=0; case "$url" in https:*) local d1=n; [ "$(getenv "$src" MONITOR_INSECURE)" = 1 ] && d1=y
    yesno "Web admin dung chung chi tu ky (bo kiem tra HTTPS)?" "$d1" && ins=1 ;; esac
  check_portal "$url" "$key" "$ins" || { yesno "Van tiep tuc cai?" n || return; }
  ask_limits portal "$mode"

  [ "$mode" = service ] && { install_code || return; }
  old_container "$mode"
  stamp_dir "$envf" "$mode"
  setenv "$envf" MONITOR_SERVER "$url"
  setenv "$envf" MONITOR_TOKEN "$key"
  setenv "$envf" MONITOR_INSECURE "$ins"
  [ -n "$(getenv "$envf" TZ)" ] || setenv "$envf" TZ "Asia/Ho_Chi_Minh"
  if [ "$mode" = docker ]; then
    install -d -o 10001 -m 755 "$HERE/data"
    (cd "$HERE" && dc up -d --build) || { err "docker compose loi"; return; }
  else
    write_unit "$SVC_PORTAL" "VM Monitor collector (gui ve web admin)" "$envf" "$OPT/vcenter_collector.py" collector.log portal
    systemctl enable "$SVC_PORTAL" >/dev/null 2>&1; systemctl restart "$SVC_PORTAL"
  fi
  set_mode portal "$mode"
  install_updater
  ok "Da chay agent gui ve web admin ($mode). Them vCenter / Proxmox tren web admin, chon 'Chay boi collector' = ten API key."
  sleep 4; show_logs portal 15
}
check_portal() {  # url key insecure
  command -v curl >/dev/null 2>&1 || { warn "Khong co curl - bo qua buoc kiem tra ket noi"; return 0; }
  local k=(); [ "$3" = 1 ] && k=(-k)
  local code; code="$(curl -s "${k[@]}" -m 15 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $2" "$1/api/v1/collector/config?name=setup-check")"
  case "$code" in
    200) ok "Ket noi web admin OK, API key hop le"; return 0 ;;
    401|403) err "Web admin tu choi API key (HTTP $code) - kiem tra lai key (vai tro collector)"; return 1 ;;
    000) err "Khong ket noi duoc $1 (sai dia chi / tuong lua / chung chi HTTPS)"; return 1 ;;
    *) warn "Web admin tra HTTP $code"; return 1 ;;
  esac
}

influx_portal() {  # tuy chon: Influx Agent bao trang thai ve web admin (khong gui so lieu VM)
  local envf="$1" cur purl="" pkey="" pins=0 def=n
  cur="$(getenv "$envf" MONITOR_SERVER)"; [ -n "$cur" ] && def=y
  if ! yesno "Bao trang thai agent ve web admin (hien trong Cai dat -> vCenter -> Collector)?" "$def"; then
    delenv "$envf" MONITOR_SERVER; delenv "$envf" MONITOR_TOKEN; delenv "$envf" MONITOR_INSECURE; return 0
  fi
  echo "  Web admin -> Cai dat -> vCenter -> + Them collector cho site o xa -> copy API key."
  ask purl "Dia chi web admin (vd https://monitor.example.com:3443)" "$cur"; purl="${purl%/}"
  [ -n "$purl" ] || { warn "Thieu dia chi - bo qua bao trang thai"; return 0; }
  if [ -n "$(getenv "$envf" MONITOR_TOKEN)" ]; then ask_secret pkey "API key collector (Enter = giu key cu)" 1 || return 0
  else ask_secret pkey "API key collector" || return 0; fi
  [ -n "$pkey" ] || pkey="$(getenv "$envf" MONITOR_TOKEN)"
  case "$purl" in https:*) local d2=n; [ "$(getenv "$envf" MONITOR_INSECURE)" = 1 ] && d2=y
    yesno "Web admin dung chung chi tu ky (bo kiem tra HTTPS)?" "$d2" && pins=1 ;; esac
  check_portal "$purl" "$pkey" "$pins" || yesno "Van luu?" n || return 0
  setenv "$envf" MONITOR_SERVER "$purl"; setenv "$envf" MONITOR_TOKEN "$pkey"; setenv "$envf" MONITOR_INSECURE "$pins"
}

# ---------- 2. agent ghi thang InfluxDB ----------
setup_influx() {
  echo; echo "${B}Influx Agent${N}: doc vCenter / Proxmox roi ghi thang InfluxDB (vsphere_* / proxmox_*), khong can web admin."
  local mode; mode="$(choose_mode influx)" || return
  set_mode influx "$mode"
  local cfg envf; cfg="$(influx_cfg)"; envf="$(influx_env)"
  if [ "$mode" = service ]; then install_code || { set_mode influx ""; return; }
  else
    (cd "$HERE" && dc -f "$INFLUX_COMPOSE" build) || { err "Khong build duoc image"; set_mode influx ""; return; }
  fi
  local ver url org bucket db user name ins=0 tok
  ask ver "Phien ban InfluxDB (2 = 2.x/3.x token, 1 = 1.x database)" "2"
  ask url "URL InfluxDB (vd http://10.0.0.5:8086)" ""
  [ -n "$url" ] || { err "Thieu URL"; return; }
  url="${url%/}"
  org=""; bucket=""; db=""; user=""
  if [ "$ver" = 1 ]; then
    ask db "Database" "vm_monitor"; ask user "Username (bo trong neu khong bat auth)" ""
    if [ -n "$user" ]; then ask_secret tok "Mat khau InfluxDB" || return; setenv "$envf" INFLUX_PASSWORD "$tok"; fi
    delenv "$envf" INFLUX_TOKEN
  else
    ask org "Organization" ""; ask bucket "Bucket" "vm-monitor"
    if [ -n "$(getenv "$envf" INFLUX_TOKEN)" ]; then ask_secret tok "Token ghi bucket (Enter = giu token cu)" 1 || return; else ask_secret tok "Token ghi bucket" || return; fi
    [ -n "$tok" ] && setenv "$envf" INFLUX_TOKEN "$tok"
    delenv "$envf" INFLUX_PASSWORD
  fi
  case "$url" in https:*) yesno "InfluxDB dung chung chi tu ky (bo kiem tra HTTPS)?" n && ins=1 ;; esac
  ask name "Ten agent (tag agent trong vm_agent)" "$(hostname)"
  ask_limits influx "$mode"
  influx_portal "$envf"
  [ -n "$(getenv "$envf" TZ)" ] || setenv "$envf" TZ "Asia/Ho_Chi_Minh"
  pyrun "$(dirname "$cfg")" init "$cfg" "$name" "$url" "$ver" "$org" "$bucket" "$db" "$user" "$ins" <<<"$JSON_TOOL" || return
  fix_perms
  ok "Da luu $cfg"
  influx_test || { yesno "Ghi thu loi - van tiep tuc?" n || return; }
  if [ "$(pyrun "$(dirname "$cfg")" count "$cfg" <<<"$JSON_TOOL")" = 0 ]; then
    if [ -n "$(getenv "$envf" MONITOR_SERVER)" ]; then
      echo "vCenter / Proxmox co the khai bao tren web admin (Chay boi collector = API key nay) hoac them tren may agent."
      if yesno "Them vCenter / Proxmox tren may agent ngay bay gio?" n; then
        add_conn norestart || true
        while yesno "Them ket noi khac?" n; do add_conn norestart || true; done
      fi
    else
      echo "Them vCenter / Proxmox dau tien:"
      add_conn norestart || true
      while yesno "Them ket noi khac?" n; do add_conn norestart || true; done
    fi
  fi
  influx_start
}
influx_test() {
  echo "Ghi thu 1 diem vmportal_test vao InfluxDB..."
  if [ "$(mode_of influx)" = docker ]; then
    (cd "$HERE" && dc -f "$INFLUX_COMPOSE" run --rm -T influx-agent --test)
  else
    (set -a; . "$(influx_env)"; set +a; runuser -u vmagent -- "$OPT/venv/bin/python" "$OPT/influx_agent.py" --config "$(influx_cfg)" --test)
  fi
}
influx_start() {
  if [ "$(pyrun "$(dirname "$(influx_cfg)")" count "$(influx_cfg)" <<<"$JSON_TOOL")" = 0 ]; then
    if [ -z "$(getenv "$(influx_env)" MONITOR_SERVER)" ]; then
      warn "Chua co vCenter / Proxmox nao - them bang muc 3 (hoac ket noi web admin o muc 2) roi agent se chay"; return
    fi
    echo "Chua co vCenter / Proxmox tren may agent - agent se nhan cac vCenter / Proxmox giao tren web admin."
  fi
  stamp_dir "$(influx_env)" "$(mode_of influx)"
  if [ "$(mode_of influx)" = docker ]; then
    install -d -o 10001 -m 755 "$HERE/data"; old_container docker vm-monitor-influx-agent
    (cd "$HERE" && dc -f "$INFLUX_COMPOSE" up -d --force-recreate) || { err "docker compose loi"; return; }
  else
    write_unit "$SVC_INFLUX" "VM Monitor Influx Agent (vCenter / Proxmox -> InfluxDB)" "$(influx_env)" \
      "$OPT/influx_agent.py --config $(influx_cfg)" influx-agent.log influx
    systemctl enable "$SVC_INFLUX" >/dev/null 2>&1; systemctl restart "$SVC_INFLUX"
  fi
  install_updater
  ok "Influx Agent dang chay ($(mode_of influx))"
  sleep 5; show_logs influx 12
}
fix_perms() {
  local cfg envf; cfg="$(influx_cfg)"; envf="$(influx_env)"
  if [ "$(mode_of influx)" = docker ]; then chmod 644 "$cfg"; else chown root:vmagent "$cfg"; chmod 640 "$cfg"; fi
  [ -f "$envf" ] && chmod 600 "$envf"
}

# ---------- 3. them / xoa vCenter, Proxmox cho Influx Agent ----------
need_influx() { [ -n "$(mode_of influx)" ] || { warn "Chua cai Influx Agent - chon muc 2 truoc"; return 1; }; }
add_conn() {
  need_influx || return 1
  local t typ host port user site pw key def_port def_user
  ask t "Loai: 1 = VMware vCenter, 2 = Proxmox VE" "1"
  if [ "$t" = 2 ]; then typ=proxmox; def_port=8006; def_user='monitor@pve!portal'
    echo "  Proxmox: Datacenter -> Permissions -> API Tokens -> Add (bo tick Privilege Separation), gan role PVEAuditor o path /."
  else typ=vmware; def_port=443; def_user='monitor@vsphere.local'; fi
  ask host "Dia chi (IP / ten mien)" ""; [ -n "$host" ] || { err "Thieu dia chi"; return 1; }
  ask port "Cong" "$def_port"
  [[ "$port" =~ ^[0-9]+$ ]] || { err "Cong khong hop le"; return 1; }
  ask user "Tai khoan$( [ $typ = proxmox ] && echo ' (user@realm!tokenid)')" "$def_user"
  while :; do
    ask site "Ten site (chu, so, - . _; dung lam tag site)" ""
    [[ "$site" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && break
    warn "Ten site chi gom chu khong dau, so, - . _"
  done
  ask_secret pw "$( [ $typ = proxmox ] && echo 'Secret cua API token' || echo 'Mat khau vCenter')" || return 1
  local cfg; cfg="$(influx_cfg)"
  key="$(pyrun "$(dirname "$cfg")" add "$cfg" "$typ" "$host" "$port" "$user" "$site" <<<"$JSON_TOOL")" || return 1
  setenv "$(influx_env)" "$key" "$pw"
  fix_perms
  ok "Da them $typ $host (site $site); mat khau luu o $(influx_env) ($key)"
  [ "${1:-}" = norestart ] || influx_start
}
list_conn() { need_influx || return 1; local cfg; cfg="$(influx_cfg)"; echo "${B}Ket noi cua Influx Agent${N} ($cfg):"; pyrun "$(dirname "$cfg")" list "$cfg" <<<"$JSON_TOOL"; }
remove_conn() {
  list_conn || return
  local i key cfg; cfg="$(influx_cfg)"
  ask i "So thu tu can xoa (Enter = huy)" ""; [ -n "$i" ] || return
  key="$(pyrun "$(dirname "$cfg")" remove "$cfg" "$i" <<<"$JSON_TOOL")"
  [ -n "$key" ] || { err "Khong co muc $i"; return; }
  [ "$key" = KEEP ] || delenv "$(influx_env)" "$key"
  ok "Da xoa"; influx_start
}

# ---------- chon Docker / service ----------
choose_mode() {  # in ra docker | service
  local cur; cur="$(mode_of "$1")"
  if [ -n "$cur" ]; then echo "  Dang cai kieu: $cur - chay lai de cap nhat cau hinh." >&2; echo "$cur"; return; fi
  if have_docker; then
    local m; read -rp "Chay bang: 1 = Docker, 2 = service systemd [1]: " m >&2 || [ -n "$m" ] || eof
    [ "${m:-1}" = 2 ] && echo service || echo docker
  else
    echo "  Khong thay Docker (docker compose / docker-compose) - cai dang service systemd." >&2; echo service
  fi
}

# ---------- moi vCenter / Proxmox 1 container (agent web chay Docker) ----------
# Lay danh sach vCenter web admin giao cho API key nay, sinh docker-compose.split.yml: moi vCenter 1 service
# (gioi han RAM / CPU rieng: VC_<TEN>_MEM / VC_<TEN>_CPUS trong .env), container chinh bo qua cac vCenter da tach
# (vCenter them moi tren web van do container chinh doc cho den khi tach lai). Gop lai: sudo ./setup.sh --unsplit
# compose up agent web (kem cac container rieng). Trung ten voi container cu ma compose khong nhan la cua minh
# (tung chay docker compose up bang tay / project ten khac): go container cu do roi chay lai 1 lan. Cau hinh nam trong .env, khong mat.
UP_ERR=""
portal_up() {
  local out rc n wd names tk
  out="$(cd "$HERE" && dc up -d --remove-orphans 2>&1)"; rc=$?; printf '%s\n' "$out"
  [ "$rc" = 0 ] && return 0
  names="$(printf '%s\n' "$out" | grep -oE '/vm-monitor-agent[a-z0-9-]*"? is already in use' | grep -oE 'vm-monitor-agent[a-z0-9-]*' | sort -u)"
  UP_ERR="$(printf '%s\n' "$out" | grep -iE 'error|conflict' | grep -v 'Encountered errors' | tail -1 | cut -c1-160)"
  if [ -z "$names" ]; then
    # docker-compose v1 + Docker moi: tao lai container thi dung + doi ten cai cu roi loi ('ContainerConfig') -> agent chet han.
    # Go container cua agent nay (tim theo nhan project) roi tao moi; cau hinh o .env, log o ./data nen khong mat.
    printf '%s\n' "$out" | grep -q ContainerConfig || [ "$(docker inspect -f '{{.State.Running}}' vm-monitor-agent 2>/dev/null)" != true ] || return 1
    warn "docker compose khong tao lai duoc container - go container cu roi tao moi"
    drop_containers vm-monitor-agent
  fi
  for n in $names; do
    wd="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$n" 2>/dev/null)"
    if [ -n "$wd" ] && [ "$wd" != "$HERE" ] && [ -f "$wd/.env" ]; then
      tk="$(getenv "$wd/.env" MONITOR_TOKEN)"
      [ -z "$tk" ] || [ "$tk" = "$(getenv "$HERE/.env" MONITOR_TOKEN)" ] || { UP_ERR="$n la agent khac (API key khac) o $wd - khong tu go"; return 1; }
    fi
    warn "Go container cu $n (${wd:-cai tay}) - trung ten, compose khong quan ly"
    docker rm -f "$n" >/dev/null 2>&1 || true
  done
  out="$(cd "$HERE" && dc up -d --remove-orphans 2>&1)"; rc=$?; printf '%s\n' "$out"
  [ "$rc" = 0 ] && { UP_ERR=""; return 0; }
  UP_ERR="$(printf '%s\n' "$out" | grep -iE 'error|conflict' | grep -v 'Encountered errors' | tail -1 | cut -c1-160)"; return 1
}
split_on() {
  [ "$(mode_of portal)" = docker ] || { err "Chi tach duoc khi agent gui web admin chay bang Docker"; return 1; }
  docker image inspect "$IMAGE" >/dev/null 2>&1 || (cd "$HERE" && dc build) || { err "Khong build duoc image"; return 1; }
  local list line id host typ slug envk oldk v i n=0 skip="" seen=" "
  local e; e="$(mktemp)"
  list="$(cd "$HERE" && dc run --rm -T --no-deps agent --list-vcenters 2>"$e")" || { err "Khong lay duoc danh sach vCenter tu web admin: $(tail -3 "$e")"; rm -f "$e"; return 1; }
  rm -f "$e"
  [ -n "$list" ] || { err "Web admin chua giao vCenter / Proxmox nao cho key nay"; return 1; }
  {
    echo "# SINH TU DONG boi: sudo ./setup.sh --split  (gop lai: sudo ./setup.sh --unsplit) - dung sua tay"
    echo "# Moi vCenter / Proxmox 1 container. Gioi han rieng: VC_<TEN>_MEM / VC_<TEN>_CPUS trong .env (web admin: chip RAM -> Ap dung)"
    echo "services:"
    while IFS=$'\t' read -r id host typ slug; do
      [[ "$id" =~ ^[A-Za-z0-9._:-]{1,80}$ ]] && [[ "$slug" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || continue
      [[ "$slug" =~ ^(next|influx|web|portal|collector)$ ]] && slug="vc-$slug"
      v="$slug"; i=2; while [[ "$seen" == *" $slug "* ]]; do slug="${v:0:37}-$i"; i=$((i + 1)); done  # trung ten: pool16-2
      seen="$seen$slug "; n=$((n + 1)); skip="${skip:+$skip,}$id"
      envk="VC_$(echo "${slug#vc-}" | tr 'a-z-' 'A-Z_')"
      # ban <= 1.5.8 dat ten vc-<id>: giu gioi han RAM / CPU da dat cho vCenter nay
      oldk="$(echo "$id" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//' | cut -c1-37)"; oldk="VC_$(echo "${oldk#vc-}" | tr 'a-z-' 'A-Z_')"
      if [ "$oldk" != "$envk" ] && [ -f "$HERE/.env" ]; then
        for v in MEM CPUS; do
          grep -q "^${envk}_$v=" "$HERE/.env" || ! grep -q "^${oldk}_$v=" "$HERE/.env" \
            || setenv "$HERE/.env" "${envk}_$v" "$(sed -n "s/^${oldk}_$v=//p" "$HERE/.env" | tail -1)"
        done
      fi
      install -d -o 10001 -m 755 "$HERE/data/$slug"
      cat <<EOF
  $slug:   # $typ $host
    image: $IMAGE
    container_name: vm-monitor-agent-$slug
    restart: unless-stopped
    cpus: \${${envk}_CPUS:-1.0}
    mem_limit: \${${envk}_MEM:-512m}
    pids_limit: 200
    stop_grace_period: 30s
    env_file: .env
    environment:
      VMMON_ONLY: "$id"
      VMMON_INSTANCE: "$slug"
    volumes:
      - /var/lib/vm-monitor-agent-update:/app/update:ro
      - ./data/$slug:/app/data
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
EOF
    done <<<"$list"
    echo "  agent:"
    echo "    environment:"
    echo "      VMMON_SKIP: \"$skip\""
  } > "$SPLIT_COMPOSE.tmp"
  [ "$n" -gt 0 ] || { rm -f "$SPLIT_COMPOSE.tmp"; err "Khong co vCenter hop le de tach"; return 1; }
  mv -f "$SPLIT_COMPOSE.tmp" "$SPLIT_COMPOSE"
  portal_up || { err "docker compose loi - gop lai: $UP_ERR"; rm -f "$SPLIT_COMPOSE"; portal_up; return 1; }
  ok "Da tach $n vCenter / Proxmox, moi cai 1 container (vm-monitor-agent-<ten vCenter / Proxmox>). vCenter them sau tren web: container chinh doc, chay lai --split de tach."
}
split_off() {
  [ -f "$SPLIT_COMPOSE" ] || { ok "Chua tach - agent dang chay 1 container"; return 0; }
  rm -f "$SPLIT_COMPOSE"
  portal_up || { err "docker compose loi: $UP_ERR"; return 1; }
  ok "Da gop lai: 1 container vm-monitor-agent doc tat ca vCenter / Proxmox"
}

# ---------- trang thai, log, go ----------
state_of() {
  case "$(mode_of "$1")" in
    docker) local n; [ "$1" = portal ] && n=vm-monitor-agent || n=vm-monitor-influx-agent
            echo "docker: $(docker inspect -f '{{.State.Status}}' "$n" 2>/dev/null || echo 'chua chay')" ;;
    service) local s; [ "$1" = portal ] && s=$SVC_PORTAL || s=$SVC_INFLUX; echo "service $s: $(systemctl is-active "$s" 2>/dev/null)" ;;
    *) echo "chua cai" ;;
  esac
}
show_logs() {  # show_logs portal|influx [dong]
  local n="${2:-40}"
  case "$(mode_of "$1")" in
    docker) docker logs --tail "$n" "$( [ "$1" = portal ] && echo vm-monitor-agent || echo vm-monitor-influx-agent )" 2>&1 ;;
    service) journalctl -u "$( [ "$1" = portal ] && echo $SVC_PORTAL || echo $SVC_INFLUX )" -n "$n" --no-pager -o cat 2>/dev/null ;;
    *) echo "($1: chua cai)" ;;
  esac
}
restart_agent() {
  case "$(mode_of "$1")" in
    docker) if [ "$1" = portal ]; then old_container docker; (cd "$HERE" && dc up -d --force-recreate); else influx_start; fi ;;
    service) systemctl restart "$( [ "$1" = portal ] && echo $SVC_PORTAL || echo $SVC_INFLUX )" ;;
  esac
}
pick_kind() { local k; ask k "Agent nao: 1 = gui web admin, 2 = Influx Agent" "${1:-1}"; [ "$k" = 2 ] && echo influx || echo portal; }
# ---------- quan ly tu web (1.5.6+, bo cap nhat goi voi AUTO=1) ----------
env_path() {  # env_path portal|influx docker|service
  if [ "$1" = portal ]; then [ "$2" = docker ] && echo "$HERE/.env" || echo "$ETC/portal.env"
  else [ "$2" = docker ] && echo "$HERE/.env.influx" || echo "$ETC/influx.env"; fi
}
json_path() { [ "$1" = docker ] && echo "$HERE/influx-agent.json" || echo "$ETC/influx-agent.json"; }
uninstall_kind() {  # uninstall_kind portal|influx [1 = xoa ca cau hinh]
  local k=$1 purge="${2:-0}" m s; m="$(mode_of "$k")"
  [ -n "$m" ] || return 0
  if [ "$m" = docker ]; then
    if [ "$k" = portal ]; then (cd "$HERE" && dc down --remove-orphans); [ "$purge" = 1 ] && rm -f "$SPLIT_COMPOSE"
    else (cd "$HERE" && dc -f "$INFLUX_COMPOSE" down); fi
  else
    [ "$k" = portal ] && s=$SVC_PORTAL || s=$SVC_INFLUX
    systemctl disable --now "$s" 2>/dev/null; rm -f "/etc/systemd/system/$s.service"; systemctl daemon-reload
  fi
  if [ "$purge" = 1 ]; then
    if [ "$k" = portal ]; then rm -f "$ETC/portal.env" "$HERE/.env"; else rm -f "$ETC/influx.env" "$ETC/influx-agent.json" "$HERE/.env.influx" "$HERE/influx-agent.json"; fi
    rm -f "$ETC/limits-$k"
  fi
  set_mode "$k" ""
}
uninstall_auto() {  # --uninstall portal|influx|all [--purge]
  local k kinds="$1" purge=0; [ "${2:-}" = --purge ] && purge=1
  [ "$kinds" = all ] && kinds="portal influx"
  for k in $kinds; do [ -n "$(mode_of "$k")" ] && { uninstall_kind "$k" "$purge"; ok "Da go agent $k"; }; done
  if [ -z "$(mode_of portal)$(mode_of influx)" ]; then
    remove_updater
    [ "$purge" = 1 ] && rm -rf "$OPT" "$VAR" "$ETC/agent-id"
  fi
  return 0
}
ready_wait() {  # ready_wait docker <container> | service <unit> <tu-luc>: doi agent bao VMMON_READY (toi da 180 giay)
  local i
  for i in $(seq 1 60); do
    if [ "$1" = docker ]; then docker logs "$2" 2>&1 | grep -q VMMON_READY && return 0
    else journalctl -u "$2" --since "$3" -o cat --no-pager 2>/dev/null | grep -q VMMON_READY && return 0; fi
    sleep 3
  done
  return 1
}
start_kind() {  # start_kind portal|influx docker|service : chay agent theo cau hinh da co o cho cua kieu do
  local k=$1 m=$2 envf; envf="$(env_path "$k" "$m")"
  stamp_dir "$envf" "$m"
  if [ "$m" = service ]; then install_code || return 1; fi
  if [ "$k" = portal ]; then
    if [ "$m" = docker ]; then install -d -o 10001 -m 755 "$HERE/data"; (cd "$HERE" && dc up -d --build agent) || return 1
    else
      chgrp vmagent "$envf" 2>/dev/null; chmod 640 "$envf"
      write_unit "$SVC_PORTAL" "VM Monitor collector (gui ve web admin)" "$envf" "$OPT/vcenter_collector.py" collector.log portal
      systemctl enable "$SVC_PORTAL" >/dev/null 2>&1; systemctl restart "$SVC_PORTAL" || return 1
    fi
  else
    if [ "$m" = docker ]; then install -d -o 10001 -m 755 "$HERE/data"; chmod 644 "$(json_path docker)"; chmod 600 "$envf"
      (cd "$HERE" && dc -f "$INFLUX_COMPOSE" up -d --build --force-recreate) || return 1
    else
      chown root:vmagent "$(json_path service)" "$envf"; chmod 640 "$(json_path service)" "$envf"
      write_unit "$SVC_INFLUX" "VM Monitor Influx Agent (vCenter / Proxmox -> InfluxDB)" "$envf" "$OPT/influx_agent.py --config $(json_path service)" influx-agent.log influx
      systemctl enable "$SVC_INFLUX" >/dev/null 2>&1; systemctl restart "$SVC_INFLUX" || return 1
    fi
  fi
}
switch_kind() {  # --switch portal|influx docker|service : doi kieu cai, giu cau hinh; chay kieu moi truoc, san sang roi moi dung kieu cu
  local k=$1 to=$2 from t0 svc cn; from="$(mode_of "$k")"
  [ -n "$from" ] || { err "Agent $k chua cai"; return 1; }
  [ "$from" = "$to" ] && { ok "Agent $k da chay kieu $to"; return 0; }
  [ "$to" = docker ] && ! have_docker && { err "May chua co Docker (docker compose) - khong doi sang Docker duoc"; return 1; }
  [ "$k" = portal ] && { svc=$SVC_PORTAL; cn=vm-monitor-agent; } || { svc=$SVC_INFLUX; cn=vm-monitor-influx-agent; }
  local src dst; src="$(env_path "$k" "$from")"; dst="$(env_path "$k" "$to")"
  [ -f "$src" ] || { err "Khong thay cau hinh $src"; return 1; }
  install -d -m 750 "$ETC"; cp -f "$src" "$dst"; chmod 600 "$dst"
  [ "$k" = influx ] && cp -f "$(json_path "$from")" "$(json_path "$to")"
  if [ "$k" = portal ] && [ "$to" = docker ]; then  # gioi han container lay theo gioi han service dang dung
    local lim; lim="$(limits_get portal)"; setenv "$dst" AGENT_CPUS "${lim% *}"; setenv "$dst" AGENT_MEM "${lim#* }"
  fi
  t0="$(date '+%F %T')"
  echo "Chay agent $k kieu $to (song song kieu $from cu)..."
  if ! start_kind "$k" "$to"; then
    err "Khong chay duoc agent $k kieu $to - giu nguyen kieu $from"
    if [ "$to" = docker ]; then [ "$k" = portal ] && (cd "$HERE" && dc down) || (cd "$HERE" && dc -f "$INFLUX_COMPOSE" down); else systemctl disable --now "$svc" 2>/dev/null; rm -f "/etc/systemd/system/$svc.service"; systemctl daemon-reload; fi
    [ "$dst" != "$src" ] && rm -f "$dst"; return 1
  fi
  if [ "$to" = docker ]; then ready_wait docker "$cn"; else ready_wait service "$svc" "$t0"; fi || warn "Agent $k kieu $to chua bao san sang sau 180 giay - van dung kieu cu"
  echo "Dung agent $k kieu $from..."
  if [ "$from" = docker ]; then
    if [ "$k" = portal ]; then (cd "$HERE" && dc down --remove-orphans); rm -f "$SPLIT_COMPOSE"; else (cd "$HERE" && dc -f "$INFLUX_COMPOSE" down); fi
  else systemctl disable --now "$svc" 2>/dev/null; rm -f "/etc/systemd/system/$svc.service"; systemctl daemon-reload; fi
  [ "$src" != "$dst" ] && rm -f "$src"
  [ "$k" = influx ] && [ "$(json_path "$from")" != "$(json_path "$to")" ] && rm -f "$(json_path "$from")"
  set_mode "$k" "$to"
  install_updater
  ok "Da doi agent $k sang kieu $to (khong mat du lieu: kieu moi chay truoc, san sang roi moi dung kieu cu)"
}
EXPORT_PY='
import json, os, re, sys
out = sys.argv[1]
b = {"v": 1, "kinds": {}}
def env(p):
    d = {}
    if not os.path.exists(p): return d
    for ln in open(p, encoding="utf-8"):
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", ln.rstrip(chr(13) + chr(10)))
        if not m: continue
        k, v = m.groups()
        if len(v) >= 2 and v[0] == v[-1] == chr(39): v = v[1:-1]
        if k not in ("AGENT_DIR", "AGENT_INSTALL", "VMMON_AGENT_ID", "VMMON_HOST"): d[k] = v
    return d
for it in sys.argv[2:]:
    kind, mode, envf, jsonf, lim, split = it.split("|")
    o = {"mode": mode, "env": env(envf), "limits": lim, "split": split == "1"}
    if jsonf and os.path.exists(jsonf): o["json"] = json.load(open(jsonf, encoding="utf-8"))
    b["kinds"][kind] = o
with open(out, "w", encoding="utf-8") as f: json.dump(b, f)
'
export_bundle() {  # --export: cau hinh cac agent tren may nay -> bundle.json trong thu muc du lieu cua agent (agent gui len web roi xoa)
  local items=() k m sp tmp="$HERE/data/.bundle.tmp"
  install -d -o 10001 -m 755 "$HERE/data"
  for k in portal influx; do
    m="$(mode_of "$k")"; [ -n "$m" ] || continue
    sp=0; [ "$k" = portal ] && [ -f "$SPLIT_COMPOSE" ] && sp=1
    items+=("$k|$m|$(env_path "$k" "$m")|$( [ "$k" = influx ] && json_path "$m")|$(limits_get "$k")|$sp")
  done
  [ "${#items[@]}" -gt 0 ] || { err "Chua cai agent nao"; return 1; }
  pyrun "$HERE" "$tmp" "${items[@]}" <<<"$EXPORT_PY" || { err "Khong xuat duoc cau hinh"; return 1; }
  chmod 600 "$tmp"
  if [ "$(mode_of portal)" = docker ] || [ "$(mode_of influx)" = docker ]; then cp -f "$tmp" "$HERE/data/bundle.json"; chown 10001 "$HERE/data/bundle.json"; chmod 600 "$HERE/data/bundle.json"; fi
  if [ "$(mode_of portal)" = service ] || [ "$(mode_of influx)" = service ]; then install -d -o vmagent -g vmagent -m 750 "$VAR"; cp -f "$tmp" "$VAR/bundle.json"; chown vmagent "$VAR/bundle.json"; chmod 600 "$VAR/bundle.json"; fi
  rm -f "$tmp"
  ok "Da xuat cau hinh ${#items[@]} agent - agent dang gui len web admin"
}
JOIN_PY='
import json, os, sys
src, want, here, etc = sys.argv[1:5]
docker_ok = sys.argv[5] == "1"
b = json.load(open(src, encoding="utf-8"))
b = b.get("bundle", b)
def wenv(p, d):
    with open(p, "w", encoding="utf-8") as f:
        for k, v in d.items():
            v = str(v).replace(chr(10), " ")
            f.write((f"{k}={v}" if chr(39) in v else f"{k}={chr(39)}{v}{chr(39)}") + chr(10))
    os.chmod(p, 0o600)
os.makedirs(etc, exist_ok=True)
for kind in ("portal", "influx"):
    o = (b.get("kinds") or {}).get(kind)
    if not o: continue
    mode = want or o.get("mode") or "docker"
    if mode == "docker" and not docker_ok: mode = "service"
    if kind == "portal": envf = here + "/.env" if mode == "docker" else etc + "/portal.env"
    else: envf = here + "/.env.influx" if mode == "docker" else etc + "/influx.env"
    env = dict(o.get("env") or {})
    lim = str(o.get("limits") or "1 512m").split()
    if len(lim) == 2:
        open(etc + "/limits-" + kind, "w").write(" ".join(lim) + chr(10))
        if mode == "docker":
            p = "AGENT" if kind == "portal" else "INFLUX_AGENT"
            env.setdefault(p + "_CPUS", lim[0]); env.setdefault(p + "_MEM", lim[1])
    wenv(envf, env)
    if kind == "influx":
        jp = here + "/influx-agent.json" if mode == "docker" else etc + "/influx-agent.json"
        with open(jp, "w", encoding="utf-8") as f: json.dump(o.get("json") or {"vcenters": []}, f, ensure_ascii=False, indent=2)
    print(kind, mode, "1" if o.get("split") else "0")
'
join_bundle() {  # --join <url web /api/v1/collector/join/...> [--insecure] [--mode docker|service]: cai agent theo cau hinh may cu
  local url=$1 insecure=0 want="" tmp k m sp rc=0 dk=0
  shift; while [ $# -gt 0 ]; do case "$1" in --insecure) insecure=1 ;; --mode) want="${2:-}"; shift ;; esac; shift; done
  [ -z "$want" ] || [ "$want" = docker ] || [ "$want" = service ] || { err "--mode docker | service"; return 1; }
  [ -z "$(mode_of portal)$(mode_of influx)" ] || { err "May nay da cai agent ($(mode_of portal) $(mode_of influx)) - go truoc: sudo ./setup.sh (muc 8)"; return 1; }
  command -v curl >/dev/null 2>&1 || { err "Can curl"; return 1; }
  have_docker && dk=1
  [ "$want" = docker ] && [ "$dk" = 0 ] && { err "May chua co Docker (docker compose)"; return 1; }
  install -d -m 750 "$ETC"; install -d -o 10001 -m 755 "$HERE/data"
  tmp="$HERE/data/.join.tmp"; : > "$tmp"; chmod 600 "$tmp"
  local ko=(); [ "$insecure" = 1 ] && ko=(-k)
  curl -fsS "${ko[@]}" -m 30 -o "$tmp" "$url" || { err "Khong lay duoc cau hinh tu web admin ($url) - lenh het han hoac da dung?"; rm -f "$tmp"; return 1; }
  if ! command -v python3 >/dev/null 2>&1 && [ "$dk" = 1 ] && ! docker image inspect "$IMAGE" >/dev/null 2>&1; then (cd "$HERE" && dc build) || true; fi
  local plan; plan="$(pyrun "$HERE:$ETC" "$tmp" "$want" "$HERE" "$ETC" "$dk" <<<"$JOIN_PY")" || { err "Cau hinh tu web admin khong hop le"; rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  [ -n "$plan" ] || { err "Cau hinh tu web admin khong co agent nao"; return 1; }
  while read -r k m sp; do
    [ -n "$k" ] || continue
    echo; echo "${B}Cai agent $k ($m)${N}"
    set_mode "$k" "$m"
    if start_kind "$k" "$m"; then ok "Agent $k dang chay ($m)"
      [ "$k" = portal ] && [ "$m" = docker ] && [ "$sp" = 1 ] && { split_on || warn "Chua tach duoc container theo vCenter - bam Tach tren web sau"; }
    else err "Khong chay duoc agent $k"; set_mode "$k" ""; rc=1; fi
  done <<<"$plan"
  install_updater
  [ "$rc" = 0 ] && ok "Xong - web admin se tu go agent o may cu khi may nay da gui du lieu"
  return $rc
}

uninstall() {
  local k; k="$(pick_kind)"
  [ -n "$(mode_of "$k")" ] || { warn "$k chua cai"; return; }
  yesno "Go agent $k ($(mode_of "$k"))?" n || return
  local pg=0; yesno "Xoa luon cau hinh + mat khau da luu cua agent nay?" n && pg=1
  uninstall_kind "$k" "$pg"
  [ -z "$(mode_of portal)$(mode_of influx)" ] && remove_updater
  if [ -z "$(mode_of portal)$(mode_of influx)" ] && [ -d "$OPT" ] && yesno "Khong con agent dang service nao - xoa $OPT va $VAR?" n; then
    rm -rf "$OPT" "$VAR"
  fi
  ok "Da go $k"
}

# ---------- khong hoi: sudo ./setup.sh --upgrade ----------
case "${1:-}" in
  --split) split_on; exit $? ;;
  --unsplit) split_off; exit $? ;;
  --uninstall) [[ "${2:-}" =~ ^(portal|influx|all)$ ]] || { err "--uninstall portal|influx|all [--purge]"; exit 1; }; AUTO=1 uninstall_auto "$2" "${3:-}"; exit $? ;;
  --switch) [[ "${2:-}" =~ ^(portal|influx)$ ]] && [[ "${3:-}" =~ ^(docker|service)$ ]] || { err "--switch portal|influx docker|service"; exit 1; }
            AUTO=1 switch_kind "$2" "$3"; exit $? ;;
  --export) export_bundle; exit $? ;;
  --join) [ -n "${2:-}" ] || { err "--join <dia chi web admin>/api/v1/collector/join/<ma> [--insecure] [--mode docker|service]"; exit 1; }
          shift; AUTO=1 join_bundle "$@"; exit $? ;;
esac
if [ "${1:-}" = --upgrade ]; then
  [ -n "$(mode_of portal)$(mode_of influx)" ] || { err "Chua cai agent nao"; exit 1; }
  upgrade_all; exit $?
fi

# ---------- menu ----------
while :; do
  echo
  echo "${B}${C}══════════ VM Monitor Agent ══════════${N}"
  echo "  Gui ve web admin : $(state_of portal)"
  echo "  Influx Agent     : $(state_of influx)"
  echo "${C}──────────────────────────────────────${N}"
  echo "  1) Cai / cap nhat agent GUI VE WEB ADMIN (portal)"
  echo "  2) Cai / cap nhat agent GHI THANG INFLUXDB (khong can web admin)"
  echo "  3) Influx Agent: them vCenter / Proxmox"
  echo "  4) Influx Agent: xem / xoa vCenter, Proxmox"
  echo "  5) Influx Agent: ghi thu InfluxDB"
  echo "  6) Xem log"
  echo "  7) Khoi dong lai agent"
  echo "  8) Go cai dat"
  echo "  9) Agent web (Docker): tach moi vCenter / Proxmox 1 container / gop lai"
  echo "  0) Thoat"
  read -rp "Chon: " c || exit 0
  case "$c" in
    1) setup_portal; pause ;;
    2) setup_influx; pause ;;
    3) add_conn; pause ;;
    4) remove_conn; pause ;;
    5) need_influx && influx_test; pause ;;
    6) k="$(pick_kind)"; show_logs "$k" 40; pause ;;
    7) k="$(pick_kind)"; restart_agent "$k" && ok "Da khoi dong lai"; pause ;;
    8) uninstall; pause ;;
    9) if [ -f "$SPLIT_COMPOSE" ]; then
         echo "Dang tach: $(grep -c '^  vc-' "$SPLIT_COMPOSE") container."
         if yesno "Tach lai theo danh sach vCenter moi nhat tren web?" y; then split_on; elif yesno "Gop lai 1 container?" n; then split_off; fi
       else yesno "Tach moi vCenter / Proxmox 1 container (gioi han RAM / CPU rieng)?" y && split_on; fi; pause ;;
    0|q|Q) exit 0 ;;
    *) warn "Chon 0-9" ;;
  esac
done
