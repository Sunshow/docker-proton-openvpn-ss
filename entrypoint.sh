#!/usr/bin/env bash
# Entrypoint supervisor for docker-proton-openvpn-ss
# Manages OpenVPN, Shadowsocks (ssserver), HTTP /healthz server,
# post-connect Google CN ("送中") detection, and automatic reconnection.

set -u

# Paths & files
LOG_DIR="${LOG_DIR:-/data/log}"
OVPN_LOG="${OVPN_LOG:-${LOG_DIR}/ovpn.log}"
SS_LOG="${SS_LOG:-${LOG_DIR}/ss.log}"
SUPERVISOR_LOG="${SUPERVISOR_LOG:-${LOG_DIR}/supervisor.log}"

OPENVPN_CONF_DIR="${OPENVPN_CONF_DIR:-/data/conf/openvpn}"
OPENVPN_CONFIG="${OPENVPN_CONFIG:-${OPENVPN_CONF_DIR}/openvpn.ovpn}"
OPENVPN_AUTH_FILE="${OPENVPN_AUTH_FILE:-${OPENVPN_CONF_DIR}/pass.txt}"
OPENVPN_RANDOM_CONFIG="${OPENVPN_RANDOM_CONFIG:-false}"
OPENVPN_REMOTE_RANDOM="${OPENVPN_REMOTE_RANDOM:-true}"
OPENVPN_CONNECT_TIMEOUT="${OPENVPN_CONNECT_TIMEOUT:-30}"
OPENVPN_EXTRA_ARGS="${OPENVPN_EXTRA_ARGS:-}"

SS_CONFIG="${SS_CONFIG:-/data/conf/shadowsocks/config.json}"
VPN_INTERFACE="${VPN_INTERFACE:-tun0}"
SS_BIND_INTERFACE="${SS_BIND_INTERFACE:-true}"

# Healthcheck & Auto-Reconnect settings
HEALTHZ_MODE="${HEALTHZ_MODE:-google_cn}"
POST_CONNECT_CHECK="${POST_CONNECT_CHECK:-true}"
POST_CONNECT_HEALTHZ_MODE="${POST_CONNECT_HEALTHZ_MODE:-}"
POST_CONNECT_SETTLE_DELAY="${POST_CONNECT_SETTLE_DELAY:-2}"
POST_CONNECT_RETRIES="${POST_CONNECT_RETRIES:-2}"

AUTO_RECONNECT="${AUTO_RECONNECT:-true}"
HEALTHZ_CHECK_INTERVAL="${HEALTHZ_CHECK_INTERVAL:-30}"
HEALTHZ_FAIL_THRESHOLD="${HEALTHZ_FAIL_THRESHOLD:-2}"
RECONNECT_DELAY="${RECONNECT_DELAY:-5}"
RECONNECT_MAX_DELAY="${RECONNECT_MAX_DELAY:-60}"
MAX_RECONNECT_ATTEMPTS="${MAX_RECONNECT_ATTEMPTS:-0}"

# HTTP /healthz server settings
HEALTHZ_HTTP_ENABLE="${HEALTHZ_HTTP_ENABLE:-true}"
HEALTHZ_HTTP_ADDR="${HEALTHZ_HTTP_ADDR:-0.0.0.0}"
HEALTHZ_PORT="${HEALTHZ_PORT:-8080}"

VPN_STATE_FILE="${VPN_STATE_FILE:-/tmp/vpn_state.env}"
HEALTHZ_CACHE_FILE="${HEALTHZ_CACHE_FILE:-/tmp/healthz_geo_cache.env}"
INIT_RESOLV_CONF="/tmp/resolv.conf.init"

mkdir -p "$LOG_DIR" /dev/net
if [ ! -c /dev/net/tun ]; then
  mknod /dev/net/tun c 10 200 2>/dev/null || true
  chmod 600 /dev/net/tun 2>/dev/null || true
fi
touch "$OVPN_LOG" "$SS_LOG" "$SUPERVISOR_LOG"

if [ -f /etc/resolv.conf ]; then
  cp -f /etc/resolv.conf "$INIT_RESOLV_CONF"
fi

