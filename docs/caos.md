[← README](../README.md)

# Demo de caos: v2 falla y sus usuarios pasan a v1

Toxiproxy (Shopify) es un proxy TCP que está **siempre** entre Kong y cart v2 (`kong-dp → toxiproxy:18082 → host.docker.internal:8082`). Sin caos es transparente (< 1 ms). `scripts/chaos.ps1` le inyecta fallos en vivo por su API (`localhost:8474`, solo accesible desde tu equipo) y marca el inicio y el fin en Grafana (franjas rojas "Caos").

**Conceptos**

| Concepto | Qué hace en Kong | Aquí |
|---|---|---|
| **Health check activo** | Kong llama a `/health/readiness` de cada Target cada pocos segundos, haya tráfico o no. | Sano: cada 3 s. Caído: cada 2 s. Fuera con 2 fallos de conexión, 2 respuestas de error o 3 timeouts (> 2 s). Vuelve con 2 chequeos OK seguidos. Es lo único que **devuelve** un Target al reparto. |
| **Health check pasivo (circuit breaker)** | Kong mira las respuestas del tráfico real: si un Target acumula fallos lo saca al instante, sin esperar al chequeo activo. Es el "interruptor" que abre el circuito para dejar de golpear un backend roto. | Fuera con 2 conexiones fallidas, 3 timeouts o 5 respuestas 500/503 seguidas. |
| **Fallback del plugin canary** | `upstream_fallback: true`: si el Upstream de v2 no tiene Targets sanos, los usuarios del canary van a v1. | Los usuarios de v2 pasan a v1 mientras dure el caos y vuelven solos cuando v2 sana. |

Lento no es caído: 300 ms de más no llegan al timeout de 2 s, así que **no** hay redirección (modo `latency`). Para que Kong saque a v2 tiene que rechazar conexiones (`down`) o pasar del timeout (`slow`).

**Pasos.** En la demo en vivo basta con `.\demo.ps1 romper` y `.\demo.ps1 recuperar`. Para los otros tipos de fallo, con todo arriba (`.\demo.ps1 subir`):

```powershell
.\scripts\chaos.ps1 slow       # o latency | jitter | down
.\scripts\chaos.ps1 status     # Toxiproxy + salud de Targets según Kong
.\scripts\chaos.ps1 off
```

Qué esperar. Medido en local con Kong 3.15 DB-less y cart v1/v2 reales. El plugin canary pide licencia Enterprise y ahí no la había, así que el reparto y el fallback se midieron con un sustituto que aplica la misma regla (`slow`, `latency` y `jitter` vienen de una medición anterior con backends simulados). Falta confirmarlo con el plugin en Konnect:

| Modo | Qué rompe | Kong marca a v2 caída | El usuario ve |
|---|---|---|---|
| `down` | Conexiones rechazadas | ~1 s con tráfico (pasivo: 2 fallos); ~6 s solo con el activo | 1 request con error en toda la secuencia, justo en el instante de la caída; después, fallback a v1 |
| `slow` | +3000 ms (`-LatencyMs`) | ~10 s (3 timeouts del activo) | Requests lentas a v2 hasta que Kong la marca caída |
| `latency` | +300 ms | Nunca: no llega al timeout | Panel de latencia de v2 sube; los usuarios siguen en v2 |
| `jitter` | 200 ± 800 ms por respuesta (recortado en 0) | Nunca con los valores por defecto (máximo 1 s < timeout de 2 s) | Medido: v2 p50 ~100 ms, p95 ~900 ms, p99 ~980 ms; v1 sigue en 1-2 ms |
| `off` | — | Vuelve en ~3-6 s (2 chequeos OK) | Los usuarios sticky de v2 regresan a v2 |

En k6, cada usuario de v2 suma 2 en `affinity_breaks` (v2 → v1 → v2): es el fallback funcionando.

**Latencia de cola (p99) con `jitter`.** Toxiproxy suma a cada respuesta de v2 un retraso uniforme entre `base - jitter` y `base + jitter`; lo negativo queda en 0. Con 200 ± 800 ms, ~37 % de las respuestas no se retrasan y el resto se reparte entre 0 y 1 s: la mediana casi no se mueve, pero el p95 y el p99 se disparan. Es el caso típico en el que un promedio "se ve bien" y un usuario de cada cien espera un segundo. Los umbrales:

- **Máximo por debajo de 2 s** (timeout del health check activo): v2 se degrada pero sigue atendiendo. Con `-LatencyMs 1200 -JitterMs 1000` el máximo llega a 2,2 s y algunos chequeos dan timeout; con 3 seguidos Kong saca a v2 un momento (caso extremo, a propósito).
- **k6 corta cada request a los 10 s** (`REQUEST_TIMEOUT`), muy lejos del jitter: no verás timeouts del cliente salvo que subas mucho la base.
- **Kong espera al backend hasta 60 s** (`read_timeout` por defecto del Service), así que no genera 504 en esta demo.

```powershell
.\scripts\chaos.ps1 jitter                                    # 200 ± 800 ms
.\scripts\chaos.ps1 jitter -LatencyMs 1200 -JitterMs 1000     # caso extremo: roza el timeout del health check
.\scripts\chaos.ps1 off
```

En Grafana, fila **"Latencia de cola (p99) y casos borde"**: p50/p95/p99 por versión medidos por Kong (con la franja roja del timeout del health check), los percentiles de todo el rango, las requests de más de 1 s y los 5xx por versión, y los mismos percentiles vistos desde k6.
