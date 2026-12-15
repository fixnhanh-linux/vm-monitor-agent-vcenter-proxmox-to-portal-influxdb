#!/usr/bin/env bash
# Cap nhat VM Monitor Agent theo yeu cau tu web admin (bam "Cap nhat agent" o Cai dat -> vCenter -> Collector).
#
# setup.sh cai file nay vao /usr/local/sbin/vm-monitor-agent-update (root). vm-monitor-agent-update.path thay
# file yeu cau do agent ghi (agent chay quyen thap, chi ghi duoc file nay) thi chay script:
#   1. doc + kiem tra yeu cau "vX.Y.Z <id>" (chi nhan ten phien ban, khong nhan lenh)
#   2. tai ban phat hanh chinh thuc tu repo agent tren GitHub, kiem tra dung phien ban
#   3. cap nhat ma trong thu muc agent (git neu la ban clone, khong thi chep de), chay setup.sh --upgrade
#   4. agent khong chay lai duoc -> quay ve ban cu
# Hoac "move <id> <thu muc moi>" (agent 1.4.5+): chuyen thu muc agent (chi duoi /opt, /home, /srv; thu muc moi
#   phai chua co), chay setup.sh --upgrade tu thu muc moi; agent khong chay lai duoc -> chuyen ve thu muc cu.
# Hoac "res <id> web|influx <RAM>m <CPU>" (agent 1.4.8+): doi gioi han RAM / CPU cua container bang docker update
#   NGAY TREN CONTAINER DANG CHAY (khong khoi dong lai, agent van lay / day so lieu), roi ghi vao .env de giu khi cap nhat.
# Hoac "res <id> <ten> <RAM>m <CPU>" (1.5.3+): nhu tren cho 1 container rieng cua 1 vCenter (vm-monitor-agent-<ten>, vd pool16 / vc-<id> ban cu).
# Hoac "split <id> on|off" (1.5.3+): setup.sh --split / --unsplit (moi vCenter / Proxmox 1 container, hoac gop lai).
# Quan ly tu web (1.5.6+): "ctl <id> restart|stop|start <container / service>", "logs <id> <container / service> <so dong>",
#   "uninstall <id> portal|influx|all keep|purge", "switch <id> portal|influx docker|service", "export <id>" (xuat cau hinh
#   de cai sang may khac), "retire <id>" (may cu tu go khi collector da chuyen sang may moi).
# --inventory (timer 30 giay): danh sach container / service cua agent -> containers.json (agent gui len web).
# Ket qua: /var/lib/vm-monitor-agent-update/status.json (agent doc de bao ve web), log: update.log cung thu muc.
set -uo pipefail
umask 022

CONF=/etc/vm-monitor-agent/updater.conf
ST=/var/lib/vm-monitor-agent-update
REPO=fixnhanh-linux/vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
NAME=vm-monitor-agent-vcenter-proxmox-to-portal-influxdb
BASE="${VMMON_AGENT_BASE:-https://github.com/$REPO/releases/download}"
HERE="$(sed -n 's/^HERE=//p' "$CONF" 2>/dev/null | tail -1)"
REQS=(/var/lib/vm-monitor-agent/update-request)
[ -n "$HERE" ] && REQS+=("$HERE/data/update-request")

# ---------- danh sach container / service cua agent (timer 30 giay) ----------
jstr() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\000-\037')"; }
to_bytes() { awk -v s="$1" 'BEGIN { n = s + 0; u = s; sub(/^[0-9.]+/, "", u); m = 1
  if (u ~ /^KiB/) m = 1024; else if (u ~ /^MiB/) m = 1048576; else if (u ~ /^GiB/) m = 1073741824; else if (u ~ /^kB/) m = 1000; else if (u ~ /^MB/) m = 1000000; else if (u ~ /^GB/) m = 1000000000
  printf "%d", n * m }'; }