OVPN_PID=""
SS_PID=""
HTTP_PID=""
STOPPING=0
RECONNECT_COUNT=0
CONSECUTIVE_CONNECT_FAILS=0
LAST_CHOSEN_OVPN=""
LAST_CN_EXIT_IP=""
SAME_CN_IP_STREAK=0
CONNECTED_TUN_IP=""

log() {
  local level="$1"
  shift
  local ts
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  local line="[${ts}] [${level}] $*"
  printf '%s\n' "$line" | tee -a "$SUPERVISOR_LOG"
}

write_vpn_state() {
  local state="$1"
  local reason="${2:-}"
  local tmp_state
  tmp_state=$(mktemp /tmp/vpn_state.XXXXXX)
  cat > "$tmp_state" <<EOF
VPN_STATE="${state}"
RECONNECT_COUNT=${RECONNECT_COUNT}
LAST_REASON="${reason}"
OVPN_PID="${OVPN_PID:-}"
SS_PID="${SS_PID:-}"
UPDATED_AT=$(date +%s)
EOF
  mv -f "$tmp_state" "$VPN_STATE_FILE" 2>/dev/null || rm -f "$tmp_state"
}

json_field() {
  local json="$1" key="$2"
  printf '%s' "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_bool_or_raw() {
  local json="$1" key="$2"
  printf '%s' "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\([^,}]*\).*/\1/p" | head -n 1 | tr -d ' "'
}

sleep_interruptible() {
  local secs="$1"
  local i=0
  while [ "$i" -lt "$secs" ] && [ "$STOPPING" -eq 0 ]; do
    sleep 1
    i=$((i + 1))
  done
}

restore_resolv_conf() {
  if [ -f "$INIT_RESOLV_CONF" ]; then
    if command -v resolvconf >/dev/null 2>&1; then
      resolvconf -d "${VPN_INTERFACE}.inet" >/dev/null 2>&1 || true
      resolvconf -d "${VPN_INTERFACE}.openvpn" >/dev/null 2>&1 || true
    fi
    cp -f "$INIT_RESOLV_CONF" /etc/resolv.conf 2>/dev/null || true
  fi
}

start_ssserver() {
  if [ -n "$SS_PID" ] && kill -0 "$SS_PID" 2>/dev/null; then
    return 0
  fi
  if [ ! -f "$SS_CONFIG" ]; then
    log "ERROR" "Shadowsocks config not found at ${SS_CONFIG}"
    return 1
  fi
  local ss_args=(-c "$SS_CONFIG")
  if [ "$SS_BIND_INTERFACE" = "true" ] && [ -n "$VPN_INTERFACE" ] && [ "$VPN_INTERFACE" != "auto" ]; then
    ss_args+=(--outbound-bind-interface "$VPN_INTERFACE")
  fi
  log "INFO" "Starting ssserver (${ss_args[*]})"
  ssserver "${ss_args[@]}" >> "$SS_LOG" 2>&1 &
  SS_PID=$!
}

start_healthz_http() {
  [ "$HEALTHZ_HTTP_ENABLE" != "true" ] && return 0
  if [ -n "$HTTP_PID" ] && kill -0 "$HTTP_PID" 2>/dev/null; then
    return 0
  fi
  log "INFO" "Starting HTTP /healthz server on ${HEALTHZ_HTTP_ADDR}:${HEALTHZ_PORT} (default mode=${HEALTHZ_MODE})"
  socat "TCP-LISTEN:${HEALTHZ_PORT},bind=${HEALTHZ_HTTP_ADDR},reuseaddr,fork" EXEC:/usr/local/bin/healthz-http.sh >> "$SUPERVISOR_LOG" 2>&1 &
  HTTP_PID=$!
}

pick_ovpn_config() {
  if [ "$OPENVPN_RANDOM_CONFIG" != "true" ] && [ -f "$OPENVPN_CONFIG" ]; then
    printf '%s' "$OPENVPN_CONFIG"
    return 0
  fi

  local files=()
  while IFS= read -r f; do
    [ -n "$f" ] && files+=("$f")
  done < <(find "$OPENVPN_CONF_DIR" -maxdepth 1 -type f -name '*.ovpn' 2>/dev/null | sort)

  local count="${#files[@]}"
  if [ "$count" -eq 0 ]; then
    printf '%s' "$OPENVPN_CONFIG"
    return 1
  elif [ "$count" -eq 1 ]; then
    printf '%s' "${files[0]}"
    return 0
  fi

  # Pick a random .ovpn file, preferring one different from LAST_CHOSEN_OVPN
  local idx chosen attempts=0
  while [ "$attempts" -lt 5 ]; do
    idx=$((RANDOM % count))
    chosen="${files[$idx]}"
    if [ "$chosen" != "$LAST_CHOSEN_OVPN" ]; then
      break
    fi
    attempts=$((attempts + 1))
  done
  printf '%s' "$chosen"
}

