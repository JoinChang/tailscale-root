#!/system/bin/sh
# guard v9 — persistent watchdog. Duties:
# 1) src_valid_mark guard
# 2) restore/repair Wi-Fi IPv4 default route (validates gateway reachability)
# 3) keep ColorOS reject-rule guard alive
# 4) tailscaled health watchdog
# 5) wakelock
# 6) stale iptables cleanup
# 7) eBPF health check — network switches can cause netd to flush clsact
#    qdisc, detaching eBPF programs. Detect via DNS probe and restart sing-box.
TS_DIR=/data/adb/tailscale
MODDIR=/data/adb/modules/tailscale_root
GUARD_PIDFILE=$TS_DIR/svm_guard.pid
SVM=/proc/sys/net/ipv4/conf/all/src_valid_mark
COLOROS_GUARD=/data/adb/box/scripts/coloros_guard.sh
LOG=$TS_DIR/log/watchdog.log

guard_pid=$(cat "$GUARD_PIDFILE" 2>/dev/null)
if [ -n "$guard_pid" ] && kill -0 "$guard_pid" 2>/dev/null; then
  guard_cmdline=$(tr '\0' ' ' <"/proc/$guard_pid/cmdline" 2>/dev/null)
  case "$guard_cmdline" in
    *"$MODDIR/svm_guard.sh"*) exit 0 ;;
  esac
fi
echo $$ > "$GUARD_PIDFILE"

WL=tailscale_root

repair_wifi_default_route() {
  ip -4 addr show dev wlan0 2>/dev/null | grep -q 'inet ' || return 0

  cur_gw=$(ip -4 route show table wlan0 2>/dev/null \
    | sed -n 's/^default via \([0-9.]*\).*/\1/p')

  if [ -n "$cur_gw" ]; then
    # Route exists — verify gateway is ARP-reachable
    arping -c 1 -w 2 -I wlan0 "$cur_gw" >/dev/null 2>&1 && return 0
    # Try ping as fallback (arping may not exist)
    ping -c 1 -W 2 -I wlan0 "$cur_gw" >/dev/null 2>&1 && return 0
    # Gateway unreachable — remove bad route and fall through to repair
    ip -4 route del default table wlan0 2>/dev/null
    echo "$(date '+%F %T') guard: removed unreachable wlan0 gw $cur_gw" >>"$LOG"
  fi

  # No default or removed bad one — find a working gateway
  lp_gw=$(dumpsys connectivity 2>/dev/null \
    | grep -o '0\.0\.0\.0/0 -> [0-9.]* wlan0' \
    | head -1 \
    | awk '{print $3}')

  # Candidate list: LinkProperties gateway + common fallbacks
  subnet=$(ip -4 addr show dev wlan0 2>/dev/null \
    | grep -o 'inet [0-9.]*' | head -1 | awk '{print $2}' \
    | sed 's/\.[0-9]*$//')
  candidates="$lp_gw ${subnet}.1 ${subnet}.254"

  for gw in $candidates; do
    [ -z "$gw" ] && continue
    # quick reachability test
    if ping -c 1 -W 2 -I wlan0 "$gw" >/dev/null 2>&1; then
      ip -4 route add default via "$gw" dev wlan0 table wlan0 proto static 2>/dev/null
      echo "$(date '+%F %T') guard: restored wlan0 default via $gw" >>"$LOG"
      return 0
    fi
  done
}