inventory() {
  local out=() n st status svc kind started mem lim cpu ncpu rs line pj s a ss
  declare -A MEMU=() CPUP=()
  if command -v docker >/dev/null 2>&1; then
    while IFS=$'\t' read -r n mem cpu; do [ -n "$n" ] && { MEMU[$n]="$(to_bytes "${mem%% /*}")"; c="${cpu%\%}"; [[ "$c" =~ ^[0-9]+(\.[0-9]+)?$ ]] || c=0; CPUP[$n]="$c"; }; done \
      < <(docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' 2>/dev/null)
    for pj in vm-monitor-agent vm-monitor-influx-agent; do
      while IFS=$'\t' read -r n st status svc; do
        [ -n "$n" ] || continue
        case "$n" in *-next) kind=next ;; vm-monitor-influx-agent) kind=influx ;; vm-monitor-agent) kind=portal ;; vm-monitor-agent-*) kind="${n#vm-monitor-agent-}" ;; *) kind="$svc" ;; esac
        read -r started lim ncpu rs <<<"$(docker inspect -f '{{.State.StartedAt}} {{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.RestartCount}}' "$n" 2>/dev/null)"
        out+=("{\"name\":$(jstr "$n"),\"type\":\"docker\",\"kind\":$(jstr "$kind"),\"state\":$(jstr "$st"),\"status\":$(jstr "$status"),\"started\":$(jstr "$started"),\"memUsed\":${MEMU[$n]:-0},\"memLimit\":${lim:-0},\"cpu\":${CPUP[$n]:-0},\"cpuLimit\":$(awk -v c="${ncpu:-0}" 'BEGIN{printf "%.2f", c/1e9}'),\"restarts\":${rs:-0}}")
      done < <(docker ps -a --filter "label=com.docker.compose.project=$pj" --format '{{.Names}}\t{{.State}}\t{{.Status}}\t{{.Label "com.docker.compose.service"}}' 2>/dev/null)
    done
  fi
  for s in vm-monitor-collector vm-monitor-influx-agent; do
    [ -f "/etc/systemd/system/$s.service" ] || continue
    a="$(systemctl show -p ActiveState --value "$s" 2>/dev/null)"; ss="$(systemctl show -p SubState --value "$s" 2>/dev/null)"
    started="$(systemctl show -p ActiveEnterTimestamp --value "$s" 2>/dev/null)"; mem="$(systemctl show -p MemoryCurrent --value "$s" 2>/dev/null)"
    lim="$(systemctl show -p MemoryMax --value "$s" 2>/dev/null)"; rs="$(systemctl show -p NRestarts --value "$s" 2>/dev/null)"
    [[ "$mem" =~ ^[0-9]+$ ]] || mem=0; [[ "$lim" =~ ^[0-9]+$ ]] || lim=0; [[ "$rs" =~ ^[0-9]+$ ]] || rs=0
    [ "$s" = vm-monitor-collector ] && kind=portal || kind=influx
    out+=("{\"name\":$(jstr "$s"),\"type\":\"service\",\"kind\":\"$kind\",\"state\":$(jstr "$a"),\"status\":$(jstr "$a ($ss)"),\"started\":$(jstr "$started"),\"memUsed\":$mem,\"memLimit\":$lim,\"cpu\":0,\"cpuLimit\":0,\"restarts\":$rs}")
  done
  local IFS=,
  printf '{"at":%s,"items":[%s]}\n' "$(date +%s)" "${out[*]}" > "$ST/containers.json.tmp"
  chmod 644 "$ST/containers.json.tmp"; mv -f "$ST/containers.json.tmp" "$ST/containers.json"
}
if [ "${1:-}" = --inventory ]; then
  mkdir -p "$ST"; chmod 755 "$ST"; inventory; exit 0
fi

mkdir -p "$ST"; chmod 755 "$ST"
LOG="$ST/update.log"
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt 1048576 ] && mv -f "$LOG" "$LOG.1"
exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T')"

TAG="" RID="" FROM=""
jesc() { local s="${1//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/ }"; s="${s//$'\r'/}"; s="${s//$'\t'/ }"; printf '%s' "$s"; }
status() {  # status state "message"
  printf '{"state":"%s","tag":"%s","id":"%s","from":"%s","message":"%s","at":%s}\n' \
    "$1" "$(jesc "$TAG")" "$(jesc "$RID")" "$(jesc "$FROM")" "$(jesc "${2:-}")" "$(date +%s)" > "$ST/status.json.tmp"
  chmod 644 "$ST/status.json.tmp"; mv -f "$ST/status.json.tmp" "$ST/status.json"
  echo "[$1] ${2:-}"
}

# ---------- 1. doc yeu cau ----------
LINE=""
for f in "${REQS[@]}"; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  if [ ! -L "$f" ] && [ -f "$f" ] && [ "$(stat -c %s "$f")" -le 600 ] && [ -z "$LINE" ]; then LINE="$(head -c 600 "$f")"; fi
  rm -f "$f"
done
[ -n "$LINE" ] || { echo "Khong co yeu cau hop le"; exit 0; }
MOVE="" RES="" SPLIT=""
read -r TAG RID A3 A4 A5 _ <<<"$LINE"

# ---------- quan ly tu web: container / service, go, doi kieu cai, xuat cau hinh, may cu tu go ----------
case "$TAG" in ctl|logs|uninstall|switch|export|retire)
  K="$TAG"; TAG=""
  [[ "$RID" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || { RID=""; status failed "Yeu cau khong hop le"; exit 1; }
  [ -n "$HERE" ] && [ -f "$HERE/setup.sh" ] || { status failed "Khong tim thay thu muc agent ($CONF)"; exit 1; }
  TAG="v$(sed -n 's/^AGENT_VERSION = "\(.*\)"/\1/p' "$HERE/collector/vcenter_collector.py" 2>/dev/null | head -1)"
  MP="$(cat /etc/vm-monitor-agent/mode-portal 2>/dev/null)"; MI="$(cat /etc/vm-monitor-agent/mode-influx 2>/dev/null)"
  target_type() {  # docker | service | "" (khong phai container / service cua agent nay)
    case "$1" in
      vm-monitor-collector) [ "$MP" = service ] && echo service ;;
      vm-monitor-influx-agent) if [ "$MI" = service ]; then echo service; elif [ "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$1" 2>/dev/null)" = vm-monitor-influx-agent ]; then echo docker; fi ;;
      vm-monitor-agent|vm-monitor-agent-*) [ "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$1" 2>/dev/null)" = vm-monitor-agent ] && echo docker ;;
    esac
  }
  sh_msg() { echo "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '✔|✘' | tail -1 | sed 's/^[^A-Za-z]*//'; }
  case "$K" in
    ctl)
      [[ "$A3" =~ ^(restart|stop|start)$ ]] || { status failed "Thao tac khong hop le"; exit 1; }
      if [ "$A3" = restart ] && [ "$A4" = all ]; then  # 1.6.13+: khoi dong lai moi container / service dang chay cua agent, agent bao ve web sau cung
        L=() LAST=() BAD=""
        if command -v docker >/dev/null 2>&1; then
          for pj in vm-monitor-agent vm-monitor-influx-agent; do
            while read -r n; do case "$n" in ""|*-next) ;; vm-monitor-agent|vm-monitor-influx-agent) LAST+=("d:$n") ;; *) L+=("d:$n") ;; esac
            done < <(docker ps --filter "label=com.docker.compose.project=$pj" --format '{{.Names}}' 2>/dev/null)
          done
        fi
        for s in vm-monitor-influx-agent vm-monitor-collector; do [ -f "/etc/systemd/system/$s.service" ] && systemctl is-active -q "$s" && LAST+=("s:$s"); done
        [ "${#L[@]}" -gt 0 ] || [ "${#LAST[@]}" -gt 0 ] || { status failed "Khong co container / service nao dang chay"; exit 1; }
        status running "Dang khoi dong lai $(( ${#L[@]} + ${#LAST[@]} )) container / service"
        for x in "${L[@]}" "${LAST[@]}"; do
          if [ "${x%%:*}" = d ]; then docker restart -t 30 "${x#*:}" >/dev/null 2>&1 || BAD="$BAD ${x#*:}"; else systemctl restart "${x#*:}" 2>/dev/null || BAD="$BAD ${x#*:}"; fi
        done
        inventory
        [ -z "$BAD" ] && { status ok "Da khoi dong lai $(( ${#L[@]} + ${#LAST[@]} )) container / service"; exit 0; }
        status failed "Khoi dong lai loi:$BAD"; exit 1
      fi
      TT="$(target_type "$A4")"; [ -n "$TT" ] || { status failed "$A4 khong phai container / service cua agent nay"; exit 1; }
      if [ "$A3" = stop ] && { [ "$A4" = vm-monitor-agent ] || [ "$A4" = vm-monitor-collector ] || { [ "$A4" = vm-monitor-influx-agent ] && [ -z "$MP" ]; }; }; then
        status failed "$A4 la agent bao trang thai ve web - dung thi web mat ket noi (khong bat lai tu web duoc). Dung Khoi dong lai, hoac Go agent"; exit 1
      fi
      status running "Dang $A3 $A4"
      if [ "$TT" = docker ]; then
        case "$A3" in restart) OUT="$(docker restart -t 30 "$A4" 2>&1)" ;; stop) OUT="$(docker stop -t 30 "$A4" 2>&1)" ;; start) OUT="$(docker start "$A4" 2>&1)" ;; esac
      else OUT="$(systemctl "$A3" "$A4" 2>&1)"; fi
      RC=$?; inventory
      [ "$RC" = 0 ] && { status ok "Da $([ "$A3" = restart ] && echo 'khoi dong lai' || { [ "$A3" = stop ] && echo dung || echo chay; }) $A4"; exit 0; }
      status failed "$A3 $A4 loi: $OUT"; exit 1 ;;
    logs)
      TT="$(target_type "$A3")"; [ -n "$TT" ] || { status failed "$A3 khong phai container / service cua agent nay"; exit 1; }
      N="${A4:-200}"; [[ "$N" =~ ^[0-9]{1,4}$ ]] && [ "$N" -le 1000 ] || N=200
      if [ "$TT" = docker ]; then TXT="$(docker logs --tail "$N" --timestamps "$A3" 2>&1)"; else TXT="$(journalctl -u "$A3" -n "$N" --no-pager -o short-iso 2>&1)"; fi
      TXT="$(printf '%s' "$TXT" | sed 's/\x1b\[[0-9;]*m//g' | tail -c 40000)"
      printf '{"id":%s,"target":%s,"at":%s,"text":"%s"}\n' "$(jstr "$RID")" "$(jstr "$A3")" "$(date +%s)" \
        "$(printf '%s' "$TXT" | tr -d '\r' | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/    /g' | tr -d '\000-\010\013\014\016-\037' | awk '{printf "%s\\n", $0}')" > "$ST/logs.json.tmp"
      chmod 644 "$ST/logs.json.tmp"; mv -f "$ST/logs.json.tmp" "$ST/logs.json"
      status ok "Da lay $N dong log cua $A3"; exit 0 ;;
    uninstall)
      [[ "$A3" =~ ^(portal|influx|all)$ ]] && [[ "$A4" =~ ^(keep|purge)$ ]] || { status failed "Yeu cau go khong hop le"; exit 1; }
      status running "Dang go agent $A3"
      OUT="$("$HERE/setup.sh" --uninstall "$A3" $([ "$A4" = purge ] && echo --purge) </dev/null 2>&1)"; RC=$?; echo "$OUT"
      [ -d "$ST" ] || exit 0  # go het: bo cap nhat cung da go
      [ "$RC" = 0 ] && { inventory; status ok "Da go agent $A3$([ "$A4" = purge ] && echo ' (xoa ca cau hinh)')"; exit 0; }
      status failed "Go loi: $(sh_msg "$OUT")"; exit 1 ;;
    switch)
      [[ "$A3" =~ ^(portal|influx)$ ]] && [[ "$A4" =~ ^(docker|service)$ ]] || { status failed "Yeu cau doi kieu cai khong hop le"; exit 1; }
      status running "Dang doi agent $A3 sang $A4 (kieu moi chay truoc, san sang roi moi dung kieu cu)"
      OUT="$("$HERE/setup.sh" --switch "$A3" "$A4" </dev/null 2>&1)"; RC=$?; echo "$OUT"
      inventory
      [ "$RC" = 0 ] && { status ok "$(sh_msg "$OUT")"; exit 0; }
      status failed "$(sh_msg "$OUT") (xem $LOG)"; exit 1 ;;
    export)
      OUT="$("$HERE/setup.sh" --export </dev/null 2>&1)"; RC=$?; echo "$OUT"
      [ "$RC" = 0 ] && { status ok "Da xuat cau hinh agent - dang gui len web admin"; exit 0; }
      status failed "Xuat cau hinh loi: $(sh_msg "$OUT")"; exit 1 ;;
    retire)
      status running "Collector da chuyen sang may moi - dang go agent tren may nay"
      "$HERE/setup.sh" --uninstall all --purge </dev/null 2>&1
      exit 0 ;;
  esac ;;
