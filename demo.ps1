<#
.SYNOPSIS
  Un solo comando por paso para la demo de canary release. Se corre siempre desde esta carpeta.
  No hay que cambiar de repo, ni recordar perfiles de docker compose, ni tener un worktree de v1.

.DESCRIPTION
  ANTES (sin publico)
    .\demo.ps1 preparar      Una vez, o cuando cambie el codigo: construye cart v1 y v2 y descarga imagenes.
    .\demo.ps1 subir         Levanta todo, deja carga constante corriendo, verifica y abre el navegador.

  EN VIVO
    .\demo.ps1 canary 50     Acto 1: crea la rama con v2 al 50 % y abre el pull request en GitHub.
    .\demo.ps1 romper        Acto 2: tumba v2 y mide cuanto tarda Kong en sacarla del reparto.
    .\demo.ps1 recuperar     Acto 2: v2 vuelve y Kong la reincorpora.
    .\demo.ps1 canary 100    Acto 3: v2 recibe todo el trafico (mismo camino: un pull request).

  EN CUALQUIER MOMENTO
    .\demo.ps1 estado        Semaforo: que esta bien y que falta.

  DESPUES
    .\demo.ps1 canary 5      Deja el punto de partida listo para la proxima vez (merge del PR).
    .\demo.ps1 bajar         Apaga todo. No borra la base ni el historial de Grafana.

.PARAMETER NoAbrir
  No abre el navegador: solo imprime las direcciones.

.PARAMETER CartService
  Carpeta del repo cart-service. Por defecto, la carpeta hermana de este repo.
#>
param(
  [Parameter(Position = 0)][ValidateSet("ayuda", "preparar", "subir", "canary", "romper", "recuperar", "estado", "bajar")]
  [string]$Paso = "ayuda",
  [Parameter(Position = 1)][ValidateRange(0, 100)][int]$Porcentaje,
  [switch]$NoAbrir,
  [string]$CartService = ""
)
$ErrorActionPreference = "Stop"

$Repo = $PSScriptRoot
# No va como valor por defecto en param(): en Windows PowerShell 5.1 $PSScriptRoot llega vacio ahi.
if (-not $CartService) { $CartService = Join-Path (Split-Path -Parent $Repo) "cart-service" }
$Grafana = "http://localhost:3000/d/canary-demo?kiosk"
$ImagenV1 = "cart-service:1.1.0-spring"
$ImagenV2 = "cart-service:2.0.0-quarkus"
$Carga = "k6-demo"   # contenedor de k6 con la carga de fondo

# ---------- utilidades ----------
# Windows PowerShell 5.1: con ErrorActionPreference=Stop, redirigir stderr de un .exe lanza error aunque
# el comando haya salido bien (git y docker escriben su progreso en stderr). Por eso aqui no se redirige.
function Invoke-Exe([string]$Exe, [string[]]$Arguments) {
  & $Exe @Arguments | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "Fallo: $Exe $($Arguments -join ' ')" }
}
# Para consultas donde el fallo es una respuesta valida: devuelve la salida y calla stderr.
function Get-Exe([string]$Exe, [string[]]$Arguments) {
  $ErrorActionPreference = "Continue"
  & $Exe @Arguments 2>$null
}
function Invoke-Kong([string[]]$Arguments) {
  Invoke-Exe docker (@("compose", "--project-directory", $Repo, "--profile", "observability", "--profile", "loadtest") + $Arguments)
}
function Invoke-Cart([string[]]$Arguments) {
  Invoke-Exe docker (@("compose", "--project-directory", $CartService, "-f", (Join-Path $CartService "docker-compose.yml")) + $Arguments)
}
function Write-Titulo([string]$Texto) { Write-Host ""; Write-Host "== $Texto" -ForegroundColor Cyan }
function Open-Url([string]$Url) {
  Write-Host "  $Url"
  if (-not $NoAbrir) { Start-Process $Url }
}
function Get-Web([string]$Url) {
  try { Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 3 } catch { $null }
}
function Wait-Que([string]$Texto, [int]$Segundos, [scriptblock]$Condicion) {
  $reloj = [Diagnostics.Stopwatch]::StartNew()
  while ($reloj.Elapsed.TotalSeconds -lt $Segundos) {
    if (& $Condicion) { return [math]::Round($reloj.Elapsed.TotalSeconds, 1) }
    Start-Sleep -Milliseconds 500
  }
  throw "Se agoto la espera ($Segundos s): $Texto"
}
function Test-Docker { Get-Exe docker @("info", "--format", "{{.ServerVersion}}") | Out-Null; $LASTEXITCODE -eq 0 }
function Test-Imagen([string]$Imagen) { Get-Exe docker @("image", "inspect", $Imagen) | Out-Null; $LASTEXITCODE -eq 0 }
function Test-Carga { [bool](Get-Exe docker @("ps", "-q", "--filter", "name=^$Carga$")) }

