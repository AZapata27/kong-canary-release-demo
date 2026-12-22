// Prueba de carga de la PoC canary con k6 (corre en contenedor: no instalas nada en Windows).
//
// Cada usuario virtual (VU) es un cliente de la tienda con su propio X-User-Id y hace el flujo de
// negocio de cart-service: ver catálogo -> crear carrito -> agregar productos -> consultar carrito
// -> (opcional) checkout. Entre pasos espera como una persona (think time).
//
// Elige el tipo de prueba con -e SCENARIO=smoke|demo|load|stress|spike|soak (por defecto smoke).
// Elige la variante del canary con -e TARGET:
//   weighted (por defecto) -> /products, /carts...   pesos del Upstream (cart-route, p. ej. 95/5)
//   plugin                 -> /plugin/products...    plugin canary: % de USUARIOS, sticky por X-User-Id
//   header                 -> X-Canary: always       ruta A/B, todo a v2 (testers internos)
//
// Ejemplo (PowerShell, desde la raíz del repo):
//   docker compose --profile observability --profile loadtest run --rm k6 run -e SCENARIO=load /scripts/canary.js
import http from 'k6/http';
import { check, group, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://kong-dp:8000';
const TARGETS = {
  weighted: { prefix: '', headers: {} },
  plugin: { prefix: '/plugin', headers: {} },
  header: { prefix: '', headers: { 'X-Canary': 'always' } },
};
const TARGET = __ENV.TARGET || 'weighted';
if (!TARGETS[TARGET]) throw new Error(`TARGET desconocido: ${TARGET}. Usa: ${Object.keys(TARGETS).join(', ')}`);
const PREFIX = __ENV.PATH_PREFIX !== undefined ? __ENV.PATH_PREFIX : TARGETS[TARGET].prefix;
const SCENARIO = __ENV.SCENARIO || 'smoke';
const CHAOS = __ENV.CHAOS === 'true';                        // demo de caos: thresholds relajados
const DURATION = __ENV.DURATION || '';                       // sobreescribe la meseta de load/soak
const CHECKOUT_RATIO = Number(__ENV.CHECKOUT_RATIO || '0');  // 0..1: checkout gasta stock real
const THINK_MIN = Number(__ENV.THINK_MIN || '0.5');
const THINK_MAX = Number(__ENV.THINK_MAX || '2');
// Timeout por request. k6 trae 60 s por defecto (igual que Kong hacia el upstream): una request
// colgada retiene un VU un minuto y provoca dropped_iterations. Mejor fallar rápido y verlo.
const REQUEST_TIMEOUT = __ENV.REQUEST_TIMEOUT || '10s';

// Métricas propias del canary: etiquetadas con la versión que REALMENTE respondió.
const canaryResponses = new Counter('canary_responses');     // {runtime, version}
const canaryLatency = new Trend('canary_latency', true);     // {runtime}  (ms)
const canaryErrors = new Rate('canary_errors');              // {runtime}  5xx del backend
const rateLimited = new Rate('rate_limited');                // 429 de Kong (rate-limiting)
const businessRejects = new Counter('business_rejects');     // 409/422: regla de negocio, no falla técnica
// Afinidad: un usuario (VU) que ya vio una versión y después recibe la otra. Con TARGET=plugin debe
// ser 0 (sticky por X-User-Id). Con weighted es normal que crezca: los pesos reparten por request.
const affinityBreaks = new Counter('affinity_breaks');
const usersOnV2 = new Rate('users_on_v2');                    // % de usuarios cuya primera respuesta fue v2

// 429 y 409/422 son respuestas "esperadas": no cuentan en http_req_failed (que mide fallas técnicas).
http.setResponseCallback(http.expectedStatuses({ min: 200, max: 299 }, 409, 422, 429));

// Escenarios. Modelo ABIERTO (arrival-rate): k6 inicia N iteraciones por segundo aunque el sistema
// se ponga lento, como pasa con usuarios reales. Modelo CERRADO (vus): cada VU espera su respuesta
// antes de seguir, útil para smoke. Cada iteración hace ~4-5 requests.
const SCENARIOS = {
  // Smoke: ¿funciona todo? Pocos usuarios, poco tiempo. Córrelo siempre antes de una prueba grande.
  smoke: { executor: 'constant-vus', vus: 2, duration: DURATION || '30s' },
  // Demo: carga plana de fondo para la demo en vivo (la lanza demo.ps1 subir). ~35 req/s desde el primer
  // segundo y sin rampas: en Grafana solo se mueve lo que tú cambias (pesos o caos). Lejos del rate limit.
  demo: {
    executor: 'constant-arrival-rate', rate: 8, timeUnit: '1s',
    preAllocatedVUs: 60, maxVUs: 150, duration: DURATION || '3h',
  },
  // Load: carga normal esperada. ~10 iteraciones/s ≈ 50 req/s, por debajo del rate limit (80 req/s por IP).
  load: {
    executor: 'ramping-arrival-rate', startRate: 1, timeUnit: '1s',
    preAllocatedVUs: 50, maxVUs: 150,   // VUs listos de antemano: crearlos en caliente causa dropped_iterations
    stages: [
      { target: 10, duration: '1m' },              // rampa de subida (warm-up)
      { target: 10, duration: DURATION || '5m' },  // meseta: aquí se mide
      { target: 0, duration: '30s' },              // rampa de bajada
    ],
  },
  // Stress: por encima de lo normal hasta ver dónde se degrada. Aquí el rate limiting de Kong (429)
  // protege a los backends: es parte de lo que se quiere demostrar.
  stress: {
    executor: 'ramping-arrival-rate', startRate: 5, timeUnit: '1s',
    preAllocatedVUs: 50, maxVUs: 300,
    stages: [
      { target: 10, duration: '1m' },
      { target: 25, duration: '2m' },
      { target: 40, duration: '2m' },
      { target: 0, duration: '1m' },
    ],
  },
  // Spike: pico súbito (campaña, Black Friday) y recuperación.
  spike: {
    executor: 'ramping-arrival-rate', startRate: 2, timeUnit: '1s',
    preAllocatedVUs: 50, maxVUs: 300,
    stages: [
      { target: 2, duration: '30s' },
      { target: 40, duration: '10s' },
      { target: 40, duration: '1m' },
      { target: 2, duration: '10s' },
      { target: 2, duration: '1m' },
    ],
  },
  // Soak: carga moderada por mucho tiempo para ver fugas de memoria o conexiones (GraalVM vs JVM).
  soak: {
    executor: 'constant-arrival-rate', rate: 8, timeUnit: '1s',
    preAllocatedVUs: 30, maxVUs: 100, duration: DURATION || '30m',
  },
};

if (!SCENARIOS[SCENARIO]) throw new Error(`SCENARIO desconocido: ${SCENARIO}. Usa: ${Object.keys(SCENARIOS).join(', ')}`);

export const options = {
  scenarios: { [SCENARIO]: SCENARIOS[SCENARIO] },
  tags: { testid: `${SCENARIO}-${TARGET}${CHAOS ? '-chaos' : ''}` },  // separa corridas en Grafana (variable "testid")
  // Thresholds = criterios de aceptación. Si uno falla, k6 termina con código != 0 (sirve en CI).
  thresholds: CHAOS ? {
    // Demo de caos (-e CHAOS=true): se ESPERAN errores y cambios de versión mientras v2 está caída.
    // Solo se exige que el gateway contenga el daño: pocas fallas y ninguna en v1.
    http_req_failed: ['rate<0.05'],
    'canary_errors{runtime:spring-boot}': ['rate<0.01'],
  } : {
    http_req_failed: ['rate<0.01'],                     // < 1 % de fallas técnicas
    http_req_duration: ['p(95)<500'],                   // p95 total < 500 ms
    checks: ['rate>0.99'],
    // v2 no puede fallar más del 1 %; si pasa del 5 % la prueba se corta (criterio de rollback):
    // no tiene sentido seguir golpeando una versión rota.
    'canary_errors{runtime:quarkus}': ['rate<0.01', { threshold: 'rate<0.05', abortOnFail: true, delayAbortEval: '30s' }],
    'canary_errors{runtime:spring-boot}': ['rate<0.01'],
    'canary_latency{runtime:quarkus}': ['p(95)<300'],   // v2 debe responder tan rápido como se espera
    'canary_latency{runtime:spring-boot}': ['p(95)<300'],
    // Solo con el plugin: ningún usuario puede ver v1 y v2 mezcladas.
    ...(TARGET === 'plugin' ? { affinity_breaks: ['count==0'] } : {}),
  },
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
};

// Datos de prueba: SKUs del seed de cart-service. Solo se agregan productos con stock alto para no
// agotar el inventario de la demo; el checkout (que sí descuenta stock) es opcional.
const SKUS = (__ENV.SKUS || 'CB-004,MS-002,KB-001').split(',');

function headers(userId) {
  return { 'Content-Type': 'application/json', 'X-User-Id': userId, ...TARGETS[TARGET].headers };
}

// Versión que vio cada usuario. Vive en la memoria del VU: cada VU es un usuario estable.
let firstRuntime = null;
function trackAffinity(runtime) {
  if (runtime !== 'spring-boot' && runtime !== 'quarkus') return;
  if (firstRuntime === null) {
    firstRuntime = runtime;
    usersOnV2.add(runtime === 'quarkus');
  } else if (runtime !== firstRuntime) {
    affinityBreaks.add(1);
    // Deja rastro para buscarlo en Loki (canary_user) y Tempo: quién cambió, de qué a qué y cuándo.
    console.warn(`afinidad rota: k6-user-${__VU} ${firstRuntime} -> ${runtime} a las ${new Date().toISOString()}`);
    firstRuntime = runtime;   // cuenta cada cambio una vez
  }
}

function think() {
  sleep(THINK_MIN + Math.random() * (THINK_MAX - THINK_MIN));
}

// Registra la versión que respondió y aplica los checks comunes.
function track(res, name) {
  const runtimeHeader = res.headers['X-Service-Runtime'] || '';
  const runtime = runtimeHeader ? runtimeHeader.split('/')[0] : 'none';   // none = respondió Kong
  const version = res.headers['X-Service-Version'] || 'none';
  if (res.status === 429) {
    rateLimited.add(1);
    return false;
  }
  rateLimited.add(0);
  if (res.status === 409 || res.status === 422) businessRejects.add(1, { step: name });
  canaryResponses.add(1, { runtime, version, step: name });
  canaryLatency.add(res.timings.duration, { runtime, step: name });
  canaryErrors.add(res.status >= 500, { runtime });
  trackAffinity(runtime);
  return check(res, {
    [`${name}: sin error del servidor`]: (r) => r.status < 500,
    [`${name}: respondió v1 o v2 (X-Service-Runtime)`]: () => runtime === 'spring-boot' || runtime === 'quarkus',
  });
}

export default function () {
  const userId = `k6-user-${__VU}`;   // un VU = un usuario estable: así se ve la afinidad del plugin
  const h = { headers: headers(userId), timeout: REQUEST_TIMEOUT };

  let sku = SKUS[Math.floor(Math.random() * SKUS.length)];

  group('1. Ver catálogo', () => {
    const res = http.get(`${BASE_URL}${PREFIX}/products`, { ...h, tags: { name: 'GET /products' } });
    track(res, 'catalogo');
    check(res, { 'catalogo: 200': (r) => r.status === 200 });
  });
  think();

  let cartId;
  group('2. Crear carrito', () => {
    const res = http.post(`${BASE_URL}${PREFIX}/carts`, JSON.stringify({ customerId: userId }),
      { ...h, tags: { name: 'POST /carts' } });
    track(res, 'crear-carrito');
    if (res.status === 200 || res.status === 201) {
      try { cartId = res.json('id'); } catch (e) { cartId = undefined; }
    }
    check(res, { 'crear-carrito: devuelve id': () => !!cartId });
  });
  if (!cartId) return;
  think();

  group('3. Agregar producto', () => {
    const res = http.post(`${BASE_URL}${PREFIX}/carts/${cartId}/items`,
      JSON.stringify({ sku, quantity: 1 }),
      { ...h, tags: { name: 'POST /carts/{id}/items' } });   // tag name agrupa URLs con id variable
    track(res, 'agregar-item');
  });
  think();

  group('4. Ver carrito', () => {
    // El carrito se creó quizá en v1 y se lee quizá en v2: la base es la misma, el carrito también.
    const res = http.get(`${BASE_URL}${PREFIX}/carts/${cartId}`, { ...h, tags: { name: 'GET /carts/{id}' } });
    track(res, 'ver-carrito');
    check(res, { 'ver-carrito: mismo carrito': (r) => r.status !== 200 || r.json('id') === cartId });
  });

  if (Math.random() < CHECKOUT_RATIO) {
    think();
    group('5. Checkout', () => {
      const res = http.post(`${BASE_URL}${PREFIX}/carts/${cartId}/checkout`, null,
        { ...h, tags: { name: 'POST /carts/{id}/checkout' } });
      track(res, 'checkout');   // 422 = sin stock: regla de negocio, no falla técnica
    });
  }
  think();
}
