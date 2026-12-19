#!/usr/bin/env bash
# Genera tráfico contra el data plane local y muestra la distribución v1/v2 en vivo.
# Uso: ./scripts/traffic.sh [requests_por_ronda=100] [url=http://localhost:8000/version]
#      HEADER="X-Canary: always" ./scripts/traffic.sh   # prueba la variante A/B por header
#      LOOP=1 ./scripts/traffic.sh                       # repite cada 2 s (ideal en la demo)
#      USERS=20 ./scripts/traffic.sh 100 http://localhost:8000/plugin/version
#        # plugin canary: X-User-Id user-1..user-20; "mixtos" = usuarios que vieron v1 y v2 (sticky => 0)
set -uo pipefail

N="${1:-100}"
URL="${2:-http://localhost:8000/version}"
HDR=(); [[ -n "${HEADER:-}" ]] && HDR=(-H "${HEADER}")
USERS="${USERS:-0}"

round() {
  local v1=0 v2=0 lim=0 err=0 rt code user i=0
  local -A seen=()
  for _ in $(seq "${N}"); do
    UHDR=(); user=""
    if (( USERS > 0 )); then user="user-$(( i % USERS + 1 ))"; UHDR=(-H "X-User-Id: ${user}"); fi
    i=$((i+1))
    # cart-service responde X-Service-Runtime: spring-boot/... (v1) o quarkus/... (v2)
    hdrs=$(curl -s -o /dev/null -D - --max-time 2 "${HDR[@]}" "${UHDR[@]}" "${URL}" | tr -d '\r') || { err=$((err+1)); continue; }
    code=$(awk 'NR==1{print $2}' <<<"${hdrs}")
    [[ "${code}" == "429" ]] && { lim=$((lim+1)); continue; }   # 429 = Kong rate-limiting
    rt=$(awk -F': ' 'tolower($1)=="x-service-runtime"{print $2}' <<<"${hdrs}")
    case "${rt}" in
      spring*) v1=$((v1+1)); [[ -n "${user}" ]] && seen[$user]="${seen[$user]:-}1" ;;
      quarkus*) v2=$((v2+1)); [[ -n "${user}" ]] && seen[$user]="${seen[$user]:-}2" ;;
      *) err=$((err+1)) ;;
    esac
  done
  bar() { printf '%*s' "$(( $1 * 50 / N ))" '' | tr ' ' '#'; }
  printf '%s  v1 spring %3d %-50s | v2 quarkus %3d %-50s | 429 %3d | err %d' "$(date +%T)" "${v1}" "$(bar "${v1}")" "${v2}" "$(bar "${v2}")" "${lim}" "${err}"
  if (( USERS > 0 )); then
    local onv2=0 mixed=0 u
    for u in "${!seen[@]}"; do
      case "${seen[$u]}" in *1*2*|*2*1*) mixed=$((mixed+1)) ;; *2*) onv2=$((onv2+1)) ;; esac
    done
    printf ' | usuarios en v2 %d/%d | mixtos %d' "${onv2}" "${#seen[@]}" "${mixed}"
  fi
  printf '\n'
}

if [[ -n "${LOOP:-}" ]]; then
  while true; do round; sleep 2; done
else
  round
fi
