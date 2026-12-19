# PoC: Canary release con Kong Konnect + decK + GitHub Actions

Demo replicable para webinars y preventa: una API (`/orders`) con dos versiones del backend detrás de Kong. Se mueve el tráfico de v1 a v2 por etapas (**95/5 → 50/50 → 0/100**) cambiando un archivo en Git. GitHub Actions aplica el cambio en Konnect con decK, y el data plane local empieza a repartir el tráfico de inmediato. Todo es código: nada se crea a mano en la UI.

```mermaid
flowchart LR
  dev[Dev: set-canary.sh + git push] --> gha[GitHub Actions<br/>deck gateway sync]
  gha -->|API Konnect| cp[Control plane<br/>Konnect]
  cp -->|config por mTLS| dp[Data plane Kong<br/>Docker local :8000]
  client[traffic.sh / Insomnia] --> dp
  dp -->|peso 95| v1[orders-v1]
  dp -->|peso 5| v2[orders-v2]
  dp -. telemetría .-> cp
```

## Conceptos de Kong que usa esta PoC

| Concepto | Qué es | Por qué importa aquí |
|---|---|---|
| **Control plane (CP)** | Donde vive la configuración. En Konnect es SaaS, gestionado por Kong. | Es la única fuente de verdad: decK escribe aquí, nunca en el data plane. |
| **Data plane (DP)** | El Kong que recibe el tráfico real. | Corre en tu Docker. No tiene base de datos: descarga la config del CP. |
| **Modo híbrido** | CP en la nube + DP en tu infraestructura, unidos por mTLS. | El tráfico y los datos del cliente nunca pasan por Konnect; solo config y métricas. Es el argumento de venta para clientes regulados. |
| **Certificado del DP (pinned cert)** | Par cert/llave que el DP presenta al CP. | Sin él el CP rechaza el DP. La llave queda en `certs/` y nunca va a Git. |
| **Service** | La API lógica (`orders-api`). | Apunta al Upstream, no a un host fijo, así el canary es invisible para el cliente. |
| **Route** | Regla de entrada (path, método, header). | `/orders` normal reparte por peso; `/orders` + `X-Canary: always` va directo a v2. |
| **Upstream** | Balanceador virtual con health checks. | Es la pieza que hace el canary. |
| **Target** | Una instancia real (`host:puerto`) con un `weight`. | Cambiar el peso es cambiar el % de tráfico. |
| **Plugin** | Comportamiento añadido sin tocar el backend. | `correlation-id` (trazabilidad) y `response-transformer` (marca qué ruta respondió). |
| **decK** | CLI declarativa: compara un YAML con Kong y aplica las diferencias. | Permite GitOps: PR = diff, merge = sync. |
| **select_tags** | Tag con el que decK marca y filtra lo que gestiona. | decK solo toca entidades `poc-canary`; no borra nada más del CP. |

## Requisitos