stop_openvpn() {
  rm -f "$HEALTHZ_CACHE_FILE"
  if [ -n "$OVPN_PID" ] && kill -0 "$OVPN_PID" 2>/dev/null; then
    log "INFO" "Stopping OpenVPN (pid=${OVPN_PID})..."
    kill -TERM "$OVPN_PID" 2>/dev/null || true
    local waited=0
    while kill -0 "$OVPN_PID" 2>/dev/null && [ "$waited" -lt 8 ]; do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$OVPN_PID" 2>/dev/null; then
      log "WARN" "OpenVPN did not exit within 8s, sending SIGKILL"
      kill -KILL "$OVPN_PID" 2>/dev/null || true
    fi
    wait "$OVPN_PID" 2>/dev/null || true
  fi
  pkill -x openvpn 2>/dev/null || true
  OVPN_PID=""
  restore_resolv_conf
}

cleanup() {
  STOPPING=1
  log "INFO" "Received termination signal, shutting down services..."
  write_vpn_state "stopping" "container_shutdown"
  stop_openvpn
  if [ -n "$HTTP_PID" ] && kill -0 "$HTTP_PID" 2>/dev/null; then
    kill -TERM "$HTTP_PID" 2>/dev/null || true
  fi
  if [ -n "$SS_PID" ] && kill -0 "$SS_PID" 2>/dev/null; then
    kill -TERM "$SS_PID" 2>/dev/null || true
  fi
  exit 0
}

trap cleanup SIGTERM SIGINT

is_tun_iface_up() {
  local iface="$1"
  if [ -r "/sys/class/net/${iface}/flags" ]; then
    local flags
    flags=$(cat "/sys/class/net/${iface}/flags" 2>/dev/null || printf '0x0')
    [ $(( flags & 0x1 )) -ne 0 ]
    return $?
  fi
  local link_out
  link_out=$(ip link show dev "$iface" 2>/dev/null || true)
  case "$link_out" in
    *"<"*UP*">"*) return 0 ;;
    *) return 1 ;;
  esac
}