# ---------- lo que Kong y Git dicen ----------
# Salud de v2 en el Upstream del canary, segun el data plane: $true sana, $false fuera del reparto, $null sin dato.
# Con peso 0 Kong no la chequea (healthchecks_off): cuenta como sana, porque no esta caida.
function Get-SaludV2 {
  $r = Get-Web "http://localhost:8100/metrics"
  if (-not $r) { return $null }
  $lineas = @(("$($r.Content)" -split "`n") | Where-Object {
    $_ -match '^kong_upstream_target_health\{' -and $_ -match 'upstream="cart-upstream"' -and $_ -match 'target="toxiproxy:18082"' -and $_ -match 'state="(healthy|healthchecks_off)"'
  })
  if ($lineas.Count -eq 0) { return $null }
  [bool]($lineas | Where-Object { $_.Trim() -match ' 1$' })
}
function Test-ControlPlane {
  $r = Get-Web "http://localhost:8100/metrics"
  [bool]($r -and "$($r.Content)" -match '(?m)^kong_control_plane_connected(\{[^}]*\})? 1\s*$')
}
# % de v2 configurado en main. Es lo que el pipeline aplico (o esta aplicando) en Konnect.
function Get-PesoGit {
  $texto = (Get-Exe git @("-C", $Repo, "show", "origin/main:kong/kong.yaml")) -join "`n"
  if ($texto -match 'target: [^\n]*# canary:v2[^\n]*\n\s*weight: (\d+)') { [int]$Matches[1] } else { $null }
}
# % de v2 real: requests que respondio cada version en el ultimo minuto.
function Get-RepartoReal {
  $q = '100 * (sum(rate(kong_canary_requests_total{kong_route_name="cart-route",canary_runtime="quarkus"}[1m])) or vector(0)) / sum(rate(kong_canary_requests_total{kong_route_name="cart-route",canary_runtime!="none"}[1m]))'
  $r = Get-Web ("http://localhost:9090/api/v1/query?query=" + [uri]::EscapeDataString($q))
  if (-not $r) { return $null }
  $dato = @(($r.Content | ConvertFrom-Json).data.result)
  if ($dato.Count -eq 0 -or $dato[0].value[1] -eq "NaN") { return $null }
  [math]::Round([double]::Parse($dato[0].value[1], [Globalization.CultureInfo]::InvariantCulture), 1)
}
function Get-RepoWeb {
  $url = "$(Get-Exe git @("-C", $Repo, "remote", "get-url", "origin"))".Trim()
  if ($url -match 'github\.com[:/]+([^/]+)/(.+?)(\.git)?/?$') { "https://github.com/$($Matches[1])/$($Matches[2])" } else { $url }
}

# ---------- pasos ----------
function Assert-Docker {
  if (-not (Test-Docker)) { throw "Docker Desktop no responde. Abrelo, espera a que quede en verde y repite." }
}

# Construye una imagen desde una rama SIN tocar la carpeta de cart-service: exporta la rama a una carpeta
# temporal. Asi no hace falta el worktree cart-service-v1 ni importa en que rama este el repo.
function New-ImagenDesdeRama([string]$Rama, [string]$Imagen) {
  Write-Titulo "Construir $Imagen desde $Rama"
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("canary-" + [guid]::NewGuid().ToString("N"))
  New-Item -ItemType Directory -Path $tmp | Out-Null
  try {
    Invoke-Exe git @("-C", $CartService, "archive", "--format=zip", "-o", "$tmp.zip", "origin/$Rama")
    Expand-Archive -Path "$tmp.zip" -DestinationPath $tmp
    Invoke-Exe docker @("build", "-t", $Imagen, $tmp)
  } finally {
    Remove-Item -Recurse -Force $tmp, "$tmp.zip" -ErrorAction SilentlyContinue
  }
}

