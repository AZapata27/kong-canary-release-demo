#!/usr/bin/env bash
# Crea (si no existe) un control plane híbrido en Konnect, genera el certificado mTLS
# del data plane, lo "pinea" en el control plane y escribe el archivo .env local.
#
# Uso:  KONNECT_TOKEN=kpat_xxx ./scripts/bootstrap-konnect.sh [nombre-cp]
# Requisitos: curl, jq, openssl. El token NUNCA se escribe en disco.
set -euo pipefail

CP_NAME="${1:-poc-canary}"
KONNECT_REGION="${KONNECT_REGION:-us}"
API="https://${KONNECT_REGION}.api.konghq.com/v2"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
: "${KONNECT_TOKEN:?Exporta KONNECT_TOKEN (Personal Access Token o System Account Token de Konnect)}"

auth=(-H "Authorization: Bearer ${KONNECT_TOKEN}" -H "Content-Type: application/json")

echo "→ Buscando control plane '${CP_NAME}' en región ${KONNECT_REGION}..."
cp_json=$(curl -fsS "${auth[@]}" --get --data-urlencode "filter[name][eq]=${CP_NAME}" "${API}/control-planes" | jq '.data[0] // empty')

if [[ -z "${cp_json}" ]]; then
  echo "→ No existe; creándolo (cluster_type=CLUSTER_TYPE_CONTROL_PLANE = híbrido)..."
  cp_json=$(curl -fsS "${auth[@]}" -X POST "${API}/control-planes" \
    -d "$(jq -n --arg n "${CP_NAME}" '{name:$n, description:"PoC canary release con decK", cluster_type:"CLUSTER_TYPE_CONTROL_PLANE", auth_type:"pinned_client_certs", labels:{poc:"canary"}}')")
fi

CP_ID=$(jq -r '.id' <<<"${cp_json}")
CP_ENDPOINT=$(jq -r '.config.control_plane_endpoint' <<<"${cp_json}" | sed -E 's#https?://##')
TP_ENDPOINT=$(jq -r '.config.telemetry_endpoint' <<<"${cp_json}" | sed -E 's#https?://##')
echo "  CP id: ${CP_ID}"

mkdir -p "${HERE}/certs"
if [[ ! -f "${HERE}/certs/tls.crt" ]]; then
  echo "→ Generando certificado del data plane (EC P-384, 3 años)..."
  openssl req -new -x509 -nodes -newkey ec:<(openssl ecparam -name secp384r1) \
    -keyout "${HERE}/certs/tls.key" -out "${HERE}/certs/tls.crt" \
    -days 1095 -subj "/CN=kong-dp-poc-canary" >/dev/null 2>&1
  chmod 600 "${HERE}/certs/tls.key"

  echo "→ Pineando el certificado en el control plane..."
  curl -fsS "${auth[@]}" -X POST "${API}/control-planes/${CP_ID}/dp-client-certificates" \
    -d "$(jq -n --rawfile c "${HERE}/certs/tls.crt" '{cert:$c}')" >/dev/null
else
  echo "→ certs/tls.crt ya existe; no se regenera (bórralo si quieres rotarlo)."
fi

cat > "${HERE}/.env" <<EOF
# Generado por bootstrap-konnect.sh. No contiene secretos (la llave está en certs/, ignorada por git).
KONG_VERSION=3.15
KONNECT_CP_NAME=${CP_NAME}
KONNECT_CP_ENDPOINT=${CP_ENDPOINT}
KONNECT_TP_ENDPOINT=${TP_ENDPOINT}
EOF

echo "✓ Listo. Siguiente paso: docker compose up -d && ./scripts/traffic.sh"
