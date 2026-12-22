[← README](../README.md)

# Observabilidad local: Grafana con el dashboard del canary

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

`.\demo.ps1 subir` lo levanta junto con todo lo demás. Trae dos dashboards: **"Kong · Canary en vivo"** (5 paneles, para proyectar) y **"Kong · Canary release"** (el completo).

Los plugins `prometheus` y `opentelemetry` se aplican como todo lo demás: están al final de `kong/kong.yaml` y entran con el PR + decK sync. Las variables `KONG_TRACING_*` del data plane ya vienen en `docker-compose.yml` (si cambias el compose, `docker compose up -d` recrea el contenedor).

**Qué muestra el dashboard "Kong · Canary release"** (`observability/grafana/dashboards/canary-release.json`):

| Panel | Pregunta que responde | Fuente |
|---|---|---|
| % del tráfico en v2, reparto apilado al 100 % | ¿Cuánto tráfico está atendiendo v2 ahora? | `kong_canary_requests_total` (access logs → Prometheus) |
| Errores 5xx y latencia p50/p95 por versión | ¿v2 está tan sana como v1? Si no, rollback | Prometheus y Loki (`kong.latency.upstream`) |
| Respuestas por código | ¿Cuántos 429 pone el rate limiting? | plugin prometheus (`kong_http_requests_total`, `source=kong`) |
| Salud de cada Target | ¿Kong ve sana cada versión? | plugin prometheus (`kong_upstream_target_health`) |
| Afinidad | ¿El plugin canary deja a cada usuario siempre en la misma versión? | Loki (`X-User-Id` del access log) |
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

## Trazas de punta a punta: Kong → cart-service v1 / v2

v1 (OpenTelemetry Java agent) y v2 (`quarkus-opentelemetry`) leen el `traceparent` de Kong y
envían sus spans y logs al mismo collector (`host.docker.internal:4318`). Ver el README de
kong-demo-cart-service.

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

`.\demo.ps1 subir` deja tráfico corriendo: abre Grafana → Explore → Tempo y ya hay trazas. Si cambias los archivos de `observability/`, corre `.\demo.ps1 bajar` y `subir`: con `docker compose up -d` solo, los contenedores no recargan los archivos montados.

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
