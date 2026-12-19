#!/usr/bin/env bash
# Dashboard de Konnect Analytics como código: analytics/dashboard.json es la fuente de verdad.
#   ./scripts/sync-dashboard.sh plan    # muestra si lo crearía o actualizaría (no cambia nada)
#   ./scripts/sync-dashboard.sh apply   # crea o actualiza el dashboard en Konnect (idempotente)
# Requiere: KONNECT_TOKEN. Opcionales: KONNECT_REGION (us), KONNECT_CP_NAME (poc-canary).
# El dashboard se identifica por su nombre; ${CONTROL_PLANE_ID} se reemplaza por el id real del CP.
set -euo pipefail

MODE="${1:-plan}"
FILE="${DASHBOARD_FILE:-analytics/dashboard.json}"
API="${KONNECT_API:-https://${KONNECT_REGION:-us}.api.konghq.com}"
CP_NAME="${KONNECT_CP_NAME:-poc-canary}"
: "${KONNECT_TOKEN:?Falta KONNECT_TOKEN}"

api() {  # api METHOD PATH [BODY_FILE] -> imprime el body; falla con el código y la respuesta si no es 2xx
  local method="$1" path="$2" body="${3:-}" out code
  out=$(mktemp)
  if [[ -n "$body" ]]; then
    code=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" "$API$path" \
      -H "Authorization: Bearer $KONNECT_TOKEN" -H 'Content-Type: application/json' --data-binary "@$body")
  else
    code=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" "$API$path" -H "Authorization: Bearer $KONNECT_TOKEN")
  fi
  if [[ "$code" != 2* ]]; then echo "ERROR $method $path -> HTTP $code" >&2; cat "$out" >&2; echo >&2; exit 1; fi
  cat "$out"
}

CP_ID=$(api GET "/v2/control-planes?filter%5Bname%5D%5Beq%5D=$CP_NAME" | jq -r '.data[0].id // empty')
[[ -n "$CP_ID" ]] || { echo "No existe el control plane '$CP_NAME'" >&2; exit 1; }

RENDERED=$(mktemp)
sed "s/\${CONTROL_PLANE_ID}/$CP_ID/g" "$FILE" | jq '{name, labels, definition}' > "$RENDERED"
NAME=$(jq -r .name "$RENDERED")

ID=$(api GET "/v2/dashboards?page%5Bsize%5D=100" | jq -r --arg n "$NAME" '.data[] | select(.name == $n) | .id' | head -1)

echo "Control plane: $CP_NAME ($CP_ID)"
echo "Dashboard:     $NAME"
if [[ "$MODE" != "apply" ]]; then
  if [[ -n "$ID" ]]; then echo "Plan: ACTUALIZAR el dashboard $ID ($(jq '.definition.tiles | length' "$RENDERED") tiles)"
  else echo "Plan: CREAR el dashboard ($(jq '.definition.tiles | length' "$RENDERED") tiles)"; fi
  exit 0
fi

if [[ -n "$ID" ]]; then
  api PUT "/v2/dashboards/$ID" "$RENDERED" > /dev/null
  echo "Actualizado: $ID"
else
  ID=$(api POST "/v2/dashboards" "$RENDERED" | jq -r .id)
  echo "Creado: $ID"
fi
echo "Ábrelo en Konnect, sección Dashboards del menú de Analytics/Observability."
