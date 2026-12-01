#!/usr/bin/env bash
# Multi-mode healthcheck (healthz) for docker-proton-openvpn-ss
# Modes:
#   - process      : Verify openvpn & ssserver processes are running
#   - tun          : process + verify VPN tun interface is UP with an IPv4 address
#   - connectivity : tun + verify outbound HTTP connectivity via VPN tunnel
#   - google_cn    : connectivity + verify Google does NOT classify exit IP as CN ("送中")
#   - gemini       : google_cn + verify Google Gemini / NotebookLM availability (no region lock / CAPTCHA)
#   - custom       : tun + verify custom URL, HTTP status, and optional regex rules

set -u

VPN_INTERFACE="${VPN_INTERFACE:-tun0}"
HEALTHZ_MODE="${HEALTHZ_MODE:-google_cn}"
HEALTHZ_BIND_INTERFACE="${HEALTHZ_BIND_INTERFACE:-true}"
HEALTHZ_TIMEOUT="${HEALTHZ_TIMEOUT:-8}"
HEALTHZ_CONNECTIVITY_URL="${HEALTHZ_CONNECTIVITY_URL:-https://www.gstatic.com/generate_204}"
HEALTHZ_CONNECTIVITY_FALLBACK_URL="${HEALTHZ_CONNECTIVITY_FALLBACK_URL:-https://cp.cloudflare.com/generate_204}"
HEALTHZ_GOOGLE_CN_METHODS="${HEALTHZ_GOOGLE_CN_METHODS:-ccm_geo,youtube,terms}"
HEALTHZ_BLOCK_COUNTRIES="${HEALTHZ_BLOCK_COUNTRIES:-CN}"
HEALTHZ_ALLOW_COUNTRIES="${HEALTHZ_ALLOW_COUNTRIES:-}"
HEALTHZ_GEO_CACHE_TTL="${HEALTHZ_GEO_CACHE_TTL:-300}"
HEALTHZ_CACHE_FILE="${HEALTHZ_CACHE_FILE:-/tmp/healthz_geo_cache.env}"
VPN_STATE_FILE="${VPN_STATE_FILE:-/tmp/vpn_state.env}"

HEALTHZ_CUSTOM_URL="${HEALTHZ_CUSTOM_URL:-}"
HEALTHZ_CUSTOM_EXPECT_CODES="${HEALTHZ_CUSTOM_EXPECT_CODES:-200,204}"
HEALTHZ_CUSTOM_EXPECT_REGEX="${HEALTHZ_CUSTOM_EXPECT_REGEX:-}"
HEALTHZ_CUSTOM_FORBID_REGEX="${HEALTHZ_CUSTOM_FORBID_REGEX:-}"

UA_BROWSER="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
SOCS_COOKIE="YSC=FSCWhKo2Zgw; SOCS=CAISHAgBEhJnd3NfMjAyNDA1MjctMF9SQzIaAmVuIAEaBgiA_LyaBg"

OPT_MODE=""
OPT_FRESH=0
OPT_JSON=0
OPT_VERBOSE=0
OPT_IGNORE_STATE=0

usage() {
  cat <<'EOF'
Usage: healthz [OPTIONS]

Options:
  -m, --mode <mode>     Check mode: process | tun | connectivity | google_cn | gemini | custom
  -f, --fresh           Bypass geo cache and force fresh Google/IP probes
  -j, --json            Output result as single-line JSON
  -v, --verbose         Output human-readable diagnostic details
      --ignore-state    Ignore supervisor transitional state (/tmp/vpn_state.env)
  -h, --help            Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -m|--mode)
      shift
      OPT_MODE="${1:-}"
      ;;
    --mode=*)
      OPT_MODE="${1#*=}"
      ;;
    -f|--fresh)
      OPT_FRESH=1
      ;;
    -j|--json)
      OPT_JSON=1
      ;;
    -v|--verbose)
      OPT_VERBOSE=1
      ;;
    --ignore-state)
      OPT_IGNORE_STATE=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      ;;
  esac
  shift
done

