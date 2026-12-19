<#
.SYNOPSIS
  Demo de caos: rompe cart v2 (Quarkus) a proposito a traves de Toxiproxy y lo devuelve a la normalidad.
  Sirve para ver en vivo como los health checks de Kong sacan a v2 del reparto y como el plugin canary
  hace fallback de esos usuarios a v1. Marca el inicio y el fin en Grafana (franja roja "Caos").

.DESCRIPTION
  Modos:
    down     v2 deja de aceptar conexiones (como si el contenedor se cayera). Con trafico, el chequeo pasivo
             la saca tras 2 conexiones fallidas (casi al instante); sin trafico, el activo en ~6 s.
    slow     v2 responde con -LatencyMs de retraso (por defecto 3000 ms). Supera el timeout de 2 s del
             health check activo: Kong la saca del reparto en ~10 s (3 timeouts). El trafico real que ya iba a v2 se
             vuelve lento mientras tanto.
    latency  v2 mas lenta sin llegar al timeout (por defecto 300 ms). NO hay redireccion: sirve para ver
             la degradacion en el panel de latencia y entender que lento != caido.
    jitter   latencia muy variable en v2: -LatencyMs base (por defecto 200) +/- -JitterMs (por defecto 800),
             recortada en 0. En la prueba local: p50 ~100 ms, p95 ~900 ms, p99 ~980 ms: sirve para ver la cola (p99) y los
             casos borde en Grafana. El maximo (base + jitter = 1 s) queda por debajo del timeout de 2 s del
             health check, asi que NO hay redireccion. Con -LatencyMs 1200 -JitterMs 1000 (hasta 2,2 s) algunos
             health checks dan timeout: con 3 seguidos Kong saca a v2 (caso extremo, a proposito).
    off      quita todo el caos (Toxiproxy /reset). Kong devuelve v2 al reparto tras 2 chequeos OK (~3-6 s).
    status   muestra el estado de Toxiproxy y la salud de los Targets que ve Kong.

.EXAMPLE
  .\scripts\chaos.ps1 down               # v2 caida hasta que corras  .\scripts\chaos.ps1 off
  .\scripts\chaos.ps1 down -Seconds 60   # v2 caida 60 s y luego se recupera sola
  .\scripts\chaos.ps1 slow -LatencyMs 4000
  .\scripts\chaos.ps1 latency
  .\scripts\chaos.ps1 jitter                        # 200 +/- 800 ms: p99 ~980 ms
  .\scripts\chaos.ps1 jitter -LatencyMs 1200 -JitterMs 1000   # caso extremo: roza el timeout
  .\scripts\chaos.ps1 off
  .\scripts\chaos.ps1 status
#>
param(
  [Parameter(Mandatory = $true, Position = 0)][ValidateSet("down", "slow", "latency", "jitter", "off", "status")][string]$Mode,
  [int]$LatencyMs = 0,
  [int]$JitterMs = -1,
  [int]$Seconds = 0,
  [string]$Toxiproxy = "http://localhost:8474",
  [string]$Grafana = "http://localhost:3000",
  [string]$KongStatus = "http://localhost:8100",
  [string]$Proxy = "cart-v2"
)
$ErrorActionPreference = "Stop"

function Invoke-Toxi([string]$Method, [string]$Path, $Body = $null) {
  # Toxiproxy rechaza User-Agents de navegador ("Mozilla/..."), y PowerShell manda uno asi por defecto.
  $req = @{ Method = $Method; Uri = "$Toxiproxy$Path"; ContentType = "application/json"; UserAgent = "chaos.ps1" }
  if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 5 -Compress) }
  Invoke-RestMethod @req
}

# Anotacion en Grafana: aparece como marca roja en los dashboards del canary y de k6.
function Add-Annotation([string]$Text, [string[]]$Tags) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $body = @{ time = $now; tags = @("chaos") + $Tags; text = $Text } | ConvertTo-Json -Compress
  try {
    # Bytes UTF-8: Windows PowerShell 5.1 manda los strings en Latin-1 y Grafana espera UTF-8.
    Invoke-RestMethod -Method Post -Uri "$Grafana/api/annotations" -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
  } catch {
    Write-Warning "No pude anotar en Grafana ($Grafana). Esta arriba el perfil observability? El caos si se aplico."
  }
}