function Step-Preparar {
  Assert-Docker
  if (-not (Test-Path (Join-Path $CartService ".git"))) {
    Write-Titulo "Clonar cart-service en $CartService"
    Invoke-Exe git @("clone", ((Get-RepoWeb) -replace '[^/]+$', 'cart-service.git'), $CartService)
  }
  Write-Titulo "Traer lo ultimo de cart-service"
  Invoke-Exe git @("-C", $CartService, "fetch", "origin", "+refs/heads/main:refs/remotes/origin/main", "+refs/heads/release/v1:refs/remotes/origin/release/v1")
  New-ImagenDesdeRama "release/v1" $ImagenV1
  New-ImagenDesdeRama "main" $ImagenV2
  Write-Titulo "Descargar las demas imagenes"
  if (-not (Test-Path (Join-Path $Repo ".env"))) { throw "Falta .env con los endpoints de Konnect. Ver README, 'Instalacion', paso 2." }
  Invoke-Kong @("pull")
  Invoke-Cart @("pull", "postgres")
  Write-Host ""
  Write-Host "Listo. Siguiente:  .\demo.ps1 subir" -ForegroundColor Green
}

function Step-Subir {
  Assert-Docker
  if (-not (Test-Path (Join-Path $Repo ".env"))) { throw "Falta .env con los endpoints de Konnect. Ver README, 'Instalacion', paso 2." }
  if (-not (Test-Path (Join-Path $Repo "certs\tls.key"))) { throw "Falta el certificado del data plane. Corre .\scripts\new-dp-cert.ps1 (README, 'Instalacion', paso 2)." }
  foreach ($i in $ImagenV1, $ImagenV2) { if (-not (Test-Imagen $i)) { throw "Falta la imagen $i. Corre primero:  .\demo.ps1 preparar" } }
  $servicios = @(Get-Exe docker @("compose", "-f", (Join-Path $CartService "docker-compose.yml"), "config", "--services"))
  if ($servicios -notcontains "cart-v2") { throw "$CartService no esta en la rama main (su compose no tiene cart-v2). Corre:  git -C `"$CartService`" checkout main" }
  # Si v1 se levanto antes desde la carpeta cart-service-v1, los nombres de contenedor chocan.
  $esperado = (Split-Path -Leaf $CartService).ToLower()
  foreach ($c in "cart-postgres", "cart-v1", "cart-v2") {
    $info = Get-Exe docker @("inspect", $c)
    if ($LASTEXITCODE -ne 0) { continue }
    $dueno = @(($info -join "`n") | ConvertFrom-Json)[0].Config.Labels.'com.docker.compose.project'
    if ($dueno -ne $esperado) { throw "El contenedor $c es de otra carpeta ('$dueno'). Quitalo una vez y repite:  docker rm -f $c" }
  }

  Write-Titulo "1/4 Backends: Postgres, cart v1 (Spring Boot) y cart v2 (Quarkus)"
  Invoke-Cart @("up", "-d", "--no-build")
  Wait-Que "cart v1 y v2 no responden en :8081 y :8082 (docker logs cart-v1 / cart-v2)" 120 {
    (Get-Web "http://localhost:8081/health/readiness") -and (Get-Web "http://localhost:8082/health/readiness")
  } | Out-Null

  Write-Titulo "2/4 Data plane de Kong, Toxiproxy y Grafana"
  Invoke-Exe docker @("compose", "--project-directory", $Repo, "--profile", "observability", "up", "-d")
  Invoke-RestMethod -Method Post -Uri "http://localhost:8474/reset" -UserAgent "demo.ps1" | Out-Null   # sin caos de un ensayo anterior
  Wait-Que "Kong no sirve /version en :8000. Revisa  docker logs kong-dp  y que el nodo aparezca conectado en Konnect" 90 { Get-Web "http://localhost:8000/version" } | Out-Null
  Wait-Que "Kong no marca v2 como sana" 30 { (Get-SaludV2) -eq $true } | Out-Null

  Write-Titulo "3/4 Carga constante de fondo (k6)"
  if (Test-Carga) { Write-Host "  Ya estaba corriendo." }
  else {
    Get-Exe docker @("rm", "-f", $Carga) | Out-Null
    Invoke-Kong @("run", "-d", "--rm", "--name", $Carga, "k6", "run", "-e", "SCENARIO=demo", "-e", "CHAOS=true", "/scripts/canary.js")
  }
  Wait-Que "Prometheus no ve trafico por version (docker logs $Carga)" 90 { (Get-RepartoReal) -gt 0 -or ((Get-PesoGit) -eq 0 -and $null -ne (Get-RepartoReal)) } | Out-Null
  Wait-Que "Grafana no responde en :3000" 60 { Get-Web "http://localhost:3000/api/health" } | Out-Null

  Write-Titulo "4/4 Verificacion"
  $ok = Step-Estado
  if (-not $ok) { throw "Hay puntos en rojo: resuelvelos antes de presentar." }
  Write-Host ""
  Write-Host "Todo listo. Pestanas para proyectar:" -ForegroundColor Green
  Open-Url $Grafana
  Open-Url "$(Get-RepoWeb)/pulls"
  Write-Host "En vivo:  .\demo.ps1 canary 50   ->   romper   ->   recuperar   ->   canary 100"
}