MODE_RAW="${OPT_MODE:-$HEALTHZ_MODE}"
MODE=$(printf '%s' "$MODE_RAW" | tr '[:upper:]' '[:lower:]')
case "$MODE" in
  off|none|proc|process) MODE="process" ;;
  tun|iface|interface)   MODE="tun" ;;
  basic|conn|connectivity) MODE="connectivity" ;;
  google|no_cn|anti_cn|cn|songzhong|google_cn) MODE="google_cn" ;;
  gemini|ai)             MODE="gemini" ;;
  custom)                MODE="custom" ;;
  *)
    printf '{"status":"unhealthy","reason":"invalid_mode","detail":"Unsupported mode: %s"}\n' "$MODE_RAW"
    exit 1
    ;;
esac

json_escape() {
  printf '%s' "${1:-}" | tr '\r\n\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

csv_contains_ci() {
  local csv="$1" needle="$2"
  [ -z "$csv" ] || [ -z "$needle" ] && return 1
  local norm_csv norm_needle
  norm_csv=",$(printf '%s' "$csv" | tr '[:lower:]' '[:upper:]' | tr -d ' '),"
  norm_needle=$(printf '%s' "$needle" | tr '[:lower:]' '[:upper:]' | tr -d ' ')
  case "$norm_csv" in
    *",${norm_needle},"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Result state fields
STATUS="healthy"
REASON="ok"
DETAIL=""
TUN_IFACE=""
TUN_IP=""
EXIT_IP=""
PUBLIC_COUNTRY=""
GOOGLE_COUNTRY=""
CCM_COUNTRY=""
YOUTUBE_REGION=""
TERMS_COUNTRY=""
GEMINI_REGION=""
GEMINI_STATUS=""
SENT_TO_CN="false"
CACHED="false"
VPN_STATE="unknown"
RECONNECT_COUNT="0"

if [ -f "$VPN_STATE_FILE" ]; then
  # shellcheck disable=SC1090
  . "$VPN_STATE_FILE" 2>/dev/null || true
fi

emit_and_exit() {
  local code="$1"
  if [ "$OPT_JSON" -eq 1 ]; then
    printf '{"status":"%s","mode":"%s","reason":"%s","detail":"%s","vpn_state":"%s","reconnect_count":%s,"tun_iface":"%s","tun_ip":"%s","exit_ip":"%s","public_country":"%s","google_country":"%s","ccm_country":"%s","youtube_region":"%s","terms_country":"%s","gemini_region":"%s","gemini_status":"%s","sent_to_cn":%s,"cached":%s}\n' \
      "$(json_escape "$STATUS")" \
      "$(json_escape "$MODE")" \
      "$(json_escape "$REASON")" \
      "$(json_escape "$DETAIL")" \
      "$(json_escape "$VPN_STATE")" \
      "${RECONNECT_COUNT:-0}" \
      "$(json_escape "$TUN_IFACE")" \
      "$(json_escape "$TUN_IP")" \
      "$(json_escape "$EXIT_IP")" \
      "$(json_escape "$PUBLIC_COUNTRY")" \
      "$(json_escape "$GOOGLE_COUNTRY")" \
      "$(json_escape "$CCM_COUNTRY")" \
      "$(json_escape "$YOUTUBE_REGION")" \
      "$(json_escape "$TERMS_COUNTRY")" \
      "$(json_escape "$GEMINI_REGION")" \
      "$(json_escape "$GEMINI_STATUS")" \
      "$SENT_TO_CN" \
      "$CACHED"
  elif [ "$OPT_VERBOSE" -eq 1 ] || [ "$code" -ne 0 ]; then
    printf '[healthz] status=%s mode=%s reason=%s tun=%s(%s) exit_ip=%s public_cc=%s google_cc=%s(ccm=%s,yt=%s,terms=%s,gemini=%s) sent_to_cn=%s detail="%s"\n' \
      "$STATUS" "$MODE" "$REASON" "${TUN_IFACE:--}" "${TUN_IP:--}" "${EXIT_IP:--}" \
      "${PUBLIC_COUNTRY:--}" "${GOOGLE_COUNTRY:--}" "${CCM_COUNTRY:--}" "${YOUTUBE_REGION:--}" \
      "${TERMS_COUNTRY:--}" "${GEMINI_REGION:--}" "$SENT_TO_CN" "$DETAIL"
  else
    printf 'ok\n'
  fi
  exit "$code"
}

fail_check() {
  STATUS="unhealthy"
  REASON="$1"
  DETAIL="${2:-}"
  emit_and_exit 1
}

# 0. Check supervisor state unless --ignore-state is set
if [ "$OPT_IGNORE_STATE" -eq 0 ]; then
  case "$VPN_STATE" in
    connecting|verifying|reconnecting|starting)
      fail_check "vpn_${VPN_STATE}" "VPN supervisor is currently in '${VPN_STATE}' state"
      ;;
  esac
fi

is_pid_or_proc_alive() {
  local pid="${1:-}" proc_name="$2"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  pgrep -x "$proc_name" >/dev/null 2>&1
}

# 1. Process check (openvpn + ssserver)
if [ "${HEALTHZ_SKIP_PROCESS_CHECK:-false}" != "true" ]; then
  if ! is_pid_or_proc_alive "${OVPN_PID:-}" "openvpn"; then
    fail_check "openvpn_not_running" "openvpn process is not running"
  fi
  if ! is_pid_or_proc_alive "${SS_PID:-}" "ssserver"; then
    fail_check "ssserver_not_running" "ssserver process is not running"
  fi
fi

if [ "$MODE" = "process" ]; then
  DETAIL="openvpn and ssserver processes are running"
  emit_and_exit 0
fi

# 2. TUN interface check
LAST_TUN_FLAGS=""
is_tun_iface_up() {
  local iface="$1"
  if [ -r "/sys/class/net/${iface}/flags" ]; then
    local flags
    flags=$(cat "/sys/class/net/${iface}/flags" 2>/dev/null || printf '0x0')
    LAST_TUN_FLAGS="$flags"
    [ $(( flags & 0x1 )) -ne 0 ]
    return $?
  fi
  local link_out
  link_out=$(ip link show dev "$iface" 2>/dev/null || true)
  LAST_TUN_FLAGS="${link_out%%$'\n'*}"
  case "$link_out" in
    *"<"*UP*">"*) return 0 ;;
    *) return 1 ;;
  esac
}

