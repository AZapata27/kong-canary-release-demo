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

## Tres capas, tres herramientas

| Capa | Qué es | Como código con |
|---|---|---|
| 1. Plataforma Konnect | Control plane híbrido y certificado del data plane | **Terraform** (`terraform/`, provider `kong/konnect`) |
| 2. Runtime del data plane | El contenedor de Kong que procesa el tráfico | **Docker Compose** (`docker-compose.yml`) |
| 3. Configuración del gateway | Services, Routes, Upstream, Targets, pesos, plugins | **decK** en GitOps (`kong/kong.yaml` + GitHub Actions) |

Así nada se hace por clics y todo corre nativo en **Windows (PowerShell)**, Linux o macOS: no hace falta WSL ni bash.

## Requisitos

- Docker Desktop (en Windows con el backend WSL2, que Docker Desktop instala y usa por debajo; no necesitas una distro Ubuntu).
- `git` y **Terraform ≥ 1.6**. En Windows: `winget install Git.Git` y `winget install Hashicorp.Terraform` (cierra y abre PowerShell después). Haz commit de `terraform/.terraform.lock.hcl` tras el primer `init`.
- Una organización de Konnect y un **Personal Access Token** (Konnect > tu perfil > Personal access tokens) con permisos de admin de control planes.
- Opcional: [decK](https://developer.konghq.com/deck/) local para probar `deck gateway diff` antes de hacer push, e Insomnia para probar visualmente.
- Windows, una sola vez, para permitir scripts locales: `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`.

## Paso a paso

Los comandos están en PowerShell. En Linux/macOS/WSL usa el equivalente bash indicado.

### 1. Clonar (una sola vez)

```powershell
mkdir $HOME\dev -Force; cd $HOME\dev
git clone https://github.com/AZapata27/kong-poc-canary-konnect.git
cd kong-poc-canary-konnect
```

### 2. Crear el control plane híbrido y el certificado del DP (Terraform)

```powershell
# Carga el token solo en esta ventana (no se ve al pegarlo ni queda en disco)
$s = Read-Host "Token de Konnect" -AsSecureString
$env:KONNECT_TOKEN = [Net.NetworkCredential]::new("", $s).Password

cd terraform
terraform init
terraform plan      # muestra qué va a crear en Konnect
terraform apply     # escribe "yes"
cd ..
```

Bash: `read -rs KONNECT_TOKEN && export KONNECT_TOKEN` y los mismos comandos `terraform`.

Terraform crea el control plane `poc-canary` (tipo híbrido, `pinned_client_certs`), genera la llave y el certificado del DP (EC P-384, 1 año, se renueva solo con `terraform apply` a 30 días del vencimiento), pinea el certificado en el CP y escribe `certs/tls.crt`, `certs/tls.key` y `.env`. Todo eso está en `.gitignore`, igual que el estado de Terraform.

> El estado (`terraform.tfstate`) contiene la llave privada del DP. En la PoC queda local e ignorado por git. Con un cliente, usa un backend remoto cifrado (S3, Azure Blob, GCS) y una System Account.
>
> Si ya existe un control plane `poc-canary` (por ejemplo, creado con el script bash), impórtalo antes del apply: `terraform import konnect_gateway_control_plane.poc <id-del-cp>`.

`scripts/bootstrap-konnect.sh` queda como alternativa imperativa en bash (curl + jq + openssl).

### 3. Levantar el data plane y los backends

```powershell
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

```powershell
.\scripts\traffic.ps1 -Loop            # bash: LOOP=1 ./scripts/traffic.sh 100
```

Terminal 2, mover el canary con GitOps:

```powershell
.\scripts\set-canary.ps1 50 -Push      # commit + push a main -> Actions hace el sync
.\scripts\set-canary.ps1 100 -Push     # v2 recibe todo el tráfico
.\scripts\set-canary.ps1 0 -Push       # rollback instantáneo a v1
```

Bash: `./scripts/set-canary.sh 50 --push`.

En una presentación es más vistoso hacerlo por **pull request**: el job `validate-and-diff` publica en el resumen del PR exactamente qué pesos cambian en Konnect, y el merge dispara el sync.

Variante A/B por header (testers internos siempre en v2):

```powershell
.\scripts\traffic.ps1 -Requests 30 -Header "X-Canary: always"   # bash: HEADER="X-Canary: always" ./scripts/traffic.sh 30
```

Observabilidad: Konnect > Analytics, filtrando por el control plane `poc-canary` y el service `orders-api`.

### 6. Insomnia

- **Import rápido:** Insomnia > Import > `insomnia/canary-collection.yaml` (colección y entorno) u `openapi/orders-api.yaml` (spec).
- **Git Sync:** desde Insomnia 12.6 cada proyecto Git Sync es un repositorio Git completo. Si quieres usarlo, conviene un repo propio para el proyecto de Insomnia, no este.

### 7. Limpieza

```powershell
docker compose down
cd terraform; terraform destroy; cd ..   # borra el control plane (y todo lo que decK puso en él)
Remove-Item Env:KONNECT_TOKEN
```

Si solo quieres vaciar la configuración sin borrar el CP: `deck gateway reset --select-tag poc-canary` con las variables `DECK_KONNECT_*`.

## Estructura

```
kong/kong.yaml                 # estado deseado de Kong (fuente de verdad)
terraform/                     # capa 1: control plane + certificado del DP + .env
docker-compose.yml             # capa 2: data plane híbrido + orders-v1 + orders-v2
scripts/set-canary.ps1|.sh     # cambia pesos (y opcionalmente push)
scripts/traffic.ps1|.sh        # genera tráfico y muestra la distribución
scripts/bootstrap-konnect.sh   # alternativa bash a terraform/
.github/workflows/canary-release.yml   # PR: validate + diff | main: sync
insomnia/  openapi/            # pruebas visuales
```

## Seguridad

- Ningún token ni llave en el repo. El token de Konnect va en GitHub Secrets; la llave del DP en `certs/` (ignorada).
- Para clientes: usa System Accounts con permisos mínimos y el environment `konnect-demo` con aprobación manual antes del sync.
- El certificado del DP vence al año y `terraform apply` lo renueva a 30 días del vencimiento. Para rotarlo ya: `terraform apply -replace=tls_private_key.dp`.

## Siguientes pasos posibles

- Plugin **Canary Release** (Enterprise): canary por porcentaje, por grupo de consumers o por tiempo, sin tocar pesos. Verificar que el plan de Konnect lo incluya.
- Rollback automático: un job que lea las métricas de errores de v2 y vuelva a `set-canary.sh 0`.

> Revisa y valida esta PoC antes de presentarla a un cliente.
