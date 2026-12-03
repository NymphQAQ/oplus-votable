#!/system/bin/sh
MODDIR="${0%/*}"
OPLUS_CONTROL_LIBRARY=1
. "$MODDIR/charge-test.sh"
OPLUS_CONTROL_LIBRARY=0
L="$D/vooc-bcc.lease"
K="$D/.vooc-bcc-lock"
DK="$D/.vooc-daemon.lock"
LIVE="$D/vooc-cv.live"
PMMIF="$D/vooc-mmi.lease"
ENABLED="$(proto_config vooc enabled)"
NODE_LEASE="$D/vooc-node-lock.lease"
BCC='/sys/class/oplus_chg/battery/bcc_current'
COOL='/sys/class/oplus_chg/battery/cool_down'
NORMAL_COOL='/sys/class/oplus_chg/battery/normal_cool_down'
BAT_CURRENT='/sys/class/power_supply/battery/current_now'
COOL_VOTE='/proc/oplus-votable/COOL_DOWN/status'
node='/proc/oplus-votable/VOOC_CURR'
ap=vooc
target=0
phase=IDLE
phase_wait=0
next_tick=0
lock_check_at=0
loop_started=0
last_reason=''
live_state=OFF
voltage_paused=0
heat_handoff=0
limit=4500
cv_cap=5000
raise_step=100
lower_step=100
wait_ms=2000
tc_soc=98
tc_voltage=4500
full_voltage=4485
full_current=400
fast_lower_voltage=4570
quick_rise_voltage=4250
full_rise_voltage=3800
rise_wait=4