esac
if [ "$TAG" = move ]; then MOVE="${A3%/}"; TAG=""; fi
if [ "$TAG" = split ]; then
  TAG=""
  if [[ "$RID" =~ ^[A-Za-z0-9_-]{1,40}$ ]] && [[ "$A3" =~ ^(on|off)$ ]]; then SPLIT="$A3"
  else RID=""; status failed "Yeu cau tach / gop container khong hop le"; exit 1; fi
fi
if [ "$TAG" = res ]; then
  TAG=""
  R1='[a-z0-9][a-z0-9-]{0,39}:[0-9]{3,5}m:[0-9]{1,2}(\.[0-9]{1,2})?'
  if [[ "$RID" =~ ^[A-Za-z0-9_-]{1,40}$ ]] && [[ "$A3" == *:* ]] && [[ "$A3" =~ ^$R1(,$R1){0,9}$ ]]; then
    RES="$A3"  # 1.6.13+: nhieu container "kind:mem:cpus,kind:mem:cpus"
  elif [[ "$RID" =~ ^[A-Za-z0-9_-]{1,40}$ ]] && [[ "$A3" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] && ! [[ "$A3" =~ ^(next|portal|collector)$ ]] && [[ "$A4" =~ ^[0-9]{3,5}m$ ]] && [[ "$A5" =~ ^[0-9]{1,2}(\.[0-9]{1,2})?$ ]]; then
    RES="$A3 $A4 $A5"
  else RID=""; status failed "Yeu cau doi gioi han khong hop le"; exit 1; fi
fi
if ! [[ "$RID" =~ ^[A-Za-z0-9_-]{1,40}$ ]] \
   || { [ -z "$MOVE" ] && [ -z "$RES" ] && [ -z "$SPLIT" ] && ! [[ "$TAG" =~ ^v[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}$ ]]; } \
   || { [ -n "$MOVE" ] && { [ "${#MOVE}" -gt 200 ] || ! [[ "$MOVE" =~ ^/(opt|home|srv)(/[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}){1,4}$ ]]; }; }; then
  TAG="" RID=""; status failed "Yeu cau khong hop le"; exit 1
fi
[ -n "$HERE" ] && [ -f "$HERE/setup.sh" ] && [ -f "$HERE/collector/vcenter_collector.py" ] || { status failed "Khong tim thay thu muc agent ($CONF)"; exit 1; }
ver_of() { sed -n 's/^AGENT_VERSION = "\(.*\)"/\1/p' "$1" 2>/dev/null | head -1; }
FROM="v$(ver_of "$HERE/collector/vcenter_collector.py")"

healthy() {  # cac agent da cai deu dang chay va chay dung ban $TAG
  local k m n s v ok=1 want="${TAG#v}"
  for k in portal influx; do
    m="$(cat "/etc/vm-monitor-agent/mode-$k" 2>/dev/null)"
    case "$m" in
      docker) [ "$k" = portal ] && n=vm-monitor-agent || n=vm-monitor-influx-agent
              [ "$(docker inspect -f '{{.State.Running}}' "$n" 2>/dev/null)" = true ] || { echo "$n khong chay"; ok=0; }
              v="$(docker exec "$n" sed -n 's/^AGENT_VERSION = "\(.*\)"/\1/p' /app/vcenter_collector.py 2>/dev/null | head -1)"
              [ "$v" = "$want" ] || { echo "$n van chay ban '$v' (can $want)"; ok=0; } ;;
      service) [ "$k" = portal ] && s=vm-monitor-collector || s=vm-monitor-influx-agent
               systemctl is-active -q "$s" || { echo "$s khong chay"; ok=0; }
               v="$(ver_of /opt/vm-monitor-agent/vcenter_collector.py)"
               [ "$v" = "$want" ] || { echo "/opt/vm-monitor-agent van la ban '$v' (can $want)"; ok=0; } ;;
    esac
  done
  [ "$ok" = 1 ]
}

