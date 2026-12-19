#!/usr/bin/env bash
# Observa la rampa automática del plugin canary (/plugin-ramp): cada 15 s muestra qué % de
# usuarios (X-User-Id user-1..N) ya está en v2. Uso: ./scripts/watch-ramp.sh [usuarios=50] [url]
set -uo pipefail
USERS="${1:-50}"; URL="${2:-http://localhost:8000/plugin-ramp/version}"
ver() { curl -s -o /dev/null -D - --max-time 3 -H "X-User-Id: $1" "$URL" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-service-runtime"{print $2}'; }
while true; do
  v2=0; err=0; mixed=0
  for u in $(seq "$USERS"); do
    a=$(ver "user-$u"); b=$(ver "user-$u")
    if [[ -z "$a" || -z "$b" ]]; then err=$((err+1)); elif [[ "${a%%/*}" != "${b%%/*}" ]]; then mixed=$((mixed+1)); elif [[ "$a" == quarkus* ]]; then v2=$((v2+1)); fi
  done
  pct=$(( v2 * 100 / USERS ))
  printf '%s  usuarios en v2 %3d %% %-50s | mixtos %d | err %d\n' "$(date +%T)" "$pct" "$(printf '%*s' $((pct/2)) '' | tr ' ' '#')" "$mixed" "$err"
  sleep 15
done