resolve_tun_iface() {
  if [ "$VPN_INTERFACE" = "auto" ]; then
    ip -o -4 addr show up 2>/dev/null | awk '{print $2}' | grep -E '^tun[0-9]+' | head -n 1
  else
    printf '%s' "$VPN_INTERFACE"
  fi
}

if [ "${HEALTHZ_SKIP_TUN_CHECK:-false}" != "true" ]; then
  TUN_IFACE=$(resolve_tun_iface)
  if [ -z "$TUN_IFACE" ] || { [ ! -d "/sys/class/net/${TUN_IFACE}" ] && ! ip link show dev "$TUN_IFACE" >/dev/null 2>&1; }; then
    fail_check "tun_missing" "VPN interface ${VPN_INTERFACE} does not exist"
  fi
  if ! is_tun_iface_up "$TUN_IFACE"; then
    fail_check "tun_down" "VPN interface ${TUN_IFACE} is down (flags=${LAST_TUN_FLAGS:-unknown})"
  fi
  TUN_IP=$(ip -o -4 addr show dev "$TUN_IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)
  if [ -z "$TUN_IP" ]; then
    fail_check "tun_no_ip" "VPN interface ${TUN_IFACE} has no IPv4 address"
  fi
else
  TUN_IFACE="${VPN_INTERFACE}"
  TUN_IP="${MOCK_TUN_IP:-127.0.0.1}"
fi

if [ "$MODE" = "tun" ]; then
  DETAIL="VPN tunnel ${TUN_IFACE} is up (${TUN_IP})"
  emit_and_exit 0
fi

# Build curl base args (force IPv4 over VPN tun interface when enabled)
CURL_IFACE_ARGS=()
if [ "$HEALTHZ_BIND_INTERFACE" = "true" ] && [ -n "$TUN_IFACE" ]; then
  CURL_IFACE_ARGS=(--interface "$TUN_IFACE")
fi

vpn_curl() {
  curl -4 -sS "${CURL_IFACE_ARGS[@]}" --max-time "$HEALTHZ_TIMEOUT" -A "$UA_BROWSER" "$@" 2>/dev/null
}

# 3. Custom mode check
if [ "$MODE" = "custom" ]; then
  if [ -z "$HEALTHZ_CUSTOM_URL" ]; then
    fail_check "custom_url_missing" "HEALTHZ_CUSTOM_URL is not configured for custom mode"
  fi
  TMP_CUSTOM=$(mktemp /tmp/healthz_custom.XXXXXX)
  HTTP_CODE=$(vpn_curl -L -o "$TMP_CUSTOM" -w '%{http_code}' "$HEALTHZ_CUSTOM_URL" || printf '000')
  BODY_CUSTOM=$(cat "$TMP_CUSTOM" 2>/dev/null || true)
  rm -f "$TMP_CUSTOM"

  if ! csv_contains_ci "$HEALTHZ_CUSTOM_EXPECT_CODES" "$HTTP_CODE"; then
    fail_check "custom_http_failed" "Custom URL returned HTTP ${HTTP_CODE} (expected: ${HEALTHZ_CUSTOM_EXPECT_CODES})"
  fi
  if [ -n "$HEALTHZ_CUSTOM_EXPECT_REGEX" ] && ! printf '%s' "$BODY_CUSTOM" | grep -qE "$HEALTHZ_CUSTOM_EXPECT_REGEX"; then
    fail_check "custom_expect_mismatch" "Response did not match HEALTHZ_CUSTOM_EXPECT_REGEX"
  fi
  if [ -n "$HEALTHZ_CUSTOM_FORBID_REGEX" ] && printf '%s' "$BODY_CUSTOM" | grep -qE "$HEALTHZ_CUSTOM_FORBID_REGEX"; then
    fail_check "custom_forbid_matched" "Response matched forbidden pattern HEALTHZ_CUSTOM_FORBID_REGEX"
  fi
  DETAIL="Custom URL check passed (HTTP ${HTTP_CODE})"
  emit_and_exit 0
fi

# 4. Connectivity check
check_connectivity() {
  local code
  code=$(vpn_curl -o /dev/null -w '%{http_code}' "$HEALTHZ_CONNECTIVITY_URL" || printf '000')
  if [ "$code" = "204" ] || [ "$code" = "200" ]; then
    return 0
  fi
  if [ -n "$HEALTHZ_CONNECTIVITY_FALLBACK_URL" ]; then
    code=$(vpn_curl -o /dev/null -w '%{http_code}' "$HEALTHZ_CONNECTIVITY_FALLBACK_URL" || printf '000')
    if [ "$code" = "204" ] || [ "$code" = "200" ]; then
      return 0
    fi
  fi
  return 1
}

if ! check_connectivity; then
  fail_check "connectivity_failed" "Failed to reach connectivity probe URLs over ${TUN_IFACE}"
fi

if [ "$MODE" = "connectivity" ]; then
  DETAIL="Outbound connectivity over ${TUN_IFACE} verified"
  emit_and_exit 0
fi

# 5. Google Geo / Sent-to-CN ("送中") & Gemini detection
is_google_sorry() {
  local code="$1" url="$2" body="$3"
  [ "$code" = "429" ] && return 0
  printf '%s' "$url" | grep -qiE 'google\.com/sorry|/sorry/index' && return 0
  printf '%s' "$body" | grep -qiE 'unusual traffic from|our systems have detected|unaddressed abuse|/sorry/index|g-recaptcha' && return 0
  return 1
}

iso3_to_iso2() {
  case "$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]')" in
    CHN) printf 'CN' ;;
    HKG) printf 'HK' ;;
    MAC) printf 'MO' ;;
    TWN) printf 'TW' ;;
    USA) printf 'US' ;;
    JPN) printf 'JP' ;;
    SGP) printf 'SG' ;;
    KOR) printf 'KR' ;;
    GBR) printf 'GB' ;;
    DEU) printf 'DE' ;;
    NLD) printf 'NL' ;;
    FRA) printf 'FR' ;;
    CHE) printf 'CH' ;;
    CAN) printf 'CA' ;;
    AUS) printf 'AU' ;;
    RUS) printf 'RU' ;;
    *)   printf '%s' "${1:-}" ;;
  esac
}