check_singbox_interface() {
  pidof sing-box >/dev/null 2>&1 || return 0

  # eBPF mode: cgroup hooks work regardless of interface, and sing-box has
  # its own interface monitor. Skip this check — ip route get may return the
  # VPN tunnel (tun0/tailscale0) rather than the real bearer interface,
  # causing a permanent mismatch that kills sing-box every 30s.
  grep -q '"type": *"ebpf"' /data/adb/box/sing-box/config.json 2>/dev/null && return 0

  sys_iface=$(ip -4 route get 8.8.8.8 2>/dev/null \
    | grep -o 'dev [^ ]*' | head -1 | awk '{print $2}')
  [ -n "$sys_iface" ] || return 0

  # sing-box's last detected interface from its log
  sb_iface=$(grep 'updated default interface' /data/local/tmp/singbox-start.log 2>/dev/null \
    | tail -1 | grep -o 'interface [^,]*' | awk '{print $2}')
  [ -n "$sb_iface" ] || return 0

  [ "$sys_iface" = "$sb_iface" ] && return 0

  # Mismatch detected — give sing-box 30s to catch up on its own
  # (checked by comparing with the saved value from last cycle)
  if [ "$sys_iface" = "$_last_sys_iface" ] && [ "$sb_iface" = "$_last_sb_iface" ]; then
    # Second consecutive mismatch — restart
    echo "$(date '+%F %T') guard: sing-box iface $sb_iface != system $sys_iface, restarting" >>"$LOG"
    p=$(restart_singbox)
    echo "$(date '+%F %T') guard: sing-box restarted pid=$p" >>"$LOG"
    _last_sys_iface=""; _last_sb_iface=""
    return 0
  fi

  _last_sys_iface="$sys_iface"
  _last_sb_iface="$sb_iface"
}

restart_singbox() {
  kill -TERM "$(pidof sing-box)" 2>/dev/null
  n=0; while pidof sing-box >/dev/null 2>&1 && [ $n -lt 10 ]; do sleep 1; n=$((n+1)); done
  cd /data/adb/box/sing-box || return 1
  nohup /data/adb/box/bin/sing-box run -c config.json -D . >/data/local/tmp/singbox-start.log 2>&1 &
  sleep 5
  p=$(pidof sing-box)
  [ -n "$p" ] && echo "$p" || echo "FAILED"
}

check_singbox_ebpf() {
  pidof sing-box >/dev/null 2>&1 || return 0

  # Probe: resolve a known-good CN domain via system resolver (uses eBPF path).
  # If eBPF is healthy, sing-box intercepts and resolves it.
  # If eBPF is detached, system resolver talks to netd DNS directly — may fail
  # or return a different result. Use ping with a short timeout as probe.
  probe_ip=$(ping -c 1 -W 3 baidu.com 2>/dev/null | head -1 | grep -oE '\([0-9.]+\)' | tr -d '()')

  if [ -z "$probe_ip" ]; then
    # DNS failed — could be eBPF detached or network down
    # Verify sing-box's own DNS still works (bypass eBPF via loopback)
    sb_ok=$(printf '\x00\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05baidu\x03com\x00\x00\x01\x00\x01' \
      | busybox nc -u -w 3 127.0.0.1 1053 2>/dev/null | busybox od -A n -t x1 2>/dev/null | head -1)
    if [ -n "$sb_ok" ]; then
      # sing-box DNS works but system DNS doesn't — eBPF detached
      _ebpf_fail=$((_ebpf_fail + 1))
      if [ "$_ebpf_fail" -ge 2 ]; then
        echo "$(date '+%F %T') guard: eBPF detached (dns probe failed x$_ebpf_fail), restarting sing-box" >>"$LOG"
        p=$(restart_singbox)
        echo "$(date '+%F %T') guard: sing-box restarted pid=$p" >>"$LOG"
        _ebpf_fail=0
      fi
      return 0
    fi
    # Both failed — network is down, not an eBPF issue
  fi
  _ebpf_fail=0
}

cleanup_stale_iptables() {
  # Remove stale BOX_DNS_REDIRECT (only needed for old tproxy mode)
  if iptables -t nat -C OUTPUT -j BOX_DNS_REDIRECT 2>/dev/null; then
    iptables -t nat -D OUTPUT -j BOX_DNS_REDIRECT 2>/dev/null
    iptables -t nat -F BOX_DNS_REDIRECT 2>/dev/null
    iptables -t nat -X BOX_DNS_REDIRECT 2>/dev/null
    echo "$(date '+%F %T') guard: cleaned stale BOX_DNS_REDIRECT" >>"$LOG"
  fi

  # Deduplicate MARK rules in filter OUTPUT (box.iptables double-add)
  mark_count=$(iptables -t filter -S OUTPUT 2>/dev/null | grep -c 'MARK.*0x80000000')
  if [ "$mark_count" -gt 2 ]; then
    iptables -t filter -F OUTPUT 2>/dev/null
    echo "$(date '+%F %T') guard: flushed duplicate MARK rules ($mark_count)" >>"$LOG"
  fi
}

