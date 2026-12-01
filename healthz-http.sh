#!/usr/bin/env bash
# Lightweight HTTP handler invoked by socat for /healthz endpoints
# Endpoints:
#   GET /healthz                  -> Run default HEALTHZ_MODE check
#   GET /healthz/<mode>           -> Run specific check mode (process|tun|connectivity|google_cn|gemini|custom)
#   GET /healthz?mode=<m>&fresh=1 -> Query parameter overrides

set -uo pipefail

IFS= read -r REQ_LINE || exit 0
REQ_LINE=$(printf '%s' "$REQ_LINE" | tr -d '\r\n')
REQ_METHOD=$(printf '%s' "$REQ_LINE" | awk '{print $1}')
REQ_TARGET=$(printf '%s' "$REQ_LINE" | awk '{print $2}')

# Drain HTTP headers
while IFS= read -r HDR; do
  HDR=$(printf '%s' "$HDR" | tr -d '\r\n')
  [ -z "$HDR" ] && break
done

send_http() {
  local status_line="$1" content_type="$2" body="$3"
  local len
  len=$(printf '%s' "$body" | wc -c | tr -d ' ')
  printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nCache-Control: no-store, no-cache, must-revalidate\r\nConnection: close\r\nContent-Length: %s\r\n\r\n%s' \
    "$status_line" "$content_type" "$len" "$body"
}

if [ "$REQ_METHOD" != "GET" ] && [ "$REQ_METHOD" != "HEAD" ]; then
  send_http "405 Method Not Allowed" "application/json; charset=utf-8" '{"error":"method_not_allowed"}'
  exit 0
fi

REQ_PATH="${REQ_TARGET%%\?*}"
REQ_QS=""
if [ "$REQ_TARGET" != "$REQ_PATH" ]; then
  REQ_QS="${REQ_TARGET#*\?}"
fi

if [ "$REQ_PATH" = "/" ]; then
  BODY='{"service":"proton-openvpn-ss","endpoints":["/healthz","/healthz/process","/healthz/tun","/healthz/connectivity","/healthz/google_cn","/healthz/gemini","/healthz/custom"],"query_params":["mode","fresh"]}'
  send_http "200 OK" "application/json; charset=utf-8" "$BODY"
  exit 0
fi

ARGS=(--json)
PATH_MODE=""

case "$REQ_PATH" in
  /healthz|/healthz/)
    ;;
  /healthz/*)
    PATH_MODE="${REQ_PATH#/healthz/}"
    PATH_MODE="${PATH_MODE%/}"
    ;;
  *)
    send_http "404 Not Found" "application/json; charset=utf-8" '{"error":"not_found"}'
    exit 0
    ;;
esac

QS_MODE=""
QS_FRESH="0"
QS_IGNORE_STATE="0"
if [ -n "$REQ_QS" ]; then
  OLD_IFS="$IFS"
  IFS='&'
  for kv in $REQ_QS; do
    k="${kv%%=*}"
    v="${kv#*=}"
    case "$k" in
      mode) QS_MODE="$v" ;;
      fresh)
        case "$v" in
          1|true|yes) QS_FRESH="1" ;;
        esac
        ;;
      ignore_state)
        case "$v" in
          1|true|yes) QS_IGNORE_STATE="1" ;;
        esac
        ;;
    esac
  done
  IFS="$OLD_IFS"
fi

EFFECTIVE_MODE="${QS_MODE:-$PATH_MODE}"
if [ -n "$EFFECTIVE_MODE" ]; then
  ARGS+=("--mode=${EFFECTIVE_MODE}")
fi
if [ "$QS_FRESH" = "1" ]; then
  ARGS+=(--fresh)
fi
if [ "$QS_IGNORE_STATE" = "1" ]; then
  ARGS+=(--ignore-state)
fi

OUT=$(/usr/local/bin/healthz "${ARGS[@]}" 2>/dev/null)
RC=$?

if [ -z "$OUT" ]; then
  OUT='{"status":"unhealthy","reason":"internal_error"}'
  RC=1
fi

if [ "$REQ_METHOD" = "HEAD" ]; then
  if [ "$RC" -eq 0 ]; then
    printf 'HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n'
  else
    printf 'HTTP/1.1 503 Service Unavailable\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n'
  fi
  exit 0
fi

if [ "$RC" -eq 0 ]; then
  send_http "200 OK" "application/json; charset=utf-8" "$OUT"
else
  send_http "503 Service Unavailable" "application/json; charset=utf-8" "$OUT"
fi
