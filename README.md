# PoC: Canary release con Kong Konnect + decK + GitHub Actions

Demo replicable para webinars y preventa: una **migración real de Spring Boot a Quarkus** detrás de Kong. El backend es [cart-service](https://github.com/AZapata27/cart-service): v1 en Spring Boot y v2 en Quarkus, con el mismo contrato HTTP y la **misma base Postgres**. Se mueve el tráfico de v1 a v2 por etapas (**95/5 → 50/50 → 0/100**) cambiando un archivo en Git. GitHub Actions aplica el cambio en Konnect con decK, y el data plane local empieza a repartir el tráfico de inmediato. Todo es código: nada se crea a mano en la UI.

```mermaid
flowchart LR
  dev[demo.ps1 canary 50<br/>+ merge del PR] --> gha[GitHub Actions<br/>deck gateway sync]
  gha -->|API Konnect| cp[Control plane<br/>Konnect]
  cp -->|config por mTLS| dp[Data plane Kong<br/>Docker local :8000]
  client[k6 / Insomnia] --> dp
  dp -->|peso 95| v1[cart v1<br/>Spring Boot :8081]
  dp -->|peso 5| v2[cart v2<br/>Quarkus :8082]
  v1 --> db[(Postgres compartido)]
  v2 --> db
  dp -. telemetría .-> cp
```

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
| Inicio | Nada: Grafana ya está en pantalla | v2 en 5 %, tráfico parejo, 0 % de errores | Dos versiones en producción y el cliente no lo sabe |
| 1. Avanzar | `.\demo.ps1 canary 50`, luego **Create pull request**, ver el diff y **Merge** | Actions aplica con decK y la mitad del gráfico pasa a naranja | Cambiar de versión es un pull request, no un despliegue a medianoche |
| 2. Romper | `.\demo.ps1 romper` | v2 pasa a FUERA, el gráfico queda azul y los errores siguen en 0 % | Kong la sacó del reparto y nadie tocó nada |
| | `.\demo.ps1 recuperar` | v2 vuelve a SANA y recupera su mitad | Volver tampoco necesitó a nadie |
| 3. Terminar | `.\demo.ps1 canary 100` y **Merge** | Todo naranja; v1 queda EN PAUSA (sin tráfico, no caída) | La migración terminó. Devolverse es el mismo camino: otro pull request |

**Después**

```powershell
.\demo.ps1 canary 5     # y Merge: deja listo el punto de partida
.\demo.ps1 bajar
```

Detalles que conviene saber:

- **Tiempos.** Entre el merge y el cambio en Grafana hay una espera, casi toda de GitHub Actions. Es el momento de abrir la pestaña Actions y explicar decK.
- **El check del PR.** Puedes mergear sin esperarlo, pero su resumen muestra qué pesos cambian en Konnect.
- **No rompas v2 al 100 %.** Ahí no queda otra versión que atienda; `romper` se niega y lo explica.
- **`canary` no toca tu trabajo.** Crea la rama desde `origin/main` en una carpeta temporal, sin importar en qué rama estés ni qué tengas sin commit.
- **Extras si preguntan:** ruta por header, plugin Canary con afinidad por usuario (sección 6), trazas (sección 7), pruebas de carga (sección 8) y otros tipos de fallo (sección 9). El botón "Dashboard completo" de Grafana lleva al detalle.

## Conceptos de Kong que usa esta PoC

| Concepto | Qué es | Por qué importa aquí |
|---|---|---|
| **Control plane (CP)** | Donde vive la configuración. En Konnect es SaaS, gestionado por Kong. | Es la única fuente de verdad: decK escribe aquí, nunca en el data plane. |
| **Data plane (DP)** | El Kong que recibe el tráfico real. | Corre en tu Docker. No tiene base de datos: descarga la config del CP. |
| **Modo híbrido** | CP en la nube + DP en tu infraestructura, unidos por mTLS. | El tráfico y los datos del cliente nunca pasan por Konnect; solo config y métricas. Es el argumento de venta para clientes regulados. |
| **Certificado del DP (pinned cert)** | Par cert/llave que el DP presenta al CP. | Sin él el CP rechaza el DP. La llave queda en `certs/` y nunca va a Git. |
| **Service** | La API lógica (`cart-api`). | Apunta al Upstream, no a un host fijo, así el canary es invisible para el cliente. |
| **Route** | Regla de entrada (path, método, header). | `/products`, `/carts` y `/version` reparten por peso; con `X-Canary: always` van directo a v2. `/health` no se publica. |
| **Upstream** | Balanceador virtual con health checks. | Es la pieza que hace el canary. Revisa `/health/readiness` de cada versión y saca del reparto la que falle. |
| **Target** | Una instancia real (`host:puerto`) con un `weight`. | Cambiar el peso es cambiar el % de tráfico. |
| **Plugin** | Comportamiento añadido sin tocar el backend. | `correlation-id` (trazabilidad) y `response-transformer` (marca qué ruta respondió). |
| **rate-limiting** | Plugin que limita peticiones por ventana de tiempo y responde `429`. | Protege a los backends durante el canary. Aquí: 80 req/s por IP, contador `local` en el data plane. `traffic.ps1` muestra los 429 en su propia columna. |
| **canary** (Enterprise) | Plugin oficial Canary Release: desvía un % del tráfico de un Service a otro host/puerto. | A diferencia de los pesos del upstream, reparte por **usuario** (`hash: consumer \| ip \| header`), así que cada usuario se queda en una versión (sticky). También permite canary solo para grupos (`allow`/`deny`) y rampa automática por tiempo (`start`/`duration`/`steps`). Aquí está en la ruta aparte `/plugin`. |
| **Health checks activos y pasivos** | Activo: Kong sondea `/health/readiness`. Pasivo (circuit breaker): Kong cuenta fallos del tráfico real. | Sacan del reparto a la versión que falla; el plugin canary hace fallback a v1. Se ve en vivo con la demo de caos (sección 9). |
| **decK** | CLI declarativa: compara un YAML con Kong y aplica las diferencias. | Permite GitOps: PR = diff, merge = sync. |
| **select_tags** | Tag con el que decK marca y filtra lo que gestiona. | decK solo toca entidades `poc-canary`; no borra nada más del CP. |

## Tres capas, tres herramientas

| Capa | Qué es | Como código con |
|---|---|---|
| 1. Plataforma Konnect | Control plane híbrido y certificado del data plane | **Terraform** en el repo [konnect-iac-poc](https://github.com/AZapata27/konnect-iac-poc) (provider `kong/konnect`) |
| 2. Runtime del data plane | El contenedor de Kong que procesa el tráfico | **Docker Compose** (`docker-compose.yml`) |
| 3. Configuración del gateway | Services, Routes, Upstream, Targets, pesos, plugins | **decK** en GitOps (`kong/kong.yaml` + GitHub Actions) |

Así nada se hace por clics y todo corre nativo en **Windows (PowerShell)**, Linux o macOS: no hace falta WSL ni bash.

## Requisitos

- Docker Desktop (en Windows con el backend WSL2, que Docker Desktop instala y usa por debajo; no necesitas una distro Ubuntu).
- `git` (en Windows: `winget install Git.Git`). Terraform no hace falta en tu equipo: corre en el pipeline de konnect-iac-poc.
- Una organización de Konnect y un **Personal Access Token** (Konnect > tu perfil > Personal access tokens) con permisos de admin de control planes.
- Opcional: [decK](https://developer.konghq.com/deck/) local para probar `deck gateway diff` antes de hacer push, e Insomnia para probar visualmente.
- Windows, una sola vez, para permitir scripts locales: `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`.

## Instalación (una sola vez)

Los pasos 1, 2 y 5 se hacen una vez. Los pasos 3 y 4 los hace `.\demo.ps1 subir`; quedan aquí por si necesitas levantar una pieza a mano. Los comandos están en PowerShell. En Linux/macOS/WSL usa el equivalente bash indicado.

### 1. Clonar (una sola vez)

```powershell
mkdir $HOME\dev -Force; cd $HOME\dev
git clone https://github.com/AZapata27/kong-poc-canary-konnect.git
cd kong-poc-canary-konnect
```

### 2. Control plane y certificado del DP

El control plane `poc-canary` lo crea el pipeline del repo [konnect-iac-poc](https://github.com/AZapata27/konnect-iac-poc) (Terraform). Aquí solo generas la identidad del data plane:

```powershell
.\scripts\new-dp-cert.ps1
```

Genera `certs\tls.key` (privada, no sale de tu equipo) y `certs\tls.crt` (público) con openssl dentro de Docker, sin instalar nada. Luego:

1. Copia el contenido de `certs\tls.crt` a `terraform/certs/poc-canary.crt` en konnect-iac-poc y haz merge del PR: el pipeline pinea el certificado en el control plane.
2. Crea el archivo `.env` en la raíz de este repo con los valores que publica el resumen del job **apply** de konnect-iac-poc:

```dotenv
KONG_VERSION=3.15
KONNECT_CP_NAME=poc-canary
KONNECT_CP_ENDPOINT=xxxxxxxx.us.cp.konghq.com
KONNECT_TP_ENDPOINT=xxxxxxxx.us.tp.konghq.com
```

`certs/` y `.env` están en `.gitignore`. Alternativa sin Terraform (bash + curl + jq + openssl): `scripts/bootstrap-konnect.sh`.

### 3. Backends (cart-service v1 + v2 + Postgres)

```powershell
.\demo.ps1 preparar
```

Clona cart-service en la carpeta de al lado si no existe, y construye las dos imágenes directamente desde sus ramas: v1 desde `release/v1` y v2 desde `main`. No usa ninguna carpeta `cart-service-v1`; si la tienes de antes, ya no hace falta para la demo.

A mano, los backends se levantan con el compose de cart-service (`docker compose up -d` en su carpeta, rama `main`). El data plane llega a ellos por `host.docker.internal:8081` y `:8082`: los dos compose quedan independientes.

### 4. Levantar el data plane

```powershell
cd $HOME\dev\kong-poc-canary-konnect
docker compose up -d
docker compose ps        # kong-dp debe quedar healthy
```

En Konnect > Gateway manager > `poc-canary` > Data plane nodes debe aparecer el nodo conectado.

### 5. Configurar GitHub Actions (una sola vez)

En el repo: **Settings > Secrets and variables > Actions**

- Secret `KONNECT_TOKEN`: idealmente un **System Account Token** (no tu token personal) con rol de admin solo sobre este control plane.
- Variables opcionales: `KONNECT_CP_NAME` (default `poc-canary`), `KONNECT_REGION` (default `us`).

Haz el primer sync con **Actions > canary-release > Run workflow**. A partir de ahí la configuración entra al CP y el DP la recibe en segundos.

### 6. Variantes y extras

Para la demo principal usa la sección **Demo en vivo**. Aquí están las piezas sueltas.

Terminal 1, tráfico en vivo:

```powershell
.\scripts\traffic.ps1 -Loop            # bash: LOOP=1 ./scripts/traffic.sh 100
```

Cuenta las respuestas por el header `X-Service-Runtime` que devuelve cart-service (`spring-boot/...` = v1, `quarkus/...` = v2). Por defecto llama a `/version`; con `-Url http://localhost:8000/products` usa un endpoint de negocio.

Lo que hace de esta demo una migración de verdad: crea un carrito (`POST /carts`) y consúltalo varias veces. Unas respuestas vienen de Spring y otras de Quarkus, y el carrito es el mismo porque las dos versiones comparten la base.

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

Rate limiting en vivo: el plugin `rate-limiting` de `cart-api` permite 80 req/s por IP. El loop manda ráfagas de 100 requests en ~1.2 s (~85 req/s), así que la columna `429` muestra unas cuantas respuestas rechazadas por Kong (no por el backend). Cambiar `second` en `kong/kong.yaml` por PR ajusta el límite en vivo.

Variante con el plugin oficial **Canary Release** (ruta aparte `/plugin`, no afecta lo anterior). El 20 % de los **usuarios** (header `X-User-Id`) va a v2, y siempre los mismos:

```powershell
.\scripts\traffic.ps1 -Url http://localhost:8000/plugin/version -Users 20 -Loop
# bash: USERS=20 LOOP=1 ./scripts/traffic.sh 100 http://localhost:8000/plugin/version
```

La línea agrega `usuarios en v2 N/20` (~4) y `mixtos`, que cuenta los usuarios que vieron v1 y v2 en la misma ronda: con afinidad debe ser 0. Con los pesos del upstream un usuario salta entre versiones; con el plugin no. Requiere que el plan de Konnect incluya plugins Enterprise.

Buenas prácticas que muestra esta variante:

- **Fallback automático:** cada versión vive detrás de su propio Upstream (`cart-v1-upstream` y `cart-v2-upstream`) con health check activo, y el plugin tiene `upstream_fallback: true`. Prueba: detén cart v2 y en unos 10 s `usuarios en v2` cae a 0 sin errores, porque esos usuarios vuelven a v1. Al levantar v2 regresan solos.
- **Forzar la versión (QA o soporte):** `-Header "X-Canary: always"` manda a v2 y `"X-Canary: never"` a v1, sin importar el porcentaje.
- **El porcentaje se sube por PR**, no con una rampa por tiempo, porque el plugin no mira métricas de error.

Observabilidad: el dashboard **"PoC canary – cart-service"** de Konnect Analytics también es código (`analytics/dashboard.json`). Un PR que lo cambie corre `plan` y el merge corre `apply` (workflow `analytics-dashboard`, script `scripts/sync-dashboard.sh`). Muestra requests, tasa de error, latencia p95, tráfico por ruta (pesos vs header vs plugin), códigos de respuesta con los 429 y la latencia de Kong frente a la del backend. Konnect no separa por target del upstream: el reparto v1/v2 se ve en `traffic.ps1` y en el Grafana local del paso 7.

### 7. Observabilidad local: Grafana con el dashboard del canary

Konnect Analytics no separa el tráfico por Target, así que no puede mostrar el reparto v1/v2. Este perfil levanta, en tu Docker, un stack de observabilidad que sí lo hace, con todo como código:

```mermaid
flowchart LR
  dp[Kong DP<br/>plugin opentelemetry<br/>plugin prometheus] -- "OTLP/HTTP: trazas + access logs" --> col[OTel Collector]
  col -- trazas --> tempo[(Tempo)]
  col -- logs --> loki[(Loki)]
  col -- "kong_canary_requests_total<br/>(conector count)" --> prom[(Prometheus)]
  prom -- "scrape :8100/metrics" --> dp
  tempo & loki & prom --> graf[Grafana :3000<br/>dashboard Canary release]
```

```powershell
docker compose --profile observability up -d     # DP + collector + Prometheus + Tempo + Loki + Grafana
docker compose --profile observability ps        # todo "running"; kong-dp "healthy"
start http://localhost:3000                      # abre directo el dashboard (sin login: solo demo local)
.\scripts\traffic.ps1 -Loop                      # terminal 1: tráfico por pesos
.\scripts\traffic.ps1 -Url http://localhost:8000/plugin/version -Users 20 -Loop   # terminal 2: afinidad
```

Los plugins `prometheus` y `opentelemetry` se aplican como todo lo demás: están al final de `kong/kong.yaml` y entran con el PR + decK sync. Las variables `KONG_TRACING_*` del data plane ya vienen en `docker-compose.yml` (si cambias el compose, `docker compose up -d` recrea el contenedor).

**Qué muestra el dashboard "Kong · Canary release"** (`observability/grafana/dashboards/canary-release.json`):

| Panel | Pregunta que responde | Fuente |
|---|---|---|
| % del tráfico en v2, reparto apilado al 100 % | ¿Cuánto tráfico está atendiendo v2 ahora? | `kong_canary_requests_total` (access logs → Prometheus) |
| Reparto por variante | ¿Cómo reparte cada ruta? pesos 95/5, header 100 % v2, plugin 20 % de usuarios | ídem, por `kong_route_name` |
| Errores 5xx y latencia p50/p95 por versión | ¿v2 está tan sana como v1? Si no, rollback | Prometheus y Loki (`kong.latency.upstream`) |
| Respuestas por código | ¿Cuántos 429 pone el rate limiting? | plugin prometheus (`kong_http_requests_total`, `source=kong`) |
| Salud de cada Target | ¿El health check sacó a v2 del reparto? | plugin prometheus (`kong_upstream_target_health`) |
| Afinidad | ¿El plugin canary deja a cada usuario siempre en la misma versión? Compara con `cart-route`, donde se mezclan | Loki (`X-User-Id` del access log) |
| Access logs y trazas | ¿Qué pasó en una request concreta? Del log saltas a la traza | Loki y Tempo |

**Conceptos de observabilidad que usa:**

| Concepto | Qué es | Por qué importa aquí |
|---|---|---|
| **Plugin prometheus** | Expone métricas del gateway en `/metrics` de la Status API (`:8100`). | Cuenta requests, códigos y latencias por Service/Route, y la salud de cada Target. Con Konnect se lee en la Status API porque el DP híbrido no tiene Admin API. **No** cuenta requests por Target. |
| **Plugin opentelemetry** | Envía trazas, access logs y logs de runtime por OTLP (estándar abierto). | El access log trae los headers de respuesta (`X-Service-Runtime`, `X-Service-Version`) y el puerto del Target (`kong.upstream.try.1.port`): con eso sí se ve el reparto real v1/v2. |
| **tracing_instrumentations** | Config del DP (`KONG_TRACING_INSTRUMENTATIONS`) que activa los spans internos de Kong. | Sin ella el plugin no tiene trazas que enviar. El span `kong.balancer` muestra qué Target eligió Kong. `KONG_TRACING_SAMPLING_RATE=1.0` traza el 100 % (en producción se baja). |
| **Span / traza** | Una traza es el recorrido de una request; cada paso (router, plugin, balanceador) es un span. | Explica *por qué* una request fue lenta o a qué versión fue. |
| **OTel Collector** | Agente que recibe, transforma y reenvía telemetría. | Desacopla a Kong de los backends: Kong habla OTLP y el collector decide si va a Tempo, Loki, Prometheus o a un SaaS. Aquí además **borra credenciales** de los logs (`apikey`, `Authorization`, cookies) y deriva la métrica por versión. |
| **Prometheus / Loki / Tempo** | Bases de métricas, logs y trazas. | Equivalentes gestionados: Grafana Cloud, Amazon Managed Prometheus + CloudWatch/X-Ray, Azure Monitor, Google Cloud Monitoring/Trace, Datadog o Dynatrace. Cambiar de destino es cambiar el exporter del collector. |
| **Provisioning de Grafana** | Datasources y dashboards definidos en archivos. | Nada se crea a mano: `observability/grafana/provisioning`. Si ajustas el dashboard en la UI, exporta el JSON y súbelo por PR. |
| **Propagación W3C (`traceparent`)** | Header estándar con el trace id, el id del span padre y si la traza está muestreada. | Kong lo inyecta hacia cart-service (`propagation.inject: [w3c]`); el backend lo lee y sus spans quedan como hijos de `kong.balancer`. Sin propagación cada lado crea una traza distinta y no se pueden unir. |
| **Baggage (W3C)** | Pares clave=valor que viajan con la traza (header `baggage`) de servicio en servicio. | Está activo en v1 y v2 (`tracecontext,baggage`) por si cart-service llama a otro servicio. Kong no copia el correlation id a baggage, por eso se lleva como atributo. No pongas datos sensibles: viaja en claro. |
| **Correlation id** | Id de negocio de la request (`X-Request-ID`) que pone el plugin correlation-id. | Se busca igual en todos lados con el nombre `correlation_id`: access log de Kong (lo deriva el collector), logs y spans de v1 y v2. |
| **MDC** | *Mapped Diagnostic Context*: un mapa por hilo que el logger agrega a cada línea. | v1 (Logback) y v2 (JBoss Logging) guardan ahí `trace_id`, `span_id` y `correlation_id`: cada log queda atado a su traza sin pasar ids por el código. |

### Trazas de punta a punta: Kong → cart-service v1 / v2

Antes la traza terminaba en `kong.balancer` porque los backends no estaban instrumentados. Ahora
v1 (OpenTelemetry Java agent) y v2 (`quarkus-opentelemetry`) leen el `traceparent` de Kong y
envían sus spans y logs al mismo collector (`host.docker.internal:4318`). Ver el README de
cart-service.

```mermaid
sequenceDiagram
  participant C as Cliente
  participant K as Kong DP
  participant S as cart-service v1/v2
  participant O as OTel Collector
  C->>K: GET /version
  K->>S: traceparent: 00-<trace_id>-<span kong.balancer>-01<br/>X-Request-ID: <correlation id>
  S-->>K: 200 + X-Service-Version
  K-->>O: spans kong.* + access log (trace_id, correlation_id)
  S-->>O: spans GET /version, SQL + logs (trace_id, correlation_id)
  O-->>O: Tempo (una sola traza) / Loki
```

```powershell
# 1. Kong: mergear el PR; el workflow canary-release corre deck gateway sync contra Konnect

# 2. Collector y Grafana leen archivos montados: "up -d" NO los recarga, hay que reiniciarlos
docker compose --profile observability up -d
docker compose --profile observability restart otel-collector grafana

# 3. cart-service (repo aparte): reconstruir y recrear v1 y v2 con la telemetría
docker compose up -d --build --force-recreate cart-v1 cart-v2

# 4. Generar tráfico y abrir Grafana -> Explore -> Tempo
.\scripts\traffic.ps1 -Url http://localhost:8000/version -Users 5
```

Consultas útiles en Grafana → Explore:

| Qué | Dónde | Consulta |
|---|---|---|
| Trazas que llegaron a v2 | Tempo (TraceQL) | `{resource.service.name="cart-service" && resource.service.version="2.0.0"}` |
| La traza de un correlation id | Tempo | `{span.correlation_id="<X-Request-ID de la respuesta>"}` |
| Todos los logs de un correlation id | Loki | `{service_name=~"kong-dp\|cart-service"} \| correlation_id="<id>"` |
| Logs de la app con su traza | Loki | `{service_name="cart-service"}`: el botón *Ver traza en Tempo* sale del `trace_id` |

Desde una traza, *Logs for this span* trae los logs de Kong y de cart-service de esa misma request.
cart-service solo traza lo que Kong trazó (`parentbased_always_off`), así que con
`KONG_TRACING_SAMPLING_RATE=0.1` también v1 y v2 guardan el 10 %.

Notas:

- **Sin el perfil**, el data plane sigue sirviendo tráfico normal; el plugin opentelemetry solo registra avisos porque no encuentra `otel-collector`. Para la demo en Konnect sin Grafana puedes ignorarlos.
- Puertos usados en tu equipo: 3000 (Grafana), 9090 (Prometheus), 3100 (Loki), 3200 (Tempo), 4318 (OTLP) y 5665 (dashboard web de k6, opcional). Versiones fijadas en `docker-compose.yml`, cambiables con `GRAFANA_VERSION`, `OTELCOL_VERSION`, etc. en `.env`.
- Requiere Kong Gateway 3.13 o superior (access logs del plugin opentelemetry). El DP usa 3.15.
- Grafana entra sin login como Admin: es solo para tu equipo. No expongas el puerto 3000 en una red compartida.

### 8. Pruebas de carga con k6 (usuarios virtuales en vez del loop de PowerShell)

`traffic.ps1` sirve para *ver* el reparto en la terminal. Para una demo seria o una preventa usa **k6** (Grafana Labs, open source): simula usuarios con un flujo de negocio real, controla la carga con precisión y define criterios de aceptación. Corre en contenedor, sin instalar nada:

```powershell
# 1) Smoke: ¿funciona todo? (2 usuarios, 30 s). Córrelo siempre primero.
docker compose --profile observability --profile loadtest run --rm k6 run /scripts/canary.js

# 2) Load: carga normal (~10 flujos de compra/s ≈ 50 req/s). Mueve los pesos mientras corre.
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load -e DURATION=10m /scripts/canary.js

# Elige la VARIANTE del canary con -e TARGET:
#   weighted (por defecto)  /products, /carts...      pesos del Upstream (95/5, 50/50...): reparte por request
#   plugin                  /plugin/products...       plugin canary: 20 % de USUARIOS, sticky por X-User-Id
#   header                  X-Canary: always          ruta A/B: todo a v2
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load -e TARGET=plugin /scripts/canary.js

# Otros: -e SCENARIO=stress | spike | soak ; -e CHECKOUT_RATIO=0.1 (10 % hace checkout y gasta stock)
```

Con `TARGET=plugin` k6 además valida la afinidad: `users_on_v2` (debe acercarse al 20 % configurado; con pocos usuarios varía) y el threshold `affinity_breaks: count==0` (ningún usuario ve v1 y v2 mezcladas; si pasa, la prueba falla). Ojo: el 20 % del plugin es de **usuarios**, no de requests; sin `TARGET=plugin` k6 va a la ruta por pesos y ves el % del Upstream (por ejemplo 5 %).

Si `affinity_breaks` sale mayor que 0, k6 imprime `afinidad rota: k6-user-N quarkus -> spring-boot a las <hora>`. La causa más común es `upstream_fallback: true`: si el health check activo marca v2 como no sano un momento (por ejemplo dos timeouts de `/health/readiness`), los usuarios de v2 pasan a v1 y vuelven cuando v2 sana, es decir, 2 cambios por usuario. Es el fallback funcionando, no un error del plugin. Para confirmarlo:

```powershell
# ¿Kong marcó v2 como no sano durante la prueba?
docker logs kong-dp 2>&1 | Select-String "unhealthy|healthy"
```

En Grafana (Explore → Loki) el recorrido de un usuario: `{service_name="kong-dp"} | canary_user="k6-user-12"`, y en el dashboard del canary el panel "Targets caídos".

**Ver los resultados de k6: dos opciones nativas**

| | Opción 1: web dashboard de k6 | Opción 2: dashboard oficial de k6 en Grafana |
|---|---|---|
| Qué es | UI que trae el binario de k6, sin instalar nada | Dashboard "k6 OpenTelemetry Prometheus" del repo grafana/k6, provisionado como código |
| Dónde | http://localhost:5665 mientras corre + reporte HTML al terminar | Grafana → carpeta Kong PoC → "k6 · OpenTelemetry (dashboard oficial de k6)" |
| Fuerte en | Reporte autocontenido para enviar a un cliente; cero infraestructura | Histórico, comparar corridas (`testid`), junto a las métricas de Kong y del canary |
| Débil en | Solo vive durante la prueba (o el HTML); no cruza con Kong | Necesita el perfil observability |

```powershell
# Opción 1: web dashboard en vivo + reporte HTML en k6\reports\
$env:K6_WEB_DASHBOARD="true"; $env:K6_WEB_DASHBOARD_EXPORT="/reports/load-plugin.html"
docker compose --profile observability --profile loadtest run --rm --service-ports k6 run -e SCENARIO=load -e TARGET=plugin /scripts/canary.js
start http://localhost:5665            # mientras corre
start .\k6\reports\load-plugin.html    # al terminar
Remove-Item Env:K6_WEB_DASHBOARD, Env:K6_WEB_DASHBOARD_EXPORT

# Opción 2: dashboard oficial en Grafana (corre k6 normal y filtra por "Test ID", p. ej. load-plugin)
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load -e TARGET=plugin /scripts/canary.js
start "http://localhost:3000/d/k6-otel-oficial"
```

`--service-ports` es necesario en la opción 1 porque `docker compose run` no publica puertos por defecto. El dashboard oficial viene de `grafana/k6` (`examples/docker-compose/opentelemetry`, licencia AGPL-3.0 del repo); se le corrigieron dos nombres de métricas (`k6_http_reqs`, `k6_dropped_iterations`) para que coincidan con lo que exporta k6 2.4.

**Requests muy lentas o `dropped_iterations`**: k6 corta cada request a los 10 s (`-e REQUEST_TIMEOUT=10s`; el valor por defecto de k6 y de Kong hacia el upstream es 60 s). Una request colgada retiene a un usuario virtual y k6 se queda sin VUs para iniciar iteraciones (`dropped_iterations`). Para encontrar la causa, en Grafana → Explore → Tempo busca `{resource.service.name="kong-dp" && duration > 5s}`: el span `kong.balancer` dice a qué versión (puerto 8081/8082) fue y cuánto tardó el backend.


Qué hace `k6/canary.js`:

- **Un VU = un usuario** con `X-User-Id: k6-user-N` estable, así el plugin canary puede mantenerlo en su versión (afinidad).
- **Flujo de negocio**: catálogo → crear carrito → agregar producto → ver carrito → checkout opcional. Como v1 y v2 comparten Postgres, un carrito creado en Spring se lee en Quarkus sin problema: el check `mismo carrito` lo comprueba.
- **Think time** aleatorio entre pasos (0,5 a 2 s): sin pausas no simulas personas sino un ataque.
- **Por versión**: cada respuesta se etiqueta con `X-Service-Runtime`, así k6 mide errores y latencia de v1 y v2 por separado (`canary_errors`, `canary_latency`).
- **Thresholds** (criterios de aceptación): fallas técnicas < 1 %, p95 < 500 ms, checks > 99 %, y v2 con < 1 % de errores y p95 < 300 ms. Si v2 pasa del 5 % de errores, k6 **aborta** la prueba: es el mismo criterio que usarías para el rollback. k6 sale con código ≠ 0 si un threshold falla, así que sirve como *quality gate* en CI.
- **429 y 422 no son fallas técnicas**: el 429 es Kong protegiendo (se mide aparte, `rate_limited`) y el 422 es una regla de negocio (sin stock).
- Las métricas salen por **OpenTelemetry** (`--out opentelemetry`, OTLP gRPC) al mismo OTel Collector que recibe a Kong, que las expone a Prometheus; aparecen en la fila **"Prueba de carga k6"** del dashboard, junto a lo que mide Kong.

**Buenas prácticas de pruebas de carga** (y dónde las aplica este script):

| Tipo | Para qué | Aquí |
|---|---|---|
| **Smoke** | Validar script y entorno con carga mínima | `SCENARIO=smoke` (por defecto) |
| **Load** | Comportamiento con la carga normal esperada | `load`: rampa 1 min, meseta, bajada |
| **Stress** | Encontrar el punto de quiebre por encima de lo normal | `stress`: hasta ~40 flujos/s; verás 429 del rate limiting |
| **Spike** | Pico súbito y recuperación | `spike` |
| **Soak** | Fugas (memoria, conexiones) con carga moderada por horas | `soak` (30 min por defecto; útil para comparar JVM vs Quarkus nativo) |

- **Modelo abierto vs cerrado**: los escenarios load/stress/spike/soak usan `arrival-rate` (k6 inicia N flujos por segundo aunque el sistema se ponga lento, como usuarios reales). El modelo cerrado (`vus`) esconde la degradación porque los usuarios esperan.
- **Rampa de subida y bajada**: nunca arranques en frío con toda la carga; mide en la meseta.
- **Datos de prueba**: usa SKUs con stock alto y checkout opcional; el checkout gasta inventario real de la base compartida. Para repetir, reinicia la base de cart-service (`docker compose down -v`).
- **Mide desde los dos lados**: k6 (lo que siente el cliente) y Kong/backends (lo que pasa adentro). La diferencia es red + gateway.
- **Un solo origen = una sola IP**: el rate limiting es por IP (80 req/s), así que k6 lo alcanza antes que cientos de clientes reales. En stress es lo que queremos ver; para medir capacidad pura, sube el límite por PR o usa `limit_by: header`.
- **Nunca contra producción ni contra un cliente sin acuerdo escrito** (ventana, volumen, contactos y criterio de parada). Una prueba de carga no avisada es indistinguible de un ataque DoS.
- **Corre el generador cerca pero fuera del sistema bajo prueba**: aquí comparten tu equipo, así que los números sirven para comparar v1 vs v2, no como capacidad absoluta.

### 9. Demo de caos: v2 falla y Kong la saca del reparto

Toxiproxy (Shopify) es un proxy TCP que está **siempre** entre Kong y cart v2 (`kong-dp → toxiproxy:18082 → host.docker.internal:8082`). Sin caos es transparente (< 1 ms). `scripts/chaos.ps1` le inyecta fallos en vivo por su API (`localhost:8474`, solo accesible desde tu equipo) y marca el inicio y el fin en Grafana (franjas rojas "Caos").

**Conceptos**

| Concepto | Qué hace en Kong | Aquí |
|---|---|---|
| **Health check activo** | Kong llama a `/health/readiness` de cada Target cada pocos segundos, haya tráfico o no. | Sano: cada 3 s. Caído: cada 2 s. Fuera con 2 fallos de conexión, 2 respuestas de error o 3 timeouts (> 2 s). Vuelve con 2 chequeos OK seguidos. Es lo único que **devuelve** un Target al reparto. |
| **Health check pasivo (circuit breaker)** | Kong mira las respuestas del tráfico real: si un Target acumula fallos lo saca al instante, sin esperar al chequeo activo. Es el "interruptor" que abre el circuito para dejar de golpear un backend roto. | Fuera con 2 conexiones fallidas, 3 timeouts o 5 respuestas 500/503 seguidas. |
| **Fallback del plugin canary** | `upstream_fallback: true`: si el Upstream de v2 no tiene Targets sanos, los usuarios del canary van a v1. | Los usuarios de v2 pasan a v1 mientras dure el caos y vuelven solos cuando v2 sana. |
| **Reparto por pesos** | El balanceador simplemente deja de elegir el Target caído; con `retries` Kong reintenta en el otro Target. | En la ruta por pesos el cliente casi no ve errores: Kong reintenta en v1. |

Lento no es caído: 300 ms de más no llegan al timeout de 2 s, así que **no** hay redirección (modo `latency`). Para que Kong saque a v2 tiene que rechazar conexiones (`down`) o pasar del timeout (`slow`).

**Pasos de la demo** (tres ventanas de PowerShell)

```powershell
# 0. Una vez, tras el merge: Kong apunta a Toxiproxy (lo aplica el workflow de decK) y el compose lo levanta
git pull
docker compose --profile observability up -d
start "http://localhost:3000/d/kong-canary-release"

# 1. Ventana A: carga con usuarios sticky del plugin (CHAOS=true relaja los thresholds: se esperan cambios de versión)
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load -e TARGET=plugin -e CHAOS=true -e DURATION=10m /scripts/canary.js

# 2. Ventana B, con la carga estable (~2 min): romper v2
.\scripts\chaos.ps1 down              # o: .\scripts\chaos.ps1 slow   |   .\scripts\chaos.ps1 latency
.\scripts\chaos.ps1 status            # Toxiproxy + salud de Targets según Kong

# 3. Ver en Grafana: "Salud de cada Target" cae, "Usuarios por versión" pasa todo a v1, franja roja "Caos ON"
#    Ventana C (opcional): docker logs -f kong-dp 2>&1 | Select-String "healthcheck"

# 4. Recuperar v2 (o usa -Seconds 60 en el paso 2 para que vuelva sola)
.\scripts\chaos.ps1 off
```

Qué esperar. Los tiempos y la ruta por pesos los medí con Kong 3.15 DB-less y backends simulados; la fila del plugin es lo esperado según su configuración, porque el plugin canary es Enterprise y no estaba en esa prueba:

| Modo | Qué rompe | Kong saca a v2 | El usuario ve |
|---|---|---|---|
| `down` | Conexiones rechazadas | Al instante con tráfico (pasivo: 2 fallos); ~6 s solo con el activo | Ruta por pesos: 0 errores (reintento en v1). Plugin: unos pocos 502 de usuarios de v2 hasta que abre el circuito; luego fallback a v1 |
| `slow` | +3000 ms (`-LatencyMs`) | ~10 s (3 timeouts del activo) | Requests lentas a v2 hasta que sale del reparto |
| `latency` | +300 ms | Nunca: no llega al timeout | Panel de latencia de v2 sube; el reparto no cambia |
| `jitter` | 200 ± 800 ms por respuesta (recortado en 0) | Nunca con los valores por defecto (máximo 1 s < timeout de 2 s) | Medido: v2 p50 ~100 ms, p95 ~900 ms, p99 ~980 ms; v1 sigue en 1-2 ms |
| `off` | — | Vuelve en ~3-6 s (2 chequeos OK) | Los usuarios sticky de v2 regresan a v2 |

En k6 con `TARGET=plugin`, cada usuario de v2 suma 2 en `affinity_breaks` (v2 → v1 → v2): es el fallback funcionando.

**Latencia de cola (p99) con `jitter`.** Toxiproxy suma a cada respuesta de v2 un retraso uniforme entre `base - jitter` y `base + jitter`; lo negativo queda en 0. Con 200 ± 800 ms, ~37 % de las respuestas no se retrasan y el resto se reparte entre 0 y 1 s: la mediana casi no se mueve, pero el p95 y el p99 se disparan. Es el caso típico en el que un promedio "se ve bien" y un usuario de cada cien espera un segundo. Los umbrales:

- **Máximo por debajo de 2 s** (timeout del health check activo): v2 se degrada pero sigue en el reparto. Con `-LatencyMs 1200 -JitterMs 1000` el máximo llega a 2,2 s y algunos chequeos dan timeout; con 3 seguidos Kong saca a v2 un momento (caso extremo, a propósito).
- **k6 corta cada request a los 10 s** (`REQUEST_TIMEOUT`), muy lejos del jitter: no verás timeouts del cliente salvo que subas mucho la base.
- **Kong espera al backend hasta 60 s** (`read_timeout` por defecto del Service), así que no genera 504 en esta demo.

```powershell
.\scripts\chaos.ps1 jitter                                    # 200 ± 800 ms
.\scripts\chaos.ps1 jitter -LatencyMs 1200 -JitterMs 1000     # caso extremo: roza el timeout del health check
.\scripts\chaos.ps1 off
```

En Grafana, fila **"Latencia de cola (p99) y casos borde"**: p50/p95/p99 por versión medidos por Kong (con la franja roja del timeout del health check), los percentiles de todo el rango, las requests de más de 1 s y los 5xx por versión, y los mismos percentiles vistos desde k6.

### 10. Insomnia

- **Import rápido:** Insomnia > Import > `insomnia/canary-collection.yaml` (colección y entorno) u `openapi/cart-api.yaml` (contrato de cart-service, copia de su `api/openapi.yaml`).
- **Git Sync:** desde Insomnia 12.6 cada proyecto Git Sync es un repositorio Git completo. Si quieres usarlo, conviene un repo propio para el proyecto de Insomnia, no este.

### 11. Limpieza

```powershell
docker compose --profile observability down          # data plane + Toxiproxy + observabilidad (-v borra métricas, logs y trazas)
cd $HOME\dev\cart-service; docker compose down      # backends (agrega -v para borrar la base)
```

El control plane se borra desde konnect-iac-poc (`terraform destroy` o quitándolo de `control_planes`).

Si solo quieres vaciar la configuración sin borrar el CP: `deck gateway reset --select-tag poc-canary` con las variables `DECK_KONNECT_*`.

## Estructura

```
kong/kong.yaml                 # estado deseado de Kong (fuente de verdad)
docker-compose.yml             # capa 2: data plane híbrido (los backends van en el repo cart-service)
demo.ps1                       # la demo en vivo: un comando por paso
scripts/set-canary.ps1|.sh     # cambia pesos (y opcionalmente push)
scripts/traffic.ps1|.sh        # genera tráfico y muestra la distribución
scripts/chaos.ps1              # demo de caos: rompe/recupera v2 vía Toxiproxy y anota en Grafana
chaos/toxiproxy.json           # proxy de Toxiproxy entre Kong y cart v2
scripts/new-dp-cert.ps1        # llave + certificado del DP (openssl en Docker)
scripts/bootstrap-konnect.sh   # alternativa bash a konnect-iac-poc
scripts/sync-dashboard.sh      # plan/apply del dashboard de Konnect Analytics
analytics/dashboard.json       # definición del dashboard (como código)
observability/                 # perfil observability: OTel Collector, Prometheus, Tempo, Loki
observability/grafana/         # datasources y dashboard "Canary release" provisionados como código
k6/canary.js                   # prueba de carga: usuarios virtuales, flujo de compra, thresholds por versión
k6/reports/                    # reportes HTML del web dashboard de k6 (ignorados por Git)
.github/workflows/canary-release.yml        # PR: validate + diff | main: sync
.github/workflows/analytics-dashboard.yml   # PR: plan | main: apply del dashboard
insomnia/  openapi/            # pruebas visuales y contrato de cart-service
```

## Seguridad

- Ningún token ni llave en el repo. El token de Konnect va en GitHub Secrets; la llave del DP en `certs/` (ignorada).
- Para clientes: usa System Accounts con permisos mínimos y el environment `konnect-demo` con aprobación manual antes del sync.
- El OTel Collector borra `Authorization`, `apikey`, `x-api-key` y cookies de los access logs antes de guardarlos (`observability/otel-collector.yaml`). Si agregas otro header sensible, agrégalo ahí.
- El certificado del DP vence al año. Para rotarlo: `.\scripts\new-dp-cert.ps1 -Force` y PR con el nuevo `.crt` en konnect-iac-poc.

## Siguientes pasos posibles

- Plugin **Canary Release**: probar `hash: allow` con `groups` (canary solo para un grupo ACL de testers) y la rampa automática `start`/`duration`/`steps`.
- Afinidad por cliente: `algorithm: consistent-hashing` con `hash_on: header` (por ejemplo `X-Customer-Id`) para que cada cliente se quede en una versión durante el canary.
- Publicar las imágenes de cart-service en un registry (GHCR) para no tener que construirlas localmente.

> Revisa y valida esta PoC antes de presentarla a un cliente.