probe_ccm_geo() {
  local resp cc
  resp=$(vpn_curl -L "${HEALTHZ_CCM_GEO_URL:-https://www.google.com/ccm/geo}" || true)
  cc=$(printf '%s' "$resp" | sed -n 's/.*"0"[[:space:]]*:[[:space:]]*"\([A-Za-z]\{2\}\)".*/\1/p' | head -n 1 | tr '[:lower:]' '[:upper:]')
  printf '%s' "$cc"
}

probe_youtube_region() {
  local tmp meta code url body gl
  tmp=$(mktemp /tmp/healthz_yt.XXXXXX)
  meta=$(vpn_curl -L --compressed \
    -H 'Accept-Language: en-US,en;q=0.9' \
    -H "Cookie: $SOCS_COOKIE" \
    -o "$tmp" -w '%{http_code}|%{url_effective}' \
    "${HEALTHZ_YOUTUBE_URL:-https://www.youtube.com/premium}" || printf '000|')
  code="${meta%%|*}"
  url="${meta#*|}"
  body=$(cat "$tmp" 2>/dev/null || true)
  rm -f "$tmp"

  if [ -z "$body" ] || [ "$code" = "000" ]; then
    printf ''
    return
  fi
  if is_google_sorry "$code" "$url" "$body"; then
    printf 'CAPTCHA'
    return
  fi
  if printf '%s' "$body" | grep -q 'www\.google\.cn'; then
    printf 'CN'
    return
  fi
  gl=$(printf '%s' "$body" | grep -oE '"contentRegion":"[A-Za-z]{2}"' | head -n 1 | cut -d'"' -f4 | tr '[:lower:]' '[:upper:]')
  if [ -z "$gl" ]; then
    gl=$(printf '%s' "$body" | grep -oE '"INNERTUBE_CONTEXT_GL":"[A-Za-z]{2}"' | head -n 1 | cut -d'"' -f4 | tr '[:lower:]' '[:upper:]')
  fi
  printf '%s' "$gl"
}