# ---------- doi gioi han container (khong khoi dong lai) ----------
res_one() {  # res_one KIND MEM CPUS -> 0 + RMSG, hoac 1 + RMSG (loi)
  local KIND="$1" MEM="$2" CPUS="$3" K N P VM VC MB NCPU USED OUT E
  case "$KIND" in
    web) K=portal N=vm-monitor-agent VM=AGENT_MEM VC=AGENT_CPUS ;;
    influx) K=influx N=vm-monitor-influx-agent VM=INFLUX_AGENT_MEM VC=INFLUX_AGENT_CPUS ;;
    *) K=portal N="vm-monitor-agent-$KIND" P="VC_$(echo "${KIND#vc-}" | tr 'a-z-' 'A-Z_')"; VM="${P}_MEM" VC="${P}_CPUS"  # nhu setup.sh --split
       [ "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$N" 2>/dev/null)" = vm-monitor-agent ] \
         || { RMSG="Khong co container $N cua agent nay (da gop lai?)"; return 1; } ;;
  esac
  [ "$(cat "/etc/vm-monitor-agent/mode-$K" 2>/dev/null)" = docker ] || { RMSG="$N khong chay bang Docker - khong co gioi han container de doi"; return 1; }
  MB="${MEM%m}"
  [ "$MB" -ge 128 ] && [ "$MB" -le 65536 ] || { RMSG="$N: RAM phai tu 128m den 65536m"; return 1; }
  NCPU="$(nproc 2>/dev/null || echo 1)"
  awk -v c="$CPUS" -v n="$NCPU" 'BEGIN { exit !(c >= 0.25 && c <= n) }' || { RMSG="$N: CPU phai tu 0.25 den $NCPU (so nhan cua may)"; return 1; }
  [ "$(docker inspect -f '{{.State.Running}}' "$N" 2>/dev/null)" = true ] || { RMSG="$N khong chay"; return 1; }
  # RAM dang dung (cgroup v2 / v1, tru page cache): khong ha gioi han xuong sat muc dang dung (container se bi tat vi het RAM)
  USED="$(docker exec "$N" sh -c 'if [ -f /sys/fs/cgroup/memory.current ]; then c=$(cat /sys/fs/cgroup/memory.current); i=$(sed -n "s/^inactive_file //p" /sys/fs/cgroup/memory.stat); else c=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes); i=$(sed -n "s/^total_inactive_file //p" /sys/fs/cgroup/memory/memory.stat); fi; echo $(( c - ${i:-0} ))' 2>/dev/null)"
  [[ "$USED" =~ ^[0-9]+$ ]] || USED=0
  if [ $(( MB * 1048576 )) -lt $(( USED * 13 / 10 )) ]; then
    RMSG="$N: RAM $MEM qua thap, container dang dung $(( USED / 1048576 )) MB (can it nhat 1,3 lan) - khong doi"; return 1
  fi
  OUT="$(docker update --memory "$MEM" --memory-swap "$(( MB * 2 ))m" --cpus "$CPUS" "$N" 2>&1)" || { RMSG="$N: docker update loi: $OUT"; return 1; }
  # giu khi cap nhat agent / tao lai container: compose doc $VM / $VC tu .env canh docker-compose.yml
  E="$HERE/.env"; touch "$E"
  sed -i "/^$VM=/d;/^$VC=/d" "$E" && printf '%s=%s\n%s=%s\n' "$VM" "$MEM" "$VC" "$CPUS" >> "$E"
  case "$KIND" in web|influx) echo "$CPUS $MEM" > "$(dirname "$CONF")/limits-$K" ;; esac  # setup.sh lay lam mac dinh khi chay lai
  RMSG="$N: RAM $MEM, CPU $CPUS"; return 0
}
if [ -n "$RES" ]; then
  TAG="$FROM"
  if [[ "$RES" == *:* ]]; then  # nhieu container
    OKS=() ERRS=()
    IFS=, read -ra ITEMS <<<"$RES"
    status running "Dang doi gioi han ${#ITEMS[@]} container"
    for it in "${ITEMS[@]}"; do IFS=: read -r a b c <<<"$it"; if res_one "$a" "$b" "$c"; then OKS+=("$RMSG"); else ERRS+=("$RMSG"); fi; done
    inventory
    [ "${#ERRS[@]}" = 0 ] && { status ok "Da doi gioi han ${#OKS[@]} container (khong khoi dong lai); da luu vao .env"; exit 0; }
    status failed "Doi duoc ${#OKS[@]}/${#ITEMS[@]} container. Loi: $(IFS=';'; echo "${ERRS[*]}")"; exit 1
  fi
  read -r KIND MEM CPUS <<<"$RES"
  status running "Dang doi gioi han $KIND: RAM $MEM, CPU $CPUS"
  res_one "$KIND" "$MEM" "$CPUS" || { status failed "$RMSG"; exit 1; }
  status ok "Da doi gioi han $RMSG (khong khoi dong lai, agent van chay); da luu vao .env"
  exit 0