- **Windows: usa WSL2 (Ubuntu) + Docker Desktop con el backend WSL2.** Los scripts son bash. Clona el repo dentro del filesystem de Linux (`~/dev/...`), no en `/mnt/c/...`: es mucho más rápido para Docker y evita problemas de permisos y saltos de línea.
- Docker, `git`, `curl`, `jq`, `openssl` (en Ubuntu: `sudo apt install -y jq curl openssl`).
- Opcional: [decK](https://developer.konghq.com/deck/) local para probar `deck gateway diff` antes de hacer push.
- Una organización de Konnect y un **Personal Access Token** (Konnect > tu perfil > Personal access tokens) con permisos de admin de control planes.
- Opcional: Insomnia para probar visualmente.

## Paso a paso

### 1. Clonar (una sola vez)

```bash
mkdir -p ~/dev && cd ~/dev
git clone https://github.com/AZapata27/kong-poc-canary-konnect.git
cd kong-poc-canary-konnect
```

### 2. Crear el control plane híbrido y el certificado del DP

```bash
read -rs KONNECT_TOKEN && export KONNECT_TOKEN   # pega el token; no queda en el historial
./scripts/bootstrap-konnect.sh poc-canary
```

El script (idempotente) busca o crea el control plane `poc-canary` de tipo híbrido, genera `certs/tls.crt` y `certs/tls.key`, pinea el certificado en el CP y escribe `.env` con los endpoints. `certs/` y `.env` están en `.gitignore`.

### 3. Levantar el data plane y los backends

```bash
docker compose up -d
docker compose ps        # kong-dp debe quedar healthy
```

En Konnect > Gateway manager > `poc-canary` > Data plane nodes debe aparecer el nodo conectado.

### 4. Configurar GitHub Actions (una sola vez)

En el repo: **Settings > Secrets and variables > Actions**

- Secret `KONNECT_TOKEN`: idealmente un **System Account Token** (no tu token personal) con rol de admin solo sobre este control plane.
- Variables opcionales: `KONNECT_CP_NAME` (default `poc-canary`), `KONNECT_REGION` (default `us`).

Haz el primer sync con **Actions > canary-release > Run workflow**. A partir de ahí la configuración entra al CP y el DP la recibe en segundos.

### 5. La demo

Terminal 1, tráfico en vivo:

```bash
LOOP=1 ./scripts/traffic.sh 100
```

Terminal 2, mover el canary con GitOps:

```bash
./scripts/set-canary.sh 50 --push    # commit + push a main -> Actions hace el sync
./scripts/set-canary.sh 100 --push   # v2 recibe todo el tráfico
./scripts/set-canary.sh 0 --push     # rollback instantáneo a v1
```

En una presentación es más vistoso hacerlo por **pull request**: el job `validate-and-diff` publica en el resumen del PR exactamente qué pesos cambian en Konnect, y el merge dispara el sync.

Variante A/B por header (testers internos siempre en v2):

```bash
HEADER="X-Canary: always" ./scripts/traffic.sh 30
```

Observabilidad: Konnect > Analytics, filtrando por el control plane `poc-canary` y el service `orders-api`.

### 6. Insomnia

- **Import rápido:** Insomnia > Import > `insomnia/canary-collection.yaml` (colección y entorno) u `openapi/orders-api.yaml` (spec).
- **Git Sync:** desde Insomnia 12.6 cada proyecto Git Sync es un repositorio Git completo. Si quieres usarlo, conviene un repo propio para el proyecto de Insomnia, no este.

### 7. Limpieza

```bash
docker compose down
```

Para borrar las entidades en Konnect: `deck gateway reset --select-tag poc-canary` con las variables `DECK_KONNECT_*`, o borra el control plane desde la UI.

## Estructura

```
kong/kong.yaml                 # estado deseado de Kong (fuente de verdad)
docker-compose.yml             # data plane híbrido + orders-v1 + orders-v2
scripts/bootstrap-konnect.sh   # control plane + certificado del DP + .env
scripts/set-canary.sh          # cambia pesos (y opcionalmente push)
scripts/traffic.sh             # genera tráfico y muestra la distribución
.github/workflows/canary-release.yml   # PR: validate + diff | main: sync
insomnia/  openapi/            # pruebas visuales
```

## Seguridad

- Ningún token ni llave en el repo. El token de Konnect va en GitHub Secrets; la llave del DP en `certs/` (ignorada).
- Para clientes: usa System Accounts con permisos mínimos y el environment `konnect-demo` con aprobación manual antes del sync.
- El certificado del DP vence a los 3 años; para rotarlo borra `certs/` y vuelve a correr el bootstrap.

## Siguientes pasos posibles

- Plugin **Canary Release** (Enterprise): canary por porcentaje, por grupo de consumers o por tiempo, sin tocar pesos. Verificar que el plan de Konnect lo incluya.
- Mover el bootstrap a **Terraform** (provider `kong/konnect`) para gestionar también el control plane como código declarativo.
- Rollback automático: un job que lea las métricas de errores de v2 y vuelva a `set-canary.sh 0`.

> Revisa y valida esta PoC antes de presentarla a un cliente.