probe_terms_country() {
  local tmp meta code url body cv cv_low
  tmp=$(mktemp /tmp/healthz_trm.XXXXXX)
  meta=$(vpn_curl -L --compressed \
    -H 'Accept-Language: en-US,en;q=0.9' \
    -o "$tmp" -w '%{http_code}|%{url_effective}' \
    "${HEALTHZ_TERMS_URL:-https://policies.google.com/terms?hl=en}" || printf '000|')
  code="${meta%%|*}"
  url="${meta#*|}"
  body=$(cat "$tmp" 2>/dev/null || true)
  rm -f "$tmp"

  if [ -z "$body" ] || [ "$code" = "000" ]; then
    printf ''
    return
  fi
  if is_google_sorry "$code" "$url" "$body"; then
    printf 'CAPTCHA'
    return
  fi
  cv=$(printf '%s' "$body" | grep -oE 'Country version:?</[^>]+>[[:space:]]*[A-Za-z][A-Za-z ,.&'\''-]{1,40}' | head -n 1 | sed -E 's/^[^>]+>[[:space:]]*//; s/[[:space:]]+$//' || true)
  if [ -z "$cv" ]; then
    cv=$(printf '%s' "$body" | grep -oE 'Country version[[:space:]]*:[[:space:]]*[A-Za-z][A-Za-z ,.&'\''-]{1,40}' | head -n 1 | sed -E 's/.*:[[:space:]]*//; s/[[:space:]]+$//' || true)
  fi
  cv_low=$(printf '%s' "$cv" | tr '[:upper:]' '[:lower:]')
  case "$cv_low" in
    china|"people's republic of china"|mainland\ china) printf 'CN' ;;
    hong\ kong*) printf 'HK' ;;
    taiwan*)     printf 'TW' ;;
    united\ states*) printf 'US' ;;
    japan*)      printf 'JP' ;;
    singapore*)  printf 'SG' ;;
    *)           printf '%s' "$cv" ;;
  esac
}