bounded() {
  case "$1" in ''|0[0-9]*|*[!0-9]*) return 1;; esac
  [ "${#1}" -le 8 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
enabled() { proto_on vooc; }
load_ceiling() {
  ceiling="$(awk '$2=="DEF_VOTER:" && $3=="en=1" {sub(/^v=/,"",$4);print $4;exit}' "$node/status" 2>/dev/null)"
  bounded "$ceiling" 1000 20000 || return 1
  [ "$ceiling" -le 9100 ] || ceiling=9100
}
read_bcc() {
  bcc_line="$(awk '$2=="BCC_VOTER:" {sub(/^en=/,"",$3);sub(/^v=/,"",$4);print $3,$4;exit}' "$node/status" 2>/dev/null)"
  read -r bcc_en bcc_ma bcc_extra <<EOF
$bcc_line
EOF
  bounded "$bcc_en" 0 1 && bounded "$bcc_ma" 0 20000 && [ -z "$bcc_extra" ]
}
apply_bcc_raw() { printf '%s' "$1" > "$BCC" 2>/dev/null; }
own_vote_matches() {
  read_bcc && [ "$bcc_en" = 1 ] && [ "$bcc_ma" = "$1" ] && [ "$(readbit "$node/force_active")" = 0 ]
}
supported() {
  [ -f "$BCC" ] && [ -f "$COOL" ] && [ -r "$COOL_VOTE" ] && [ -f "$BAT_CURRENT" ] &&
    read_bcc && load_ceiling && readbit "$node/force_active" >/dev/null
}
node_mode() { stat -c %a "$1" 2>/dev/null; }
valid_mode() {
  case "$1" in [0-7][0-7][0-7]) return 0;; *) return 1;; esac
}
set_mode() {
  chmod "$1" "$2" 2>/dev/null && [ "$(node_mode "$2")" = "$1" ]
}
cool_user_vote() {
  cool_vote="$(awk '$1=="COOL_DOWN:" && $2=="USER_VOTER:" && $3~/^en=[01]$/ && $4~/^v=[0-9]+$/ {
    sub(/^en=/,"",$3); sub(/^v=/,"",$4); print ($3==1?$4:0); exit
  }' "$COOL_VOTE" 2>/dev/null)"
  bounded "$cool_vote" 0 500
}
write_node_value() { printf '%s' "$2" 2>/dev/null > "$1"; }
node_lease_valid() {
  [ -f "$NODE_LEASE" ] && [ ! -L "$NODE_LEASE" ] || return 1
  read -r nodes_boot bcc_mode cool_mode curr_mode cool_before normal_mode normal_before nodes_extra < "$NODE_LEASE" || return 1
  [ "$nodes_boot" = "$current_boot" ] && [ -z "$nodes_extra" ] &&
    valid_mode "$bcc_mode" && valid_mode "$cool_mode" && valid_mode "$curr_mode" &&
    bounded "$cool_before" 0 500 && [ "$cool_before" != 1 ] || return 1
  if [ "$normal_mode" = skip ]; then [ "$normal_before" = skip ]
  else valid_mode "$normal_mode" && bounded "$normal_before" 0 500; fi
}
lock_nodes() {
  [ ! -e "$NODE_LEASE" ] && cool_user_vote && [ "$cool_vote" != 1 ] || return 1
  bcc_mode="$(node_mode "$BCC")"; cool_mode="$(node_mode "$COOL")"; curr_mode="$(node_mode "$BAT_CURRENT")"
  valid_mode "$bcc_mode" && valid_mode "$cool_mode" && valid_mode "$curr_mode" || return 1
  [ "$bcc_mode" != 400 ] && [ "$cool_mode" != 400 ] || return 1
  normal_mode=skip; normal_before=skip
  if read_value "$NORMAL_COOL" && bounded "$value" 0 500; then
    normal_before="$value"; normal_mode="$(node_mode "$NORMAL_COOL")"
    valid_mode "$normal_mode" && [ "$normal_mode" != 400 ] || return 1
  fi
  printf '%s %s %s %s %s %s %s\n' "$current_boot" "$bcc_mode" "$cool_mode" "$curr_mode" "$cool_vote" "$normal_mode" "$normal_before" > "$NODE_LEASE.tmp.$$" &&
    mv -f "$NODE_LEASE.tmp.$$" "$NODE_LEASE" || return 1
  set_mode 644 "$COOL" &&
    write_node_value "$COOL" 0 && cool_user_vote && [ "$cool_vote" = 0 ] && set_mode 400 "$COOL" || return 1
  if [ "$normal_mode" != skip ]; then
    set_mode 644 "$NORMAL_COOL" && write_node_value "$NORMAL_COOL" 0 && read_value "$NORMAL_COOL" &&
      [ "$value" = 0 ] && set_mode 400 "$NORMAL_COOL" || return 1
  fi
  set_mode 400 "$BCC" && set_mode 444 "$BAT_CURRENT"
}
restore_node_mode() {
  restore_mode="$(node_mode "$1")" || return 1
  if [ "$restore_mode" = "$2" ]; then return 0; fi
  case "$restore_mode" in "$3"|644) set_mode "$2" "$1";; *) return 0;; esac
}
mode_owned() {
  current_mode="$(node_mode "$1")" || return 1
  [ "$current_mode" = "$2" ] || [ "$current_mode" = 644 ] || [ "$current_mode" = "$3" ]
}
nodes_locked() {
  node_lease_valid && [ "$(node_mode "$BCC")" = 400 ] && [ "$(node_mode "$COOL")" = 400 ] &&
    [ "$(node_mode "$BAT_CURRENT")" = 444 ] &&
    { [ "$normal_mode" = skip ] || [ "$(node_mode "$NORMAL_COOL")" = 400 ]; }
}
restore_nodes() {
  [ -e "$NODE_LEASE" ] || return 0
  node_lease_valid || return 1
  restore_result=0
  restore_node_mode "$BCC" "$bcc_mode" 400 || restore_result=1
  if cool_user_vote; then
    if [ "$cool_vote" = 0 ] && [ "$cool_before" != 0 ] && mode_owned "$COOL" "$cool_mode" 400; then
      set_mode 644 "$COOL" && write_node_value "$COOL" "$cool_before" &&
        cool_user_vote && [ "$cool_vote" = "$cool_before" ] || restore_result=1
    fi
  else restore_result=1; fi
  restore_node_mode "$COOL" "$cool_mode" 400 || restore_result=1
  if [ "$normal_mode" != skip ]; then
    if read_value "$NORMAL_COOL"; then
      if [ "$value" = 0 ] && [ "$normal_before" != 0 ] && mode_owned "$NORMAL_COOL" "$normal_mode" 400; then
        set_mode 644 "$NORMAL_COOL" && write_node_value "$NORMAL_COOL" "$normal_before" &&
          read_value "$NORMAL_COOL" && [ "$value" = "$normal_before" ] || restore_result=1
      fi
    else restore_result=1; fi
    restore_node_mode "$NORMAL_COOL" "$normal_mode" 400 || restore_result=1
  fi
  restore_node_mode "$BAT_CURRENT" "$curr_mode" 444 || restore_result=1
  [ "$restore_result" = 0 ] && rm -f "$NODE_LEASE"
}
lease_valid() {
  [ -f "$L" ] && [ ! -L "$L" ] || return 1
  read -r lease_boot lease_time lease_pid expected lease_proto previous_en previous_ma factor pending extra < "$L" || return 1
  [ "$lease_boot" = "$current_boot" ] && [ "$lease_proto" = vooc ] && [ -z "$extra" ] || return 1
  num "$lease_time" && bounded "$lease_pid" 2 99999999 && bounded "$expected" 0 20000 &&
    bounded "$previous_en" 0 1 && bounded "$previous_ma" 0 20000 && bounded "$pending" 0 11000 || return 1
  case "$factor" in 0|50|100) ;; *) return 1;; esac
  [ $((previous_ma % 100)) -eq 0 ]
}
save_lease() {
  printf '%s %s %s %s vooc %s %s %s %s\n' "$current_boot" "$clock_seconds" "$$" "$expected" "$previous_en" "$previous_ma" "$factor" "$pending" > "$L.tmp.$$" &&
    mv -f "$L.tmp.$$" "$L"
}
release_bcc() {
  [ -e "$L" ] || return 0
  lease_valid && read_bcc || return 1
  if [ "$bcc_en" = "$previous_en" ] && [ "$bcc_ma" = "$previous_ma" ]; then rm -f "$L"; return; fi
  pending_match="$pending"
  if [ "$factor" = 0 ] && [ "$pending" -gt 0 ]; then
    if [ "$bcc_ma" = "$pending" ]; then factor=100
    elif [ "$bcc_ma" = $((pending / 2)) ]; then factor=50; pending_match=$((pending / 2))
    else return 1; fi
  fi
  if [ "$bcc_en" != 1 ] || { [ "$bcc_ma" != "$expected" ] && { [ "$pending" -eq 0 ] || [ "$bcc_ma" != "$pending_match" ]; }; }; then
    rm -f "$L"
    return
  fi
  case "$factor" in 50|100) ;; *) return 1;; esac
  if [ "$(readbit /sys/class/power_supply/usb/online)" != 0 ] && { proto_online ufcs || proto_online pps; }; then return 1; fi
  restore_raw=0; [ "$previous_en" = 0 ] || restore_raw=$((previous_ma / factor))
  if [ -e "$NODE_LEASE" ]; then set_mode 644 "$BCC" || return 1; fi
  apply_bcc_raw "$restore_raw" && read_bcc && [ "$bcc_en" = "$previous_en" ] &&
    { [ "$previous_en" = 0 ] || [ "$bcc_ma" = "$previous_ma" ]; } && rm -f "$L"
}
claim_bcc() {
  [ ! -e "$D/active-test.lease" ] && [ "$(readbit "$node/force_active")" = 0 ] && read_bcc || return 1
  previous_en="$bcc_en"; previous_ma="$bcc_ma"; expected="$bcc_ma"; factor=0
  [ $((previous_ma % 100)) -eq 0 ] || return 1
  pending=1000; save_lease || return 1
  apply_bcc_raw 10 && read_bcc && [ "$bcc_en" = 1 ] || return 1
  case "$bcc_ma" in 1000) factor=100;; 500) factor=50;; *) return 1;; esac
  target="$bcc_ma"; expected="$target"; pending=0; save_lease
}
write_bcc() {
  [ "$(readbit "$node/force_active")" = 0 ] || return 1
  pending=$(($1 / factor * factor))
  [ "$pending" -gt 0 ] && save_lease && set_mode 644 "$BCC" || return 1
  write_result=0
  apply_bcc_raw "$((pending / factor))" && own_vote_matches "$pending" || write_result=1
  set_mode 400 "$BCC" && [ "$write_result" = 0 ] || return 1
  target="$pending"; expected="$target"; pending=0
  save_lease
}
set_live() {
  live_state="$1"
  live_key="$1:$2:$phase"
  if [ "$live_key:$target" != "${last_snapshot:-}" ]; then
    printf 'STATE=%s\nREASON=%s\nPHASE=%s\nTARGET=%s\n' "$1" "$2" "$phase" "$target" > "$LIVE.tmp.$$" &&
      mv -f "$LIVE.tmp.$$" "$LIVE" && last_snapshot="$live_key:$target"
  fi
  if [ "$live_key" != "$last_reason" ]; then
    log "VOOC_CV_$2 phase=$phase target_ma=$target"
    last_reason="$live_key"
  fi
}
release_control() {
  restore_result_control=0
  release_bcc || restore_result_control=1
  restore_nodes || restore_result_control=1
  pulse_mmi_restore || restore_result_control=1
  [ "$restore_result_control" = 0 ] || return 1
  target=0; phase_wait=0; next_tick=0; lock_check_at=0; pulse_key=''
}
recover() {
  for marker in "$L" "$PMMIF" "$NODE_LEASE"; do
    [ -f "$marker" ] || continue
    read -r marker_boot marker_rest < "$marker" || return 1
    if [ -n "$marker_boot" ] && [ "$marker_boot" != "$current_boot" ]; then rm -f "$marker" || return 1; fi
  done
  if [ -e "$L" ]; then
    lease_valid || return 1
    kill -0 "$lease_pid" 2>/dev/null && return 0
  fi
  if [ ! -e "$L" ] && [ ! -e "$PMMIF" ] && [ ! -e "$NODE_LEASE" ]; then return 0; fi
  daemon_running && return 0
  lock || return 1
  release_control; recovery_result=$?
  unlock
  return "$recovery_result"
}
current_now() {
  read_value "$BAT_CURRENT" && snum "$value" || return 1
  current_ma="${value#-}"
  while [ "${current_ma#0}" != "$current_ma" ]; do current_ma="${current_ma#0}"; done
  current_ma="${current_ma:-0}"
  [ "$current_ma" -le 100000000 ] || return 1
  if ! read_value /sys/class/power_supply/battery/model_name; then return 1; fi
  if [ "$value" != 'oplus battery' ] || [ "$current_ma" -gt 100000 ]; then
    [ "$current_ma" -eq 0 ] || [ "$current_ma" -ge 1000 ] || return 1
    current_ma=$((current_ma / 1000))
  fi
  [ "$current_ma" -le 30000 ]
}
runtime_cap() {
  cap="$ceiling"
  if [ "$temp_deci" -ge 450 ]; then cap=$((ceiling - 2500))
  elif [ "$temp_deci" -ge 440 ]; then cap=$((ceiling - 1800))
  elif [ "$temp_deci" -ge 430 ]; then cap=$((ceiling - 1200))
  elif [ "$temp_deci" -ge 420 ]; then cap=$((ceiling - 800)); fi
  [ "$cap" -ge 500 ] || cap=500
}
step_cv() {
  desired="$request"
  next_phase="$phase"
  case "$phase" in
    IDLE)
      desired="$cap"; next_phase=RISE
      if [ "$vbat" -ge $((limit - 30)) ] && [ "$desired" -gt "$cv_cap" ]; then desired="$cv_cap"; fi
      if [ "$vbat" -ge "$limit" ]; then desired=1000; next_phase=CV; fi
      if [ "$capacity" -ge "$tc_soc" ] && [ "$vbat" -ge "$tc_voltage" ]; then desired=1000; next_phase=TC; fi
      ;;
    RISE)
      if [ "$capacity" -ge "$tc_soc" ] && [ "$vbat" -ge "$tc_voltage" ]; then next_phase=TC
      elif [ "$vbat" -ge "$limit" ]; then next_phase=CV
      elif [ "$vbat" -lt "$full_rise_voltage" ]; then desired="$cap"
      else
        phase_wait=$((phase_wait + 1))
        rise_cycles=$((2 * rise_wait)); raise_amount=$((raise_step / 2))
        if [ "$vbat" -lt "$quick_rise_voltage" ]; then rise_cycles="$rise_wait"; raise_amount="$raise_step"; fi
        if [ "$phase_wait" -ge "$rise_cycles" ]; then desired=$((desired + raise_amount)); phase_wait=0; fi
      fi
      ;;
    CV)
      if [ "$capacity" -ge "$tc_soc" ] && [ "$vbat" -ge "$tc_voltage" ]; then next_phase=TC
      elif [ "$vbat" -ge "$fast_lower_voltage" ]; then desired=$((desired - 2 * lower_step))
      elif [ "$vbat" -ge "$limit" ]; then desired=$((desired - lower_step))
      elif [ "$vbat" -lt $((limit - 30)) ]; then
        phase_wait=$((phase_wait + 1))
        if [ "$phase_wait" -ge "$rise_wait" ]; then desired=$((desired + raise_step)); phase_wait=0; fi
      fi
      if [ "$vbat" -lt "$quick_rise_voltage" ] && [ "$vbat" -lt $((limit - 30)) ] && [ "$next_phase" != TC ]; then next_phase=RISE; fi
      ;;
    TC)
      if [ "$vbat" -ge "$fast_lower_voltage" ]; then desired=$((desired - lower_step))
      elif [ "$vbat" -ge "$limit" ]; then desired=$((desired - lower_step / 2))
      elif [ "$vbat" -lt "$full_voltage" ]; then
        phase_wait=$((phase_wait + 1))
        if [ "$phase_wait" -ge "$rise_wait" ]; then desired=$((desired + raise_step / 2)); phase_wait=0; fi
      fi
      if [ "$current_ma" -le "$full_current" ] && [ "$vbat" -ge "$full_voltage" ]; then next_phase=FULL; fi
      ;;
  esac
  if [ "$phase" != "$next_phase" ]; then phase_wait=0; phase="$next_phase"; fi
}
clamp_cv() {
  minimum=100
  case "$phase" in
    CV) minimum="$full_current"; [ "$cap" -le "$cv_cap" ] || cap="$cv_cap";;
    TC) [ "$cap" -le "$cv_cap" ] || cap="$cv_cap";;
  esac
  [ "$desired" -ge "$minimum" ] || desired="$minimum"
  [ "$desired" -le "$cap" ] || desired="$cap"
}
run() {
  mkdir -p "$D" && daemon_lock || exit 0
  lock || { daemon_unlock; exit 4; }
  trap 'release_control >/dev/null 2>&1 || :; unlock; daemon_unlock' EXIT
  trap 'exit 0' HUP INT TERM
  background_ready || { set_live ERROR BACKGROUND_FREEZER_ERROR; save_setting "$ENABLED" off || :; return; }
  supported || { set_live ERROR UNSUPPORTED; save_setting "$ENABLED" off || :; return; }
  release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; return; }
  while enabled && monitor_on; do
    if ! read_clock; then set_live ERROR CLOCK_ERROR; break; fi
    if [ "$clock_ms" -lt "$loop_started" ]; then set_live ERROR CLOCK_ERROR; break; fi
    loop_started="$clock_ms"
    handoff_update
    if [ -n "$handoff_reason" ]; then idle_reason="$handoff_reason"
    elif [ "$(readbit /sys/class/power_supply/usb/online)" != 1 ] || proto_online ufcs || proto_online pps ||
        { ! proto_online vooc && [ ! -e "$PMMIF" ]; }; then idle_reason=WAITING_VOOC
    else idle_reason=''; fi
    if [ -n "$idle_reason" ]; then
      release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
      phase=IDLE; voltage_paused=0; heat_handoff=0
      case "$idle_reason" in WAITING_VOOC) set_live WAITING "$idle_reason";; *) set_live SYSTEM "$idle_reason";; esac
      sleep 0.5; continue
    fi
    if [ "$(readbit "$node/force_active")" != 0 ] || [ -e "$D/active-test.lease" ]; then set_live ERROR FORCE_CONFLICT; break; fi
    if ! voltage_now || ! soc_now || ! temp_deci="$(temperature_now)"; then set_live ERROR SENSOR_ERROR; break; fi
    vbat=$((voltage / 1000))
    thermal_update
    if [ "$temp_deci" -ge 460 ] || [ "$thermal_held" = 1 ]; then heat_handoff=1
    elif [ "$temp_deci" -le 440 ]; then heat_handoff=0; fi
    if [ "$heat_handoff" = 1 ]; then
      release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
      phase=IDLE; voltage_paused=0
      set_live SYSTEM THERMAL_HANDOFF; sleep 0.5; continue
    fi
    runtime_cap
    if [ "$target" -gt 0 ]; then
      if ! lease_valid || [ "$lease_pid" != "$$" ] || [ "$expected" != "$target" ] || [ "$pending" != 0 ]; then
        set_live RECOVERY_REQUIRED BCC_LEASE_CHANGED; break
      fi
      if ! own_vote_matches "$target"; then set_live ERROR EXTERNAL_BCC_CHANGED; break; fi
      if [ "$loop_started" -ge "$lock_check_at" ]; then
        if ! nodes_locked || ! cool_user_vote || [ "$cool_vote" != 0 ]; then set_live ERROR NODE_LOCK_CHANGED; break; fi
        if [ "$normal_mode" != skip ] && { ! read_value "$NORMAL_COOL" || [ "$value" != 0 ]; }; then
          set_live ERROR NODE_LOCK_CHANGED; break
        fi
        lock_check_at=$((loop_started + 1000))
      fi
    fi
    pulse_update
    if [ "$vbat" -ge 4570 ] && [ "$target" -gt 0 ] && [ "$target" -le "$full_current" ]; then voltage_paused=1; fi
    if [ "$voltage_paused" = 1 ]; then
      if [ "$vbat" -lt $((limit - 30)) ]; then voltage_paused=0
      else
        pulse_mmi_pause || { set_live ERROR MMI_WRITE_FAILED; break; }
        set_live PAUSED VOLTAGE_PROTECTION; sleep 0.2; continue
      fi
    fi
    if [ "$pulse_state" = PAUSED ]; then
      pulse_mmi_pause || { set_live ERROR MMI_WRITE_FAILED; break; }
      pulse_commit
      if [ -n "$pulse_error" ]; then set_live ERROR MMI_WRITE_FAILED; break; fi
      set_live PAUSED PULSE_PAUSED
      sleep 0.2; continue
    fi
    if [ -e "$PMMIF" ]; then
      pulse_mmi_restore || { set_live ERROR MMI_RESTORE_FAILED; break; }
      pulse_commit
      if [ -n "$pulse_error" ]; then set_live ERROR MMI_WRITE_FAILED; break; fi
      next_tick=$((loop_started + wait_ms)); phase_wait=0
      sleep 0.2; continue
    fi
    if [ "$(readbit "$MMI")" != 1 ]; then
      release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
      phase=IDLE; set_live SYSTEM CHARGING_DISABLED; sleep 0.5; continue
    fi
    read_value /sys/class/power_supply/battery/status || value=''
    if [ "$value" = Full ]; then phase=FULL
    elif [ "$phase" = FULL ] && { [ "$vbat" -lt $((full_voltage - 100)) ] || [ "$capacity" -lt $((tc_soc - 2)) ]; }; then phase=TC; request=1000; fi
    if [ "$phase" = FULL ]; then
      release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
      set_live SYSTEM FULL; sleep 0.5; continue
    fi
    if [ "$value" != Charging ] || ! current_now; then
      release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
      phase=IDLE; set_live WAITING WAITING_CHARGING; sleep 0.5; continue
    fi
    if [ "$target" = 0 ]; then
      if [ "$thermal_held" = 1 ] || [ "$vbat" -ge 4570 ]; then set_live WAITING START_BLOCKED; sleep 0.5; continue; fi
      if ! cool_user_vote || [ "$cool_vote" = 1 ]; then set_live WAITING COOL_DOWN_UNRESTORABLE; sleep 0.5; continue; fi
      claim_bcc || { set_live ERROR WRITE_FAILED; break; }
      lock_nodes || { set_live ERROR NODE_LOCK_FAILED; break; }
      if [ "$phase" = IDLE ]; then request="$target"; fi
    fi
    if [ "$loop_started" -ge "$next_tick" ]; then
      step_cv
      next_tick=$((loop_started + wait_ms))
      if [ "$phase" = FULL ]; then
        release_control || { set_live RECOVERY_REQUIRED RESTORE_FAILED; break; }
        set_live SYSTEM FULL; sleep 0.5; continue
      fi
      clamp_cv; request="$desired"
    else
      desired="$request"
      clamp_cv
      if [ "$desired" -lt "$request" ]; then request="$desired"; fi
      desired="$request"
    fi
    if [ "$((desired / factor * factor))" != "$target" ]; then
      if ! write_bcc "$desired"; then set_live ERROR WRITE_FAILED; break; fi
      log "VOOC_CV_APPLIED phase=$phase target_ma=$target voltage_uv=$voltage"
    fi
    pulse_commit
    if [ -n "$pulse_error" ]; then set_live ERROR MMI_WRITE_FAILED; break; fi
    set_live RUNNING TRACKING
    sleep 0.2
  done
  if [ "$live_state" = ERROR ]; then save_setting "$ENABLED" off || :; fi
  if ! release_control; then set_live RECOVERY_REQUIRED RESTORE_FAILED
  else case "$live_state" in ERROR|RECOVERY_REQUIRED) ;; *) phase=IDLE; set_live OFF STOPPED;; esac; fi
}
status() {
  en=NO; enabled && en=YES
  support=NO; supported && support=YES
  state=OFF; reason=STOPPED; stage=IDLE; target=0; active=NO
  if daemon_running; then
    state="$(live_get "$LIVE" STATE)"; state="${state:-WAITING}"
    reason="$(live_get "$LIVE" REASON)"; stage="$(live_get "$LIVE" PHASE)"; stage="${stage:-IDLE}"
  elif [ -e "$L" ] || [ -e "$PMMIF" ] || [ -e "$NODE_LEASE" ]; then state=RECOVERY_REQUIRED; reason=RESTORE_FAILED
  elif [ "$(live_get "$LIVE" STATE)" = ERROR ]; then state=ERROR; reason="$(live_get "$LIVE" REASON)"
  elif [ "$en" = YES ]; then state=WAITING; reason=WAITING_VOOC
  fi
  if [ "$en" = YES ] && ! monitor_on; then state=WAITING; reason=MONITOR_OFF; fi
  if lease_valid && kill -0 "$lease_pid" 2>/dev/null && [ "$pending" = 0 ] && own_vote_matches "$expected" &&
      ! proto_online ufcs && ! proto_online pps && { proto_online vooc || [ -e "$PMMIF" ]; }; then active=YES; target="$expected"; fi
  effective="$(awk '/effective=/ {sub(/^v=/,"",$4);print $4;exit}' "$node/status" 2>/dev/null)"
  amps=UNKNOWN
  if read_value /sys/class/power_supply/battery/status && [ "$value" = Charging ] && current_now; then amps="$current_ma"; fi
  locked=OFF
  if [ "$active" = YES ] && nodes_locked; then
    locked=FULL; [ "$normal_mode" != skip ] || locked=PARTIAL
  fi
  printf 'VOOC_ENABLED=%s;VOOC_SUPPORTED=%s;VOOC_STATE=%s;VOOC_REASON=%s;VOOC_ACTIVE=%s;VOOC_PHASE=%s;VOOC_TARGET_MA=%s;VOOC_EFFECTIVE_MA=%s;VOOC_CURRENT_MA=%s;VOOC_NODE_LOCK=%s\n' \
    "$en" "$support" "$state" "$reason" "$active" "$stage" "$target" "${effective:-UNKNOWN}" "$amps" "$locked"
}
case "${1:---status}" in
  --status) [ "$#" -le 1 ] || exit 2; status;;
  --enable)
    [ "$#" = 1 ] && supported || fail VOOC_UNSUPPORTED
    mkdir -p "$D" && recover && save_setting "$ENABLED" on || fail VOOC_ENABLE_FAILED
    if monitor_on; then ensure_daemon; fi
    echo VOOC_ENABLED=YES
    ;;
  --disable)
    [ "$#" = 1 ] || exit 2
    mkdir -p "$D" && save_setting "$ENABLED" off || fail STORAGE
    attempts=0
    while daemon_running && [ "$attempts" -lt 35 ]; do sleep 0.1; attempts=$((attempts + 1)); done
    recover && [ ! -e "$L" ] && [ ! -e "$PMMIF" ] && [ ! -e "$NODE_LEASE" ] || fail RESTORE_PENDING
    set_live OFF STOPPED
    echo VOOC_ENABLED=NO
    ;;
  --ensure) [ "$#" = 1 ] && recover || exit 3; if enabled && monitor_on; then ensure_daemon; fi;;
  --recover) [ "$#" = 1 ] || exit 2; recover;;
  --control-run) [ "$#" = 1 ] || exit 2; run;;
  *) exit 2;;
esac