function Step-Estado {
  $script:bien = $true
  function Write-Punto([bool]$Ok, [string]$Nombre, [string]$Detalle, [switch]$SoloAviso) {
    if ($Ok) { $marca = "[OK]"; $color = "Green" }
    elseif ($SoloAviso) { $marca = "[OJO]"; $color = "Yellow" }
    else { $marca = "[FALLA]"; $color = "Red"; $script:bien = $false }
    Write-Host ("  {0,-7} {1,-22} {2}" -f $marca, $Nombre, $Detalle) -ForegroundColor $color
  }

  if (-not (Test-Docker)) { Write-Punto $false "Docker" "no responde: abre Docker Desktop"; return $false }
  foreach ($v in @(@("cart v1", 8081, "spring"), @("cart v2", 8082, "quarkus"))) {
    $r = Get-Web "http://localhost:$($v[1])/version"
    $runtime = if ($r) { "$($r.Headers['X-Service-Runtime'])" } else { "no responde en :$($v[1])" }
    Write-Punto ($runtime -like "$($v[2])*") $v[0] $runtime
  }
  Write-Punto ([bool](Get-Web "http://localhost:8000/version")) "Kong" "proxy en http://localhost:8000"
  Write-Punto (Test-ControlPlane) "Konnect" "data plane conectado al control plane (sin esto el merge no llega)"
  $crt = Join-Path $Repo "certs\tls.crt"
  if (Test-Path $crt) {
    $vence = (New-Object Security.Cryptography.X509Certificates.X509Certificate2 $crt).NotAfter
    Write-Punto ($vence -gt (Get-Date).AddDays(7)) "Certificado del DP" ("vence el {0:yyyy-MM-dd}" -f $vence)
  }
  Write-Punto ((Get-SaludV2) -eq $true) "Salud de v2 en Kong" "si falla: .\demo.ps1 recuperar"
  Write-Punto (Test-Carga) "Carga (k6)" "si falla: .\demo.ps1 subir"
  Write-Punto ([bool](Get-Web "http://localhost:3000/api/health")) "Grafana" $Grafana

  Get-Exe git @("-C", $Repo, "fetch", "-q", "origin", "main") | Out-Null
  $red = $LASTEXITCODE -eq 0
  Write-Punto $red "GitHub" "git fetch (red y credenciales)"
  $git = Get-PesoGit
  $real = Get-RepartoReal
  $cuadra = ($null -ne $git) -and ($null -ne $real) -and ([math]::Abs($git - $real) -le 10)
  Write-Punto $cuadra "% en v2" "main dice $git %, el trafico real es $(if ($null -eq $real) { "desconocido" } else { "$real %" }) (ultimo minuto)" -SoloAviso
  if ($git -ne 5) { Write-Punto $false "Punto de partida" "la demo empieza en 5 %; para volver: .\demo.ps1 canary 5 y merge" -SoloAviso }
  $script:bien
}