function Show-Status {
  $p = Invoke-Toxi GET "/proxies/$Proxy"
  $toxics = if ($p.toxics.Count -gt 0) { ($p.toxics | ForEach-Object { "$($_.type) $($_.attributes | ConvertTo-Json -Compress)" }) -join "; " } else { "ninguno" }
  Write-Host ("Toxiproxy {0}: {1} -> {2} | enabled={3} | toxics: {4}" -f $p.name, $p.listen, $p.upstream, $p.enabled, $toxics)
  try {
    $metrics = (Invoke-WebRequest -UseBasicParsing "$KongStatus/metrics").Content -split "`n"
    Write-Host "Salud de Targets segun Kong (1 = estado actual):"
    $metrics | Where-Object { $_ -match '^kong_upstream_target_health\{' -and $_ -match ' 1$' } | ForEach-Object { Write-Host "  $_" }
  } catch {
    Write-Warning "No pude leer $KongStatus/metrics (kong-dp arriba?)."
  }
}

function Reset-Chaos {
  Invoke-Toxi POST "/reset" | Out-Null
  Add-Annotation "Caos OFF: v2 normal" @("off")
  Write-Host "Caos OFF: v2 vuelve a responder. Kong la reincorpora tras 2 health checks OK (~3-6 s)." -ForegroundColor Green
}

switch ($Mode) {
  "status" { Show-Status; return }
  "off" { Reset-Chaos; return }
  default {
    Invoke-Toxi POST "/reset" | Out-Null   # parte de un estado limpio: un solo tipo de caos a la vez
    switch ($Mode) {
      "down" {
        Invoke-Toxi POST "/proxies/$Proxy" @{ enabled = $false } | Out-Null
        $desc = "v2 caida (conexiones rechazadas)"
      }
      "slow" {
        if ($LatencyMs -le 0) { $LatencyMs = 3000 }
        Invoke-Toxi POST "/proxies/$Proxy/toxics" @{ name = "chaos_latency"; type = "latency"; stream = "downstream"; toxicity = 1.0; attributes = @{ latency = $LatencyMs; jitter = 0 } } | Out-Null
        $desc = "v2 lenta: +$LatencyMs ms (supera el timeout del health check)"
      }
      "latency" {
        if ($LatencyMs -le 0) { $LatencyMs = 300 }
        Invoke-Toxi POST "/proxies/$Proxy/toxics" @{ name = "chaos_latency"; type = "latency"; stream = "downstream"; toxicity = 1.0; attributes = @{ latency = $LatencyMs; jitter = [int]($LatencyMs / 10) } } | Out-Null
        $desc = "v2 degradada: +$LatencyMs ms (no llega al timeout: no hay redireccion)"
      }
      "jitter" {
        if ($LatencyMs -le 0) { $LatencyMs = 200 }
        if ($JitterMs -lt 0) { $JitterMs = 800 }
        # Toxiproxy suma a cada respuesta un valor uniforme entre -jitter y +jitter; si queda negativo, 0.
        Invoke-Toxi POST "/proxies/$Proxy/toxics" @{ name = "chaos_jitter"; type = "latency"; stream = "downstream"; toxicity = 1.0; attributes = @{ latency = $LatencyMs; jitter = $JitterMs } } | Out-Null
        $max = $LatencyMs + $JitterMs
        $desc = "v2 con jitter: $LatencyMs +/- $JitterMs ms (maximo $max ms)"
        if ($max -ge 2000) { Write-Warning "El maximo ($max ms) supera el timeout de 2 s del health check: espera que Kong saque a v2 a ratos." }
      }
    }
    Add-Annotation "Caos ON: $desc" @("on", $Mode)
    Write-Host "Caos ON: $desc" -ForegroundColor Red
    Write-Host "Mira Grafana: 'Salud de cada Target', 'Reparto por version' y 'Usuarios por version'."
    if ($Seconds -gt 0) {
      Write-Host "Se revierte solo en $Seconds s (Ctrl+C para dejarlo asi)..."
      Start-Sleep -Seconds $Seconds
      Reset-Chaos
    } else {
      Write-Host "Para revertir:  .\scripts\chaos.ps1 off"
    }
  }
}