wait_for_tun_up() {
  local elapsed=0
  while [ "$elapsed" -lt "$OPENVPN_CONNECT_TIMEOUT" ] && [ "$STOPPING" -eq 0 ]; do
    if [ -n "$OVPN_PID" ] && ! kill -0 "$OVPN_PID" 2>/dev/null; then
      log "ERROR" "OpenVPN process exited prematurely during connection setup"
      return 1
    fi

    local iface="$VPN_INTERFACE"
    if [ "$iface" = "auto" ]; then
      iface=$(ip -o -4 addr show up 2>/dev/null | awk '{print $2}' | grep -E '^tun[0-9]+' | head -n 1 || true)
    fi

    if [ -n "$iface" ] && is_tun_iface_up "$iface"; then
      local tip
      tip=$(ip -o -4 addr show dev "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
      if [ -n "$tip" ]; then
        CONNECTED_TUN_IP="$tip"
        log "INFO" "VPN tunnel ${iface} is UP with internal IP ${tip} (took ${elapsed}s)"
        return 0
      fi
    fi

    sleep 1
    elapsed=$((elapsed + 1))
  done

  log "ERROR" "Timed out waiting ${OPENVPN_CONNECT_TIMEOUT}s for VPN interface (${VPN_INTERFACE}) to come up"
  return 1
}

run_post_connect_check() {
  [ "$POST_CONNECT_CHECK" != "true" ] && return 0

  local check_mode="${POST_CONNECT_HEALTHZ_MODE:-$HEALTHZ_MODE}"
  if [ "$check_mode" = "off" ] || [ "$check_mode" = "none" ] || [ "$check_mode" = "process" ]; then
    return 0
  fi

  write_vpn_state "verifying" "post_connect_check"
  if [ "${POST_CONNECT_SETTLE_DELAY:-0}" -gt 0 ]; then
    sleep_interruptible "$POST_CONNECT_SETTLE_DELAY"
  fi

  local attempt=1
  local max_tries=$((POST_CONNECT_RETRIES + 1))
  [ "$max_tries" -lt 1 ] && max_tries=1

  while [ "$attempt" -le "$max_tries" ] && [ "$STOPPING" -eq 0 ]; do
    local res rc status reason exit_ip pub_cc google_cc sent_cn detail
    res=$(/usr/local/bin/healthz --mode "$check_mode" --fresh --ignore-state --json 2>/dev/null)
    rc=$?
    status=$(json_field "$res" "status")
    reason=$(json_field "$res" "reason")
    exit_ip=$(json_field "$res" "exit_ip")
    pub_cc=$(json_field "$res" "public_country")
    google_cc=$(json_field "$res" "google_country")
    sent_cn=$(json_bool_or_raw "$res" "sent_to_cn")
    detail=$(json_field "$res" "detail")

    if [ "$rc" -eq 0 ] && [ "$status" = "healthy" ]; then
      SAME_CN_IP_STREAK=0
      LAST_CN_EXIT_IP=""
      log "INFO" "Post-connect healthz PASSED (mode=${check_mode}): exit_ip=${exit_ip:-unknown}, public_country=${pub_cc:-unknown}, google_country=${google_cc:-unknown}"
      return 0
    fi

    # Definitive GeoIP / Sent-to-CN ("送中") or region restriction verdict: do not waste retries on the same tunnel
    case "$reason" in
      google_sent_to_cn|google_region_blocked|google_region_not_allowed|gemini_unavailable|google_captcha)
        log "WARN" "Post-connect healthz FAILED [${reason}]: exit_ip=${exit_ip:-unknown}, public_country=${pub_cc:-unknown}, google_country=${google_cc:-unknown}, sent_to_cn=${sent_cn:-false} (${detail})"
        if [ -n "$exit_ip" ] && [ "$exit_ip" = "$LAST_CN_EXIT_IP" ]; then
          SAME_CN_IP_STREAK=$((SAME_CN_IP_STREAK + 1))
          if [ "$SAME_CN_IP_STREAK" -ge 2 ]; then
            log "WARN" "Assigned the same unhealthy exit IP (${exit_ip}) $((SAME_CN_IP_STREAK + 1)) times in a row. Tip: use a multi-remote country .ovpn profile or place multiple .ovpn files in ${OPENVPN_CONF_DIR} with OPENVPN_RANDOM_CONFIG=true."
          fi
        else
          LAST_CN_EXIT_IP="$exit_ip"
          SAME_CN_IP_STREAK=0
        fi
        LAST_FAIL_REASON="$reason"
        return 1
        ;;
    esac

    log "WARN" "Post-connect healthz attempt ${attempt}/${max_tries} failed (${reason}): ${detail}"
    if [ "$attempt" -lt "$max_tries" ]; then
      sleep_interruptible 2
    fi
    attempt=$((attempt + 1))
  done

  LAST_FAIL_REASON="${LAST_FAIL_REASON:-post_connect_failed}"
  return 1
}

compute_backoff_delay() {
  local fails="$1"
  local delay="$RECONNECT_DELAY"
  local step=1
  while [ "$step" -lt "$fails" ] && [ "$delay" -lt "$RECONNECT_MAX_DELAY" ]; do
    delay=$((delay * 2))
    step=$((step + 1))
  done
  if [ "$delay" -gt "$RECONNECT_MAX_DELAY" ]; then
    delay="$RECONNECT_MAX_DELAY"
  fi
  printf '%s' "$delay"
}

write_vpn_state "starting" "init"
log "INFO" "Starting proton-openvpn-ss supervisor (HEALTHZ_MODE=${HEALTHZ_MODE}, AUTO_RECONNECT=${AUTO_RECONNECT}, SS_BIND_INTERFACE=${SS_BIND_INTERFACE})"

start_ssserver
start_healthz_http

LAST_FAIL_REASON=""