# Crea la rama en un worktree temporal desde origin/main: no toca tu rama ni tus archivos sin commit.
function Step-Canary {
  if (-not $script:TienePorcentaje) { throw "Falta el porcentaje. Ejemplo:  .\demo.ps1 canary 50" }
  Invoke-Exe git @("-C", $Repo, "fetch", "-q", "origin", "main")
  if ((Get-PesoGit) -eq $Porcentaje) { Write-Host "main ya tiene v2 al $Porcentaje %: no hay nada que cambiar." -ForegroundColor Yellow; return }

  $rama = "canary/v2-al-$Porcentaje-" + (Get-Date -Format "MMdd-HHmmss")
  $titulo = "canary: v2 (Quarkus) al $Porcentaje%"
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("canary-" + [guid]::NewGuid().ToString("N"))
  Invoke-Exe git @("-C", $Repo, "worktree", "add", "-q", "--detach", $tmp, "origin/main")
  try {
    Push-Location $tmp
    try {
      & (Join-Path $tmp "scripts\set-canary.ps1") $Porcentaje
      Invoke-Exe git @("commit", "-q", "-m", $titulo, "--", "kong/kong.yaml")
      Invoke-Exe git @("push", "-q", "origin", "HEAD:refs/heads/$rama")
    } finally { Pop-Location }
  } finally {
    Invoke-Exe git @("-C", $Repo, "worktree", "remove", "--force", $tmp)
  }
  Write-Host ""
  Write-Host "Rama $rama lista. En GitHub: Create pull request -> ver el diff -> Merge." -ForegroundColor Green
  Open-Url ("{0}/compare/main...{1}?quick_pull=1&title={2}" -f (Get-RepoWeb), $rama, [uri]::EscapeDataString($titulo))
}

function Step-Romper {
  # Con v2 al 100 % no queda otra version que atienda: romperla ahi si tumba el servicio.
  $peso = Get-PesoGit
  if ($peso -eq 0 -or $peso -eq 100) { throw "v2 esta al $peso %. Este paso necesita trafico en las dos versiones, por ejemplo 50 %." }
  & (Join-Path $Repo "scripts\chaos.ps1") down 6>$null
  Write-Host "v2 esta caida." -ForegroundColor Red
  $s = Wait-Que "Kong no saco a v2 del reparto" 30 { (Get-SaludV2) -eq $false }
  Write-Host "Kong saco a v2 del reparto en $s s. v1 atiende todo." -ForegroundColor Green
  Write-Host "Siguiente:  .\demo.ps1 recuperar"
}

function Step-Recuperar {
  & (Join-Path $Repo "scripts\chaos.ps1") off 6>$null
  Write-Host "v2 vuelve a responder." -ForegroundColor Green
  $s = Wait-Que "Kong no reincorporo a v2" 30 { (Get-SaludV2) -eq $true }
  Write-Host "Kong la reincorporo en $s s, con el mismo peso de antes." -ForegroundColor Green
}

function Step-Bajar {
  Assert-Docker
  Get-Exe docker @("rm", "-f", $Carga) | Out-Null
  Invoke-Kong @("down")
  Invoke-Cart @("down")
  Write-Host "Todo apagado. La base y el historial de Grafana se conservan." -ForegroundColor Green
}

$script:TienePorcentaje = $PSBoundParameters.ContainsKey("Porcentaje")
try {
  switch ($Paso) {
    "preparar" { Step-Preparar }
    "subir" { Step-Subir }
    "canary" { Step-Canary }
    "romper" { Step-Romper }
    "recuperar" { Step-Recuperar }
    "estado" { if (-not (Step-Estado)) { exit 1 } }
    "bajar" { Step-Bajar }
    default { (Get-Help $PSCommandPath).description.Text }
  }
} catch {
  # Un mensaje corto y legible: nada de volcados rojos de PowerShell frente al publico.
  Write-Host ""
  Write-Host "ERROR  $($_.Exception.Message)" -ForegroundColor Red
  exit 1
}
