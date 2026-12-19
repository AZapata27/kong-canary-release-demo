#!/usr/bin/env bash
# Cambia el % de tráfico que recibe v2 reescribiendo los pesos de los Targets en kong/kong.yaml.
# No aplica nada en Kong: el cambio llega a Konnect cuando haces git push (GitOps) o deck gateway sync.
#
# Uso: ./scripts/set-canary.sh 50          # v1=50, v2=50
#      ./scripts/set-canary.sh 100 --push  # además hace commit y push
set -euo pipefail

PCT="${1:?Indica el % para v2 (0-100)}"
[[ "${PCT}" =~ ^[0-9]+$ && "${PCT}" -le 100 ]] || { echo "Porcentaje inválido: ${PCT}"; exit 1; }
V1=$((100 - PCT)); V2=${PCT}
FILE="$(cd "$(dirname "$0")/.." && pwd)/kong/kong.yaml"

# Reescribe el weight de la línea que sigue a cada target (sed portátil GNU/BSD).
tmp=$(mktemp)
awk -v v1="${V1}" -v v2="${V2}" '
  /target: .*# canary:v1/ {print; getline; sub(/weight: [0-9]+/, "weight: " v1); print; next}
  /target: .*# canary:v2/ {print; getline; sub(/weight: [0-9]+/, "weight: " v2); print; next}
  {print}' "${FILE}" > "${tmp}" && mv "${tmp}" "${FILE}"

echo "Pesos: v1 (Spring Boot)=${V1}  v2 (Quarkus)=${V2}"
git --no-pager diff --stat -- "${FILE}" || true

if [[ "${2:-}" == "--push" ]]; then
  git add "${FILE}"
  git commit -m "canary: cart v2 (Quarkus) al ${PCT}%"
  git push
fi