while [ "$STOPPING" -eq 0 ]; do
  if [ "$MAX_RECONNECT_ATTEMPTS" -gt 0 ] && [ "$CONSECUTIVE_CONNECT_FAILS" -ge "$MAX_RECONNECT_ATTEMPTS" ]; then
    log "ERROR" "Reached MAX_RECONNECT_ATTEMPTS (${MAX_RECONNECT_ATTEMPTS}), exiting container"
    cleanup
  fi

  CHOSEN_OVPN=$(pick_ovpn_config)
  if [ ! -f "$CHOSEN_OVPN" ]; then
    log "ERROR" "OpenVPN config file not found: ${CHOSEN_OVPN}"
    write_vpn_state "reconnecting" "openvpn_config_missing"
    sleep_interruptible 10
    continue
  fi
  LAST_CHOSEN_OVPN="$CHOSEN_OVPN"

  if [ "$RECONNECT_COUNT" -gt 0 ]; then
    write_vpn_state "reconnecting" "${LAST_FAIL_REASON:-reconnect}"
  else
    write_vpn_state "connecting" "initial_connect"
  fi

  OVPN_ARGS=(--config "$CHOSEN_OVPN")
  if [ -f "$OPENVPN_AUTH_FILE" ]; then
    OVPN_ARGS+=(--auth-user-pass "$OPENVPN_AUTH_FILE")
  fi
  if [ "$OPENVPN_REMOTE_RANDOM" = "true" ]; then
    OVPN_ARGS+=(--remote-random)
  fi
  if [ -n "$OPENVPN_EXTRA_ARGS" ]; then
    # shellcheck disable=SC2206
    EXTRA_ARR=($OPENVPN_EXTRA_ARGS)
    OVPN_ARGS+=("${EXTRA_ARR[@]}")
  fi

  log "INFO" "Launching OpenVPN (attempt #$((RECONNECT_COUNT + 1)), config=${CHOSEN_OVPN})..."
  openvpn "${OVPN_ARGS[@]}" >> "$OVPN_LOG" 2>&1 &
  OVPN_PID=$!

  if ! wait_for_tun_up; then
    LAST_FAIL_REASON="tun_connect_timeout"
    CONSECUTIVE_CONNECT_FAILS=$((CONSECUTIVE_CONNECT_FAILS + 1))
    RECONNECT_COUNT=$((RECONNECT_COUNT + 1))
    stop_openvpn
    BACKOFF=$(compute_backoff_delay "$CONSECUTIVE_CONNECT_FAILS")
    log "WARN" "VPN connection attempt failed (${LAST_FAIL_REASON}), retrying in ${BACKOFF}s..."
    write_vpn_state "reconnecting" "$LAST_FAIL_REASON"
    sleep_interruptible "$BACKOFF"
    continue
  fi

  # Ensure ssserver and HTTP healthz are running before post-connect check (healthz checks ssserver process)
  start_ssserver
  start_healthz_http

  if ! run_post_connect_check; then
    if [ "$AUTO_RECONNECT" = "true" ]; then
      CONSECUTIVE_CONNECT_FAILS=$((CONSECUTIVE_CONNECT_FAILS + 1))
      RECONNECT_COUNT=$((RECONNECT_COUNT + 1))
      stop_openvpn
      BACKOFF=$(compute_backoff_delay "$CONSECUTIVE_CONNECT_FAILS")
      log "WARN" "Auto-reconnecting OpenVPN in ${BACKOFF}s due to unhealthy post-connect check (${LAST_FAIL_REASON})..."
      write_vpn_state "reconnecting" "$LAST_FAIL_REASON"
      sleep_interruptible "$BACKOFF"
      continue
    else
      log "WARN" "Post-connect check failed (${LAST_FAIL_REASON}), but AUTO_RECONNECT=false; keeping current VPN connection"
    fi
  fi

  # Tunnel verified healthy!
  CONSECUTIVE_CONNECT_FAILS=0
  write_vpn_state "connected" "ok"
  RUNTIME_FAILS=0

  # Active connection monitoring loop
  while [ "$STOPPING" -eq 0 ]; do
    sleep_interruptible "$HEALTHZ_CHECK_INTERVAL"
    [ "$STOPPING" -ne 0 ] && break

    # Keep auxiliary daemons alive
    start_ssserver
    start_healthz_http

    if ! kill -0 "$OVPN_PID" 2>/dev/null; then
      LAST_FAIL_REASON="openvpn_exited"
      log "WARN" "OpenVPN process exited unexpectedly"
      break
    fi

    MON_ARGS=(--mode "$HEALTHZ_MODE" --ignore-state --json)
    if [ "$RUNTIME_FAILS" -gt 0 ]; then
      MON_ARGS+=(--fresh)
    fi

    RES_MON=$(/usr/local/bin/healthz "${MON_ARGS[@]}" 2>/dev/null)
    RC_MON=$?
    if [ "$RC_MON" -eq 0 ]; then
      CUR_TUN_IP=$(json_field "$RES_MON" "tun_ip")
      if [ -n "$CUR_TUN_IP" ] && [ -n "$CONNECTED_TUN_IP" ] && [ "$CUR_TUN_IP" != "$CONNECTED_TUN_IP" ]; then
        CONNECTED_TUN_IP="$CUR_TUN_IP"
        RES_MON=$(/usr/local/bin/healthz --mode "$HEALTHZ_MODE" --fresh --ignore-state --json 2>/dev/null)
        RC_MON=$?
        if [ "$RC_MON" -eq 0 ]; then
          log "INFO" "VPN tunnel IP changed to ${CUR_TUN_IP}, re-verified healthy (exit_ip=$(json_field "$RES_MON" "exit_ip"), google_country=$(json_field "$RES_MON" "google_country"))"
          RUNTIME_FAILS=0
          continue
        fi
      else
        [ -n "$CUR_TUN_IP" ] && CONNECTED_TUN_IP="$CUR_TUN_IP"
        if [ "$RUNTIME_FAILS" -gt 0 ]; then
          log "INFO" "Runtime healthz recovered (tun_ip=${CUR_TUN_IP:-unknown}, exit_ip=$(json_field "$RES_MON" "exit_ip"), google_country=$(json_field "$RES_MON" "google_country"))"
        fi
        RUNTIME_FAILS=0
        continue
      fi
    fi

    RUNTIME_FAILS=$((RUNTIME_FAILS + 1))
    MON_REASON=$(json_field "$RES_MON" "reason")
    MON_DETAIL=$(json_field "$RES_MON" "detail")
    log "WARN" "Runtime healthz check failed (${RUNTIME_FAILS}/${HEALTHZ_FAIL_THRESHOLD}) [${MON_REASON}]: ${MON_DETAIL}"

    # Immediate reconnect if Google classifies IP as CN ("送中") during runtime (e.g. after OpenVPN internal ping-restart)
    if [ "$MON_REASON" = "google_sent_to_cn" ] && [ "$AUTO_RECONNECT" = "true" ]; then
      LAST_FAIL_REASON="$MON_REASON"
      log "WARN" "Detected sent-to-CN IP during runtime, triggering immediate OpenVPN auto-reconnect..."
      break
    fi

    if [ "$RUNTIME_FAILS" -ge "$HEALTHZ_FAIL_THRESHOLD" ]; then
      if [ "$AUTO_RECONNECT" = "true" ]; then
        LAST_FAIL_REASON="${MON_REASON:-runtime_unhealthy}"
        log "WARN" "Unhealthy threshold reached (${RUNTIME_FAILS}/${HEALTHZ_FAIL_THRESHOLD}), triggering OpenVPN auto-reconnect..."
        break
      else
        log "WARN" "Unhealthy threshold reached, but AUTO_RECONNECT=false; staying connected"
      fi
    fi
  done

  [ "$STOPPING" -ne 0 ] && break

  if [ "$AUTO_RECONNECT" != "true" ]; then
    log "ERROR" "OpenVPN exited and AUTO_RECONNECT=false, exiting container"
    stop_openvpn
    exit 1
  fi

  RECONNECT_COUNT=$((RECONNECT_COUNT + 1))
  stop_openvpn
  write_vpn_state "reconnecting" "${LAST_FAIL_REASON:-reconnect}"
  log "INFO" "Reconnecting OpenVPN in ${RECONNECT_DELAY}s..."
  sleep_interruptible "$RECONNECT_DELAY"
done
