#!/usr/bin/env bash
# Genera tráfico contra el data plane local y muestra la distribución v1/v2 en vivo.
# Uso: ./scripts/traffic.sh [requests_por_ronda=100] [url=http://localhost:8000/orders]
#      HEADER="X-Canary: always" ./scripts/traffic.sh   # prueba la variante A/B por header
#      LOOP=1 ./scripts/traffic.sh                       # repite cada 2 s (ideal en la demo)
set -uo pipefail

N="${1:-100}"
URL="${2:-http://localhost:8000/orders}"
HDR=(); [[ -n "${HEADER:-}" ]] && HDR=(-H "${HEADER}")

round() {
  local v1=0 v2=0 err=0 body
  for _ in $(seq "${N}"); do
    body=$(curl -s --max-time 2 "${HDR[@]}" "${URL}") || { err=$((err+1)); continue; }
    case "${body}" in
      *'"v1"'*) v1=$((v1+1)) ;;
      *'"v2"'*) v2=$((v2+1)) ;;
      *) err=$((err+1)) ;;
    esac
  done
  bar() { printf '%*s' "$(( $1 * 50 / N ))" '' | tr ' ' '#'; }
  printf '%s  v1 %3d %-50s | v2 %3d %-50s | err %d\n' "$(date +%T)" "${v1}" "$(bar "${v1}")" "${v2}" "$(bar "${v2}")" "${err}"
}

if [[ -n "${LOOP:-}" ]]; then
  while true; do round; sleep 2; done
else
  round
fi
