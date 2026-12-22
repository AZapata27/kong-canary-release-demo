# Canary release con Kong Konnect

Demo replicable para webinars y preventa: una **migración real de Spring Boot a Quarkus** detrás de Kong. El backend es [kong-demo-cart-service](https://github.com/AZapata27/kong-demo-cart-service): v1 en Spring Boot y v2 en Quarkus, con el mismo contrato HTTP y la **misma base Postgres**. El **plugin Canary Release** de Kong pasa usuarios de v1 a v2 por etapas (**5 % → 50 % → 100 %**). Cada etapa es un pull request: GitHub Actions lo aplica en Konnect con decK y el data plane local cambia en segundos. Nada se crea a mano en la UI.

```mermaid
flowchart LR
  dev[demo.ps1 canary 50<br/>+ merge del PR] --> gha[GitHub Actions<br/>deck gateway sync]
  gha -->|API Konnect| cp[Control plane<br/>Konnect]
  cp -->|config por mTLS| dp[Data plane Kong<br/>plugin canary<br/>Docker local :8000]
  client[Usuarios<br/>X-User-Id] --> dp
  dp -->|95 % de los usuarios| v1[cart v1<br/>Spring Boot :8081]
  dp -->|5 % de los usuarios| v2[cart v2<br/>Quarkus :8082]
  dp -. si v2 cae .-> v1
  v1 --> db[(Postgres compartido)]
  v2 --> db
```

> El plugin Canary es **Enterprise**: el data plane necesita una organización de Konnect cuyo plan lo incluya.

## Demo en vivo

Todo sale de un solo script, `demo.ps1`, y siempre desde esta carpeta. No hay que entrar a cart-service, ni tener un worktree de v1, ni recordar perfiles de docker compose.

**Antes, sin público**

```powershell
.\demo.ps1 preparar     # la primera vez, o cuando cambie el código: construye v1 y v2 y descarga imágenes
.\demo.ps1 subir        # levanta todo, deja carga corriendo, verifica y abre Grafana y GitHub
```

`subir` termina con un semáforo. Si algo sale en rojo dice qué es y se detiene. `.\demo.ps1 estado` lo repite cuando quieras.

**En vivo**: Grafana y GitHub en el navegador, una terminal al lado.

| Acto | Haces | Se ve | Mensaje |
|---|---|---|---|
| Inicio | Nada: Grafana ya está en pantalla | v2 cerca de 5 %, tráfico parejo, 0 % de errores | Uno de cada veinte usuarios ya está en v2 y no lo sabe |
| 1. Avanzar | `.\demo.ps1 canary 50`, luego **Create pull request**, ver el diff y **Merge** | Actions aplica con decK y la mitad del gráfico pasa a naranja | Cambiar de versión es un pull request, no un despliegue a medianoche |
| 2. Romper | `.\demo.ps1 romper` | v2 pasa a FUERA y el gráfico queda azul: sus usuarios están en v1 | El plugin los devolvió a la versión estable y nadie tocó nada |
| | `.\demo.ps1 recuperar` | v2 vuelve a SANA y recupera su mitad | Regresan los mismos usuarios, solos |
| 3. Terminar | `.\demo.ps1 canary 100` y **Merge** | Todo naranja; v1 sigue sana y lista | La migración terminó. Devolverse es el mismo camino: otro pull request |

**Después**

```powershell
.\demo.ps1 canary 5     # y Merge: deja listo el punto de partida
.\demo.ps1 bajar
```

Detalles que conviene saber:

- **Tiempos.** Entre el merge y el cambio en Grafana hay una espera, casi toda de GitHub Actions. Es el momento de abrir la pestaña Actions y explicar decK.
- **El check del PR.** Puedes mergear sin esperarlo, pero su resumen muestra qué cambia en Konnect.
- **El % es de usuarios.** El plugin reparte por `X-User-Id`, así que el tráfico real se acerca al porcentaje sin ser exacto.
- **Un error suelto es normal.** La request que descubre la caída de v2 puede fallar; a partir de ahí todas van a v1. No prometas cero errores.
- **`canary` no toca tu trabajo.** Crea la rama desde `origin/main` en una carpeta temporal, sin importar en qué rama estés ni qué tengas sin commit.
- **Extras si preguntan:** [trazas y dashboard completo](docs/observabilidad.md), [pruebas de carga](docs/pruebas-de-carga.md) y [otros tipos de fallo](docs/caos.md). Con Insomnia, la colección `insomnia/canary-collection.yaml` trae un usuario de v1 y uno de v2.

## Conceptos de Kong que usa esta demo

| Concepto | Qué es | Por qué importa aquí |
|---|---|---|
| **Control plane (CP)** | Donde vive la configuración. En Konnect es SaaS, gestionado por Kong. | Es la única fuente de verdad: decK escribe aquí, nunca en el data plane. |
| **Data plane (DP)** | El Kong que recibe el tráfico real. | Corre en tu Docker. No tiene base de datos: descarga la config del CP. |
| **Modo híbrido** | CP en la nube + DP en tu infraestructura, unidos por mTLS. | El tráfico y los datos del cliente nunca pasan por Konnect; solo config y métricas. Es el argumento de venta para clientes regulados. |
| **Certificado del DP (pinned cert)** | Par cert/llave que el DP presenta al CP. | Sin él el CP rechaza el DP. La llave queda en `certs/` y nunca va a Git. |
| **Service** | La API lógica (`cart-api`). | Apunta a v1, la versión estable. El plugin desvía desde aquí, así que el canary es invisible para el cliente. |
| **Route** | Regla de entrada (path, método). | Una sola: `/products`, `/carts` y `/version`. `/health` no se publica. |
| **Upstream** | Grupo de instancias con health checks. | Uno por versión (`cart-v1-upstream`, `cart-v2-upstream`). Dice si esa versión está sana. |
| **Target** | Una instancia real (`host:puerto`) dentro de un Upstream. | Aquí hay una por versión; en producción, todas las réplicas. |
| **Plugin** | Comportamiento añadido sin tocar el backend. | `canary` decide la versión, `correlation-id` da trazabilidad y `rate-limiting` protege. |
| **rate-limiting** | Plugin que limita peticiones por ventana de tiempo y responde `429`. | Protege a los backends durante el canary. Aquí: 80 req/s por IP, contador `local` en el data plane. |
| **canary** (Enterprise) | Plugin oficial Canary Release: desvía un % del tráfico de un Service a otro Upstream. | Reparte **usuarios** (`hash: header` sobre `X-User-Id`): cada uno se queda en su versión, y al subir el % los que ya estaban en v2 siguen ahí. |
| **upstream_fallback** | Opción del plugin canary. Mira la salud del Upstream de v2 antes de desviar. | Si v2 cae, sus usuarios van a v1 y regresan solos cuando se recupera. |
| **Health checks activos y pasivos** | Activo: Kong sondea `/health/readiness`. Pasivo (circuit breaker): Kong cuenta fallos del tráfico real. | Marcan caída a la versión que falla, y eso dispara el fallback. Ver [docs/caos.md](docs/caos.md). |
| **decK** | CLI declarativa: compara un YAML con Kong y aplica las diferencias. | Permite GitOps: PR = diff, merge = sync. |
| **select_tags** | Tag con el que decK marca y filtra lo que gestiona. | decK solo toca entidades `poc-canary`; no borra nada más del CP. |

## Tres capas, tres herramientas

| Capa | Qué es | Como código con |
|---|---|---|
| 1. Plataforma Konnect | Control plane híbrido y certificado del data plane | **Terraform** en el repo [kong-konnect-iac](https://github.com/AZapata27/kong-konnect-iac) (provider `kong/konnect`) |
| 2. Runtime del data plane | El contenedor de Kong que procesa el tráfico | **Docker Compose** (`docker-compose.yml`) |
| 3. Configuración del gateway | Service, Route, Upstreams y plugins | **decK** en GitOps (`kong/kong.yaml` + GitHub Actions) |

Así nada se hace por clics y todo corre nativo en **Windows (PowerShell)**, Linux o macOS: no hace falta WSL ni bash.

## Requisitos

- Docker Desktop (en Windows con el backend WSL2, que Docker Desktop instala y usa por debajo; no necesitas una distro Ubuntu).
- `git` (en Windows: `winget install Git.Git`). Terraform no hace falta en tu equipo: corre en el pipeline de kong-konnect-iac.
- Una organización de Konnect y un **Personal Access Token** (Konnect > tu perfil > Personal access tokens) con permisos de admin de control planes.
- Opcional: [decK](https://developer.konghq.com/deck/) local para probar `deck gateway diff` antes de hacer push, e Insomnia para probar visualmente.
- Windows, una sola vez, para permitir scripts locales: `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`.

## Instalación (una sola vez)

Después, todo se levanta con `.\demo.ps1 subir`. Los comandos están en PowerShell. En Linux/macOS/WSL usa el equivalente bash indicado.

### 1. Clonar

```powershell
mkdir $HOME\dev -Force; cd $HOME\dev
git clone https://github.com/AZapata27/kong-canary-release-demo.git
cd kong-canary-release-demo
```

### 2. Control plane y certificado del DP

El control plane `poc-canary` lo crea el pipeline del repo [kong-konnect-iac](https://github.com/AZapata27/kong-konnect-iac) (Terraform). Aquí solo generas la identidad del data plane:

```powershell
.\scripts\new-dp-cert.ps1
```

Genera `certs\tls.key` (privada, no sale de tu equipo) y `certs\tls.crt` (público) con openssl dentro de Docker, sin instalar nada. Luego:

1. Copia el contenido de `certs\tls.crt` a `terraform/certs/poc-canary.crt` en kong-konnect-iac y haz merge del PR: el pipeline pinea el certificado en el control plane.
2. Crea el archivo `.env` en la raíz de este repo con los valores que publica el resumen del job **apply** de kong-konnect-iac:

```dotenv
KONG_VERSION=3.15
KONNECT_CP_NAME=poc-canary
KONNECT_CP_ENDPOINT=xxxxxxxx.us.cp.konghq.com
KONNECT_TP_ENDPOINT=xxxxxxxx.us.tp.konghq.com
```

`certs/` y `.env` están en `.gitignore`.

### 3. Imágenes de v1 y v2

```powershell
.\demo.ps1 preparar
```

Clona kong-demo-cart-service en la carpeta de al lado si no existe, y construye las dos imágenes directamente desde sus ramas: v1 desde `release/v1` y v2 desde `main`. No necesita una segunda carpeta con v1.

### 4. GitHub Actions

En el repo: **Settings > Secrets and variables > Actions**

- Secret `KONNECT_TOKEN`: idealmente un **System Account Token** (no tu token personal) con rol de admin solo sobre este control plane.
- Variables opcionales: `KONNECT_CP_NAME` (default `poc-canary`), `KONNECT_REGION` (default `us`).

Haz el primer sync con **Actions > canary-release > Run workflow**. A partir de ahí la configuración entra al CP y el DP la recibe en segundos.

## Terminar el canary

Con v2 al 100 % y estable, el plugin sobra: en `kong/kong.yaml` apunta el Service `cart-api` a `cart-v2-upstream` y quita el plugin `canary`, por PR. En ese orden y en el mismo cambio: quitar el plugin antes de tiempo devuelve todo el tráfico a v1 de golpe.

## Estructura

```
demo.ps1                 la demo en vivo: un comando por paso
kong/kong.yaml           configuración de Kong (fuente de verdad); aquí vive el % del canary
docker-compose.yml       data plane, Toxiproxy, observabilidad y k6
scripts/                 piezas que usa demo.ps1, certificado del data plane y dashboard de Konnect
docs/                    observabilidad, pruebas de carga y caos en detalle
observability/  k6/  chaos/     configuración de cada herramienta
analytics/               dashboard de Konnect Analytics como código
insomnia/  openapi/      pruebas visuales y contrato de la API
.github/workflows/       canary-release (diff en el PR, sync al mergear) y validaciones
```

## Seguridad

- Ningún token ni llave en el repo. El token de Konnect va en GitHub Secrets; la llave del DP en `certs/` (ignorada).
- Para clientes: usa System Accounts con permisos mínimos y el environment `konnect-demo` con aprobación manual antes del sync.
- El OTel Collector borra `Authorization`, `apikey`, `x-api-key` y cookies de los access logs antes de guardarlos (`observability/otel-collector.yaml`). Si agregas otro header sensible, agrégalo ahí.
- El certificado del DP vence al año. Para rotarlo: `.\scripts\new-dp-cert.ps1 -Force` y PR con el nuevo `.crt` en kong-konnect-iac.

El control plane se borra desde kong-konnect-iac (`terraform destroy` o quitándolo de `control_planes`).

> Revisa y valida esta demo antes de presentarla a un cliente.
