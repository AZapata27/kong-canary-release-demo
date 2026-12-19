#!/usr/bin/env bash
# Genera tráfico contra el data plane local y muestra la distribución v1/v2 en vivo.
# Uso: ./scripts/traffic.sh [requests_por_ronda=100] [url=http://localhost:8000/version]
#      HEADER="X-Canary: always" ./scripts/traffic.sh   # prueba la variante A/B por header
#      LOOP=1 ./scripts/traffic.sh                       # repite cada 2 s (ideal en la demo)
set -uo pipefail

N="${1:-100}"
URL="${2:-http://localhost:8000/version}"
HDR=(); [[ -n "${HEADER:-}" ]] && HDR=(-H "${HEADER}")

round() {
  local v1=0 v2=0 err=0 rt
  for _ in $(seq "${N}"); do
    # cart-service responde X-Service-Runtime: spring-boot/... (v1) o quarkus/... (v2)
    rt=$(curl -s -o /dev/null -D - --max-time 2 "${HDR[@]}" "${URL}" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-service-runtime"{print $2}') || { err=$((err+1)); continue; }
    case "${rt}" in
      spring*) v1=$((v1+1)) ;;
      quarkus*) v2=$((v2+1)) ;;
      *) err=$((err+1)) ;;
    esac
  done
  bar() { printf '%*s' "$(( $1 * 50 / N ))" '' | tr ' ' '#'; }
  printf '%s  v1 spring %3d %-50s | v2 quarkus %3d %-50s | err %d\n' "$(date +%T)" "${v1}" "$(bar "${v1}")" "${v2}" "$(bar "${v2}")" "${err}"
}

if [[ -n "${LOOP:-}" ]]; then
  while true; do round; sleep 2; done
else
  round
fi