fi

# ---------- tach / gop container theo vCenter ----------
if [ -n "$SPLIT" ]; then
  TAG="$FROM"
  [ "$(cat /etc/vm-monitor-agent/mode-portal 2>/dev/null)" = docker ] || { status failed "Agent gui web admin khong chay bang Docker - khong tach container duoc"; exit 1; }
  status running "$([ "$SPLIT" = on ] && echo 'Dang tach moi vCenter / Proxmox 1 container' || echo 'Dang gop lai 1 container')"
  if [ "$SPLIT" = on ]; then OUT="$("$HERE/setup.sh" --split </dev/null 2>&1)"; RC=$?; else OUT="$("$HERE/setup.sh" --unsplit </dev/null 2>&1)"; RC=$?; fi
  echo "$OUT"
  MSG="$(echo "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '✔|✘' | tail -1 | sed 's/^[^A-Za-z]*//')"
  if [ "$RC" = 0 ] && sleep 5 && [ "$(docker inspect -f '{{.State.Running}}' vm-monitor-agent 2>/dev/null)" = true ]; then
    status ok "${MSG:-Xong}"; exit 0
  fi
  status failed "${MSG:-setup.sh loi} (xem $LOG)"; exit 1
fi

# ---------- chuyen thu muc agent ----------
if [ -n "$MOVE" ]; then
  TAG="$FROM"
  [ "$MOVE" != "$HERE" ] || { status ok "Agent da o $MOVE"; exit 0; }
  case "$MOVE/" in "$HERE"/*) status failed "Thu muc moi nam trong thu muc agent hien tai"; exit 1 ;; esac
  [ -e "$MOVE" ] || [ -L "$MOVE" ] && { status failed "$MOVE da ton tai - chon ten khac"; exit 1; }
  status running "Dang chuyen thu muc $HERE -> $MOVE"
  install -d -m 755 "$(dirname "$MOVE")" && mv "$HERE" "$MOVE" || { status failed "Khong chuyen duoc $HERE -> $MOVE"; exit 1; }
  printf 'HERE=%s\n' "$MOVE" > "$CONF"
  if "$MOVE/setup.sh" --upgrade </dev/null && sleep 20 && healthy; then
    status ok "Da chuyen thu muc agent: $HERE -> $MOVE"
    exit 0
  fi
  echo "Chuyen thu muc loi - ve lai $HERE"
  mv "$MOVE" "$HERE" && printf 'HERE=%s\n' "$HERE" > "$CONF"
  "$HERE/setup.sh" --upgrade </dev/null
  status failed "Agent khong chay duoc o $MOVE - da ve lai $HERE (xem $LOG)"
  exit 1
fi

if [ "$FROM" = "$TAG" ]; then status ok "Agent da o ban $TAG"; exit 0; fi
status running "Dang tai $TAG"

# ---------- 2. tai ban phat hanh ----------
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
URL="$BASE/$TAG/$NAME.zip"
if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 300 -o "$TMP/a.zip" "$URL"
else wget -q -T 300 -O "$TMP/a.zip" "$URL"; fi || { status failed "Khong tai duoc $URL"; exit 1; }
mkdir "$TMP/x"
if command -v unzip >/dev/null 2>&1; then unzip -q "$TMP/a.zip" -d "$TMP/x"
elif command -v python3 >/dev/null 2>&1; then python3 -m zipfile -e "$TMP/a.zip" "$TMP/x"
else status failed "Can unzip hoac python3 de giai nen"; exit 1; fi || { status failed "File tai ve bi loi"; exit 1; }
NEW="$TMP/x/$NAME"
[ "v$(ver_of "$NEW/collector/vcenter_collector.py")" = "$TAG" ] && [ -f "$NEW/setup.sh" ] || { status failed "Ban tai ve khong dung phien ban $TAG"; exit 1; }

# ---------- 3. cap nhat ma ----------
status running "Dang cai $TAG (tu $FROM)"
G=(git -c "safe.directory=$HERE" -C "$HERE")
PREV="" USED_GIT=0
tar -C "$HERE" -czf "$ST/backup.tgz" --exclude=./data --exclude=./.git --exclude=./.env --exclude=./.env.influx --exclude=./influx-agent.json . \
  || { status failed "Khong sao luu duoc ban cu"; exit 1; }
if [ -d "$HERE/.git" ] && command -v git >/dev/null 2>&1 && PREV="$("${G[@]}" rev-parse HEAD 2>/dev/null)" \
   && "${G[@]}" fetch -q --tags origin && "${G[@]}" merge -q --ff-only "$TAG"; then
  USED_GIT=1; echo "git: $PREV -> $TAG"
fi
if [ "v$(ver_of "$HERE/collector/vcenter_collector.py")" != "$TAG" ]; then
  [ -d "$HERE/.git" ] && echo "git khong cap nhat duoc (thay doi tai cho / mat mang) - chep de tu ban tai ve"
  cp -a "$NEW/." "$HERE/" || { status failed "Khong chep duoc ma moi vao $HERE"; exit 1; }
  # file trong zip co ngay gio co dinh: cham lai de docker build khong dung cache cu (cung kich thuoc + cung mtime)
  (cd "$NEW" && find . -type f -print0) | (cd "$HERE" && xargs -0 touch --)
fi
chmod 755 "$HERE/setup.sh" "$HERE/agent-update.sh" 2>/dev/null

if "$HERE/setup.sh" --upgrade </dev/null && sleep 20 && healthy; then
  status ok "Da cap nhat $FROM -> $TAG"
  exit 0
fi

# ---------- 4. loi -> quay ve ban cu ----------
echo "Cap nhat loi - quay ve $FROM"
if [ "$USED_GIT" = 1 ] && [ -n "$PREV" ]; then "${G[@]}" reset -q --hard "$PREV"
else tar -C "$HERE" -xmzf "$ST/backup.tgz"; fi
"$HERE/setup.sh" --upgrade </dev/null
status failed "Ban $TAG khong chay duoc - da quay ve $FROM (xem $LOG)"
exit 1
