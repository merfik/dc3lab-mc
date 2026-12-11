#!/bin/bash

inject_fault() {
  local i=$1
  local action=$2
  [[ -z "${VMS[$i]}" || -z "$action" ]] && {
    echo "Usage: sudo $0 fault <1..8> {net-drop|net-restore|net-lag|net-loss|net-corrupt|net-heal|disk-slow|disk-freeze|disk-heal|pause|resume|power-cut|heal-all}"
    exit 1
  }

  IFS=':' read -r HOST _ <<< "${VMS[$i]}"
  local MON_SOCK="$PID_DIR/${HOST}.mon"
  local PID_FILE="$PID_DIR/${HOST}.pid"
  local TAP="tap-vm${i}"

  [[ ! -S "$MON_SOCK" ]] && echo "[$HOST] is not running." && exit 1

  case "$action" in
    net-drop)
      echo "set_link net0 off" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Virtual NIC link DOWN." ;;
    net-restore)
      echo "set_link net0 on" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Virtual NIC link UP." ;;
    net-lag)
      tc qdisc replace dev "$TAP" root netem delay 300ms 75ms distribution normal
      log_event "[FAULT][$HOST] Injected 300ms ±75ms latency on $TAP." ;;
    net-loss)
      tc qdisc replace dev "$TAP" root netem loss 35%
      log_event "[FAULT][$HOST] Injected 35% packet loss on $TAP." ;;
    net-corrupt)
      tc qdisc replace dev "$TAP" root netem corrupt 15%
      log_event "[FAULT][$HOST] Injected 15% packet corruption on $TAP." ;;
    net-heal)
      tc qdisc del dev "$TAP" root 2>/dev/null || true
      echo "set_link net0 on" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Healed network impairments on $TAP." ;;
    disk-slow)
      echo "block_set_io_throttle disk0 524288 0 0 5 0 0" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Throttled disk0 to 512KB/s & 5 IOPS." ;;
    disk-freeze)
      echo "block_set_io_throttle disk0 1 0 0 1 0 0" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Froze disk0 I/O." ;;
    disk-heal)
      echo "block_set_io_throttle disk0 0 0 0 0 0 0" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] Restored full disk0 I/O." ;;
    pause)
      echo "stop" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] vCPU execution PAUSED." ;;
    resume)
      echo "cont" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] vCPU execution RESUMED." ;;
    power-cut)
      echo "quit" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      rm -f "$PID_FILE" "$MON_SOCK"
      delete_vm_taps "$i"
      log_event "[FAULT][$HOST] Hard power cut executed!" ;;
    heal-all)
      tc qdisc del dev "$TAP" root 2>/dev/null || true
      echo "set_link net0 on" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      echo "block_set_io_throttle disk0 0 0 0 0 0 0" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      echo "cont" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null
      log_event "[FAULT][$HOST] All faults cleared." ;;
    *)
      echo "Unknown fault: $action" && exit 1 ;;
  esac
}

heal_running_vms() {
  for i in {1..8}; do
    IFS=':' read -r HOST _ <<< "${VMS[$i]}"
    if [[ -S "$PID_DIR/${HOST}.mon" ]]; then
      inject_fault "$i" heal-all >/dev/null 2>&1 || true
    fi
  done
}

run_chaos() {
  local scenario=$1
  local duration=${2:-60}
  local CAMPAIGN_LOG="$LOG_DIR/chaos-${scenario}-$(date +%Y%m%d-%H%M%S).log"

  trap 'log_event "[CHAOS] Interrupted — healing all running VMs..."; heal_running_vms; exit 130' INT TERM

  log_event "[CHAOS] Starting '$scenario' for ${duration}s (log: $CAMPAIGN_LOG)..."

  case "$scenario" in
    split-brain)
      inject_fault 1 net-drop | tee -a "$CAMPAIGN_LOG"
      inject_fault 2 net-drop | tee -a "$CAMPAIGN_LOG"
      sleep "$duration"
      inject_fault 1 net-restore | tee -a "$CAMPAIGN_LOG"
      inject_fault 2 net-restore | tee -a "$CAMPAIGN_LOG"
      ;;
    degraded-node)
      inject_fault 2 net-lag | tee -a "$CAMPAIGN_LOG"
      inject_fault 2 disk-slow | tee -a "$CAMPAIGN_LOG"
      sleep $((duration / 2))
      inject_fault 2 power-cut | tee -a "$CAMPAIGN_LOG"
      sleep $((duration / 2))
      net_up
      start_vm 2 | tee -a "$CAMPAIGN_LOG"
      ;;
    rolling-crash)
      net_up
      for id in 1 2 3 4; do
        inject_fault "$id" power-cut | tee -a "$CAMPAIGN_LOG"
        sleep 5
        start_vm "$id" | tee -a "$CAMPAIGN_LOG"
        sleep $((duration / 4))
      done
      ;;
    random-chaos)
      local FAULTS=("net-lag" "net-loss" "net-drop" "disk-slow" "pause")
      local END_TIME=$((SECONDS + duration))
      while [[ $SECONDS -lt $END_TIME ]]; do
        local RAND_VM=$(( (RANDOM % 4) + 1 ))
        local RAND_FAULT=${FAULTS[$((RANDOM % ${#FAULTS[@]}))]}
        if [[ -S "$PID_DIR/vm${RAND_VM}.mon" ]]; then
          inject_fault "$RAND_VM" "$RAND_FAULT" | tee -a "$CAMPAIGN_LOG"
          sleep 10
          inject_fault "$RAND_VM" heal-all | tee -a "$CAMPAIGN_LOG"
        fi
        sleep 5
      done
      ;;
    *)
      trap - INT TERM
      echo "Usage: sudo $0 chaos {split-brain|degraded-node|rolling-crash|random-chaos} [sec]"
      exit 1 ;;
  esac

  trap - INT TERM
  log_event "[CHAOS] Scenario '$scenario' complete."
}