#!/usr/bin/env bash
# (Re)programa la rampa automática del plugin canary (ruta /plugin-ramp): "start" = ahora + N min.
# Uso: ./scripts/start-ramp.sh [minutos=5]   y luego PR + merge (decK lo aplica).
set -euo pipefail
cd "$(dirname "$0")/.."
START=$(( $(date +%s) + ${1:-5} * 60 ))
grep -q '# canary:ramp-start' kong/kong.yaml || { echo "No encontré '# canary:ramp-start' en kong.yaml" >&2; exit 1; }
sed -i.bak -E "s/(start:[[:space:]]*)[0-9]+([[:space:]]*# canary:ramp-start)/\1${START}\2/" kong/kong.yaml && rm -f kong/kong.yaml.bak
echo "Rampa programada: empieza a las $(date -d "@${START}" +%T 2>/dev/null || date -r "${START}" +%T) (start=${START}), 0 % -> 100 % en 10 min."
