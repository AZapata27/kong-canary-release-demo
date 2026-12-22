[← README](../README.md)

# Pruebas de carga con k6

**k6** (Grafana Labs, open source) simula usuarios con un flujo de negocio real, controla la carga con precisión y define criterios de aceptación. Corre en contenedor, sin instalar nada. La carga de fondo de la demo en vivo es el escenario `demo`, que lanza `.\demo.ps1 subir`; páralo con `docker rm -f k6-demo` antes de correr otra prueba, porque los dos comparten el rate limit.

```powershell
# 1) Smoke: ¿funciona todo? (2 usuarios, 30 s). Córrelo siempre primero.
docker compose --profile observability --profile loadtest run --rm k6 run /scripts/canary.js

# 2) Load: carga normal (~10 flujos de compra/s ≈ 50 req/s). Mueve el % del canary mientras corre.
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load -e DURATION=10m /scripts/canary.js

# Otros: -e SCENARIO=stress | spike | soak ; -e CHECKOUT_RATIO=0.1 (10 % hace checkout y gasta stock)
```

k6 además valida la afinidad: `users_on_v2` se acerca al % configurado en el plugin (con pocos usuarios varía) y el threshold `affinity_breaks: count==0` falla si algún usuario ve v1 y v2 mezcladas. El % del plugin es de **usuarios**, no de requests.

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
$env:K6_WEB_DASHBOARD="true"; $env:K6_WEB_DASHBOARD_EXPORT="/reports/load.html"
docker compose --profile observability --profile loadtest run --rm --service-ports k6 run -e SCENARIO=load /scripts/canary.js
start http://localhost:5665            # mientras corre
start .\k6\reports\load.html    # al terminar
Remove-Item Env:K6_WEB_DASHBOARD, Env:K6_WEB_DASHBOARD_EXPORT

# Opción 2: dashboard oficial en Grafana (corre k6 normal y filtra por "Test ID", p. ej. load)
docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load /scripts/canary.js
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