ensure_main_default_route() {
  # tailscaled uses fwmark 0x80000 -> lookup main -> lookup default.
  # Android keeps its default route in per-interface tables, not main.
  # If main has no default, fwmark-ed packets get "network is unreachable".
  ip -4 route show table main | grep -q '^default ' && return 0
  # Find the current bearer interface's gateway
  bearer_gw=$(ip -4 route show table all | sed -n 's/^default via \([0-9.]*\) dev \([^ ]*\).*/\1 \2/p' | head -1)
  [ -n "$bearer_gw" ] || return 0
  gw=$(echo "$bearer_gw" | awk '{print $1}')
  dev=$(echo "$bearer_gw" | awk '{print $2}')
  ip -4 route add default via "$gw" dev "$dev" table main mtu 1400 2>/dev/null
}

ensure_dns_redirect() {
  # Go programs (tailscaled) fall back to [::1]:53 / 127.0.0.1:53 on Android
  # since /etc/resolv.conf doesn't exist. Redirect 127.0.0.1:53 -> sing-box dns-in.
  iptables -t nat -C OUTPUT -d 127.0.0.1 -p udp --dport 53 -j REDIRECT --to-port 1053 2>/dev/null && return 0
  pidof sing-box >/dev/null 2>&1 || return 0
  iptables -t nat -A OUTPUT -d 127.0.0.1 -p udp --dport 53 -j REDIRECT --to-port 1053 2>/dev/null
}

ensure_resolv_conf() {
  [ -f /data/local/tmp/resolv.conf ] && return 0
  echo "nameserver 1.1.1.1" > /data/local/tmp/resolv.conf
}

ensure_coloros_guard() {
  [ -x "$COLOROS_GUARD" ] || return 0
  "$COLOROS_GUARD"

  for watcher_pid in $(pidof inotifyd 2>/dev/null); do
    if grep -q coloros_guard "/proc/$watcher_pid/cmdline" 2>/dev/null; then
      return 0
    fi
  done

  setsid inotifyd "$COLOROS_GUARD" /data/misc/net >/dev/null 2>&1 &
}

fails=0; lastpid=""; grace=0; lastrestart=0
_last_sys_iface=""; _last_sb_iface=""; _ebpf_fail=0
while :; do
  [ "$(cat $SVM 2>/dev/null)" = "1" ] && echo 0 > $SVM
  repair_wifi_default_route
  ensure_main_default_route
  ensure_resolv_conf
  if [ -d /data/adb/box ]; then
    ensure_dns_redirect
    ensure_coloros_guard
    check_singbox_interface
    check_singbox_ebpf
    cleanup_stale_iptables
  fi

  TS_WAKELOCK=1; [ -f "$TS_DIR/env" ] && . "$TS_DIR/env"

  pid=$(pgrep -x tailscaled | head -1)
  if [ -n "$pid" ]; then
    if [ "$TS_WAKELOCK" != "0" ]; then
      echo $WL > /sys/power/wake_lock 2>/dev/null
    else
      echo $WL > /sys/power/wake_unlock 2>/dev/null
    fi
  else
    echo $WL > /sys/power/wake_unlock 2>/dev/null
  fi

  if [ -n "$pid" ] && [ -S "$TS_DIR/sock" ]; then
    if [ "$pid" != "$lastpid" ]; then
      lastpid="$pid"; grace=6; fails=0
    fi
    if [ "$grace" -gt 0 ]; then
      grace=$((grace-1))
    elif timeout 10 "$TS_DIR/bin/tailscale" --socket="$TS_DIR/sock" status --json >/dev/null 2>&1; then
      fails=0
    else
      fails=$((fails+1))
      now=$(date +%s)
      if [ "$fails" -ge 3 ] && [ $((now - lastrestart)) -gt 600 ]; then
        echo "$(date '+%F %T') watchdog: LocalAPI dead x$fails, restarting tailscaled" >> "$LOG"
        pkill -x tailscaled; sleep 2
        pkill -9 -x tailscaled 2>/dev/null
        rm -f "$TS_DIR/sock" "$TS_DIR/tailscaled.pid"
        TS_SKIP_WAIT=1 sh "$MODDIR/service.sh"
        lastrestart=$now; fails=0; lastpid=""
      fi
    fi
  else
    fails=0; lastpid=""
  fi
  sleep 15
done