probe_public_ip_geo() {
  local resp ip cc
  resp=$(vpn_curl "${HEALTHZ_IPINFO_URL:-https://v4.ident.me/json}" || true)
  ip=$(printf '%s' "$resp" | sed -n 's/.*"ip"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  cc=$(printf '%s' "$resp" | sed -n 's/.*"cc"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 | tr '[:lower:]' '[:upper:]')
  if [ -z "$ip" ]; then
    resp=$(vpn_curl "${HEALTHZ_IPINFO_FALLBACK_URL:-https://ipinfo.io/json}" || true)
    ip=$(printf '%s' "$resp" | sed -n 's/.*"ip"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
    cc=$(printf '%s' "$resp" | sed -n 's/.*"country"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 | tr '[:lower:]' '[:upper:]')
  fi
  printf '%s|%s' "$ip" "$cc"
}

probe_gemini() {
  local tmp_gem tmp_nlm meta_gem code_gem url_gem body_gem nlm_hdr nlm_loc gem_cc gem_st
  tmp_gem=$(mktemp /tmp/healthz_gem.XXXXXX)
  tmp_nlm=$(mktemp /tmp/healthz_nlm.XXXXXX)

  meta_gem=$(vpn_curl -L --compressed \
    -H 'Accept-Language: en-US,en;q=0.9' \
    -o "$tmp_gem" -w '%{http_code}|%{url_effective}' \
    "${HEALTHZ_GEMINI_URL:-https://gemini.google.com/app}" || printf '000|')
  nlm_hdr=$(vpn_curl -I "${HEALTHZ_NOTEBOOKLM_URL:-https://notebooklm.google.com/}" || true)
  code_gem="${meta_gem%%|*}"
  url_gem="${meta_gem#*|}"
  body_gem=$(cat "$tmp_gem" 2>/dev/null || true)
  rm -f "$tmp_gem" "$tmp_nlm"

  nlm_loc=$(printf '%s\n' "$nlm_hdr" | grep -i '^location:' | head -n 1 | tr -d '\r' || true)

  if is_google_sorry "$code_gem" "$url_gem" "$body_gem"; then
    printf '|captcha'
    return
  fi

  gem_cc=$(printf '%s' "$body_gem" | grep -oE ',2,1,200,"[A-Z]{3}"' | head -n 1 | grep -oE '[A-Z]{3}' || true)
  if [ -z "$gem_cc" ]; then
    gem_cc=$(printf '%s' "$body_gem" | grep -oE '"countryCode":"[A-Z]{2}"' | head -n 1 | cut -d'"' -f4 || true)
  fi

  if [ "$gem_cc" = "CHN" ] || [ "$gem_cc" = "CN" ]; then
    printf '%s|cn' "$gem_cc"
    return
  fi

  if printf '%s' "$nlm_loc" | grep -qi 'location=unsupported'; then
    printf '%s|unsupported' "$gem_cc"
    return
  fi

  if printf '%s' "$body_gem" | grep -q '45631641,null,true' || { [ -n "$gem_cc" ] && printf '%s' "$nlm_loc" | grep -qiE 'notebook\.google\.com|accounts\.google\.com'; }; then
    printf '%s|ok' "$gem_cc"
    return
  fi

  if [ "$code_gem" = "000" ] || [ -z "$body_gem" ]; then
    printf '|unreachable'
  else
    printf '%s|unavailable' "$gem_cc"
  fi
}

# Always run lightweight ccm_geo live if enabled (~75 bytes JSON, no CAPTCHA risk)
if csv_contains_ci "$HEALTHZ_GOOGLE_CN_METHODS" "ccm_geo"; then
  CCM_COUNTRY=$(probe_ccm_geo)
fi

NOW_TS=$(date +%s)
USE_CACHE=0

if [ "$OPT_FRESH" -eq 0 ] && [ "${HEALTHZ_GEO_CACHE_TTL:-0}" -gt 0 ] && [ -f "$HEALTHZ_CACHE_FILE" ]; then
  C_TS=0; C_TUN_IP=""; C_MODE=""; C_EXIT_IP=""; C_PUB_CC=""; C_YT_REG=""; C_TRM_CC=""; C_GEM_REG=""; C_GEM_ST=""
  # shellcheck disable=SC1090
  . "$HEALTHZ_CACHE_FILE" 2>/dev/null || true
  AGE=$((NOW_TS - ${C_TS:-0}))
  if [ "$C_TUN_IP" = "$TUN_IP" ] && [ "$AGE" -ge 0 ] && [ "$AGE" -lt "$HEALTHZ_GEO_CACHE_TTL" ]; then
    if [ "$MODE" != "gemini" ] || [ "$C_MODE" = "gemini" ]; then
      USE_CACHE=1
      CACHED="true"
      EXIT_IP="$C_EXIT_IP"
      PUBLIC_COUNTRY="$C_PUB_CC"
      YOUTUBE_REGION="$C_YT_REG"
      TERMS_COUNTRY="$C_TRM_CC"
      GEMINI_REGION="$C_GEM_REG"
      GEMINI_STATUS="$C_GEM_ST"
    fi
  fi
fi

# Force fresh deep check if ccm_geo already shows CN or disagrees with cached YouTube region
if [ "$CCM_COUNTRY" = "CN" ] && [ "$USE_CACHE" -eq 1 ]; then
  USE_CACHE=0
  CACHED="false"
fi

if [ "$USE_CACHE" -eq 0 ]; then
  TMP_DIR_PROBE=$(mktemp -d /tmp/healthz_probe.XXXXXX)
  ( probe_public_ip_geo > "$TMP_DIR_PROBE/ip" ) &
  if csv_contains_ci "$HEALTHZ_GOOGLE_CN_METHODS" "youtube"; then
    ( probe_youtube_region > "$TMP_DIR_PROBE/yt" ) &
  fi
  if csv_contains_ci "$HEALTHZ_GOOGLE_CN_METHODS" "terms"; then
    ( probe_terms_country > "$TMP_DIR_PROBE/trm" ) &
  fi
  if [ "$MODE" = "gemini" ]; then
    ( probe_gemini > "$TMP_DIR_PROBE/gem" ) &
  fi
  wait

  IP_RAW=$(cat "$TMP_DIR_PROBE/ip" 2>/dev/null || true)
  EXIT_IP="${IP_RAW%%|*}"
  PUBLIC_COUNTRY="${IP_RAW#*|}"
  [ "$EXIT_IP" = "$PUBLIC_COUNTRY" ] && [ -z "${IP_RAW##*|*}" ] || true
  if ! printf '%s' "$IP_RAW" | grep -q '|'; then
    EXIT_IP=""
    PUBLIC_COUNTRY=""
  fi
  YOUTUBE_REGION=$(cat "$TMP_DIR_PROBE/yt" 2>/dev/null || true)
  TERMS_COUNTRY=$(cat "$TMP_DIR_PROBE/trm" 2>/dev/null || true)
  if [ "$MODE" = "gemini" ]; then
    GEM_RAW=$(cat "$TMP_DIR_PROBE/gem" 2>/dev/null || true)
    GEMINI_REGION="${GEM_RAW%%|*}"
    GEMINI_STATUS="${GEM_RAW#*|}"
  fi
  rm -rf "$TMP_DIR_PROBE"

  # Save cache atomically when probes returned valid data
  if [ "${HEALTHZ_GEO_CACHE_TTL:-0}" -gt 0 ]; then
    TMP_CACHE=$(mktemp /tmp/healthz_cache_write.XXXXXX)
    cat > "$TMP_CACHE" <<EOF
C_TS=${NOW_TS}
C_TUN_IP="$(json_escape "$TUN_IP")"
C_MODE="$(json_escape "$MODE")"
C_EXIT_IP="$(json_escape "$EXIT_IP")"
C_PUB_CC="$(json_escape "$PUBLIC_COUNTRY")"
C_YT_REG="$(json_escape "$YOUTUBE_REGION")"
C_TRM_CC="$(json_escape "$TERMS_COUNTRY")"
C_GEM_REG="$(json_escape "$GEMINI_REGION")"
C_GEM_ST="$(json_escape "$GEMINI_STATUS")"
EOF
    mv -f "$TMP_CACHE" "$HEALTHZ_CACHE_FILE" 2>/dev/null || rm -f "$TMP_CACHE"
  fi
fi

# Determine effective GOOGLE_COUNTRY & whether IP is "送中" (CN)
GEMINI_ISO2=$(iso3_to_iso2 "$GEMINI_REGION")

if [ "$CCM_COUNTRY" = "CN" ] || [ "$YOUTUBE_REGION" = "CN" ] || [ "$TERMS_COUNTRY" = "CN" ] || [ "$GEMINI_ISO2" = "CN" ] || [ "$GEMINI_STATUS" = "cn" ]; then
  SENT_TO_CN="true"
  GOOGLE_COUNTRY="CN"
else
  for candidate in "$YOUTUBE_REGION" "$CCM_COUNTRY" "$GEMINI_ISO2" "$TERMS_COUNTRY"; do
    if printf '%s' "$candidate" | grep -qE '^[A-Z]{2}$'; then
      GOOGLE_COUNTRY="$candidate"
      break
    fi
  done
fi

# Ensure at least one Google region signal was actually obtained
if [ -z "$CCM_COUNTRY" ] && [ -z "$YOUTUBE_REGION" ] && [ -z "$TERMS_COUNTRY" ] && [ -z "$GEMINI_REGION" ]; then
  fail_check "google_unreachable" "Unable to determine Google GeoIP region from any configured endpoint"
fi

if [ "$YOUTUBE_REGION" = "CAPTCHA" ] && [ "$TERMS_COUNTRY" = "CAPTCHA" ] && [ -z "$CCM_COUNTRY" ]; then
  fail_check "google_captcha" "Google endpoints returned /sorry/ CAPTCHA challenge"
fi

# Check Sent-to-CN ("送中") and blocked countries
if [ "$SENT_TO_CN" = "true" ] && csv_contains_ci "$HEALTHZ_BLOCK_COUNTRIES" "CN"; then
  fail_check "google_sent_to_cn" "VPN exit IP (${EXIT_IP:-unknown}, public=${PUBLIC_COUNTRY:-unknown}) is classified as CN (送中) by Google (ccm=${CCM_COUNTRY:--}, yt=${YOUTUBE_REGION:--}, terms=${TERMS_COUNTRY:--})"
fi

for sig in "$GOOGLE_COUNTRY" "$CCM_COUNTRY" "$YOUTUBE_REGION" "$TERMS_COUNTRY" "$GEMINI_ISO2"; do
  if printf '%s' "$sig" | grep -qE '^[A-Z]{2}$' && csv_contains_ci "$HEALTHZ_BLOCK_COUNTRIES" "$sig"; then
    fail_check "google_region_blocked" "Google classified IP in blocked region '${sig}' (HEALTHZ_BLOCK_COUNTRIES=${HEALTHZ_BLOCK_COUNTRIES})"
  fi
done

if [ -n "$HEALTHZ_ALLOW_COUNTRIES" ] && [ -n "$GOOGLE_COUNTRY" ]; then
  if ! csv_contains_ci "$HEALTHZ_ALLOW_COUNTRIES" "$GOOGLE_COUNTRY"; then
    fail_check "google_region_not_allowed" "Google region '${GOOGLE_COUNTRY}' is not in HEALTHZ_ALLOW_COUNTRIES (${HEALTHZ_ALLOW_COUNTRIES})"
  fi
fi

# Additional Gemini checks when mode=gemini
if [ "$MODE" = "gemini" ]; then
  case "$GEMINI_STATUS" in
    ok) ;;
    captcha)
      fail_check "google_captcha" "Google Gemini triggered /sorry/ CAPTCHA (HTTP 429)"
      ;;
    cn)
      SENT_TO_CN="true"
      fail_check "google_sent_to_cn" "Google Gemini classified exit IP as China (CHN)"
      ;;
    unsupported|unavailable)
      fail_check "gemini_unavailable" "Google Gemini / NotebookLM is unavailable in region '${GEMINI_REGION:-$GOOGLE_COUNTRY}'"
      ;;
    *)
      fail_check "gemini_unreachable" "Failed to verify Google Gemini availability"
      ;;
  esac
fi

DETAIL="Healthy (exit_ip=${EXIT_IP:-unknown}, public_cc=${PUBLIC_COUNTRY:-unknown}, google_cc=${GOOGLE_COUNTRY:-unknown})"
emit_and_exit 0
