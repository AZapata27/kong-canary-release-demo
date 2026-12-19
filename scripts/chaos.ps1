<#
.SYNOPSIS
  Demo de caos: rompe cart v2 (Quarkus) a propósito a través de Toxiproxy y lo devuelve a la normalidad.
  Sirve para ver en vivo cómo los health checks de Kong sacan a v2 del reparto y cómo el plugin canary
  hace fallback de esos usuarios a v1. Marca el inicio y el fin en Grafana (franja roja "Caos").

.DESCRIPTION
  Modos:
    down     v2 deja de aceptar conexiones (como si el contenedor se cayera). Con tráfico, el chequeo pasivo
             la saca tras 2 conexiones fallidas (casi al instante); sin tráfico, el activo en ~6 s.
    slow     v2 responde con -LatencyMs de retraso (por defecto 3000 ms). Supera el timeout de 2 s del
             health check activo: Kong la saca del reparto en ~10 s (3 timeouts). El tráfico real que ya iba a v2 se
             vuelve lento mientras tanto.
    latency  v2 más lenta sin llegar al timeout (por defecto 300 ms). NO hay redirección: sirve para ver
             la degradación en el panel de latencia y entender que lento != caído.
    off      quita todo el caos (Toxiproxy /reset). Kong devuelve v2 al reparto tras 2 chequeos OK (~3-6 s).
    status   muestra el estado de Toxiproxy y la salud de los Targets que ve Kong.

.EXAMPLE
  .\scripts\chaos.ps1 down               # v2 caída hasta que corras  .\scripts\chaos.ps1 off
  .\scripts\chaos.ps1 down -Seconds 60   # v2 caída 60 s y luego se recupera sola
  .\scripts\chaos.ps1 slow -LatencyMs 4000
  .\scripts\chaos.ps1 latency
  .\scripts\chaos.ps1 off
  .\scripts\chaos.ps1 status
#>
param(
  [Parameter(Mandatory = $true, Position = 0)][ValidateSet("down", "slow", "latency", "off", "status")][string]$Mode,
  [int]$LatencyMs = 0,
  [int]$Seconds = 0,
  [string]$Toxiproxy = "http://localhost:8474",
  [string]$Grafana = "http://localhost:3000",
  [string]$KongStatus = "http://localhost:8100",
  [string]$Proxy = "cart-v2"
)
$ErrorActionPreference = "Stop"

function Invoke-Toxi([string]$Method, [string]$Path, $Body = $null) {
  # Toxiproxy rechaza User-Agents de navegador ("Mozilla/..."), y PowerShell manda uno así por defecto.
  $req = @{ Method = $Method; Uri = "$Toxiproxy$Path"; ContentType = "application/json"; UserAgent = "chaos.ps1" }
  if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 5 -Compress) }
  Invoke-RestMethod @req
}

# Anotación en Grafana: aparece como marca roja en los dashboards del canary y de k6.
function Add-Annotation([string]$Text, [string[]]$Tags) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $body = @{ time = $now; tags = @("chaos") + $Tags; text = $Text } | ConvertTo-Json -Compress
  try {
    # Bytes UTF-8: Windows PowerShell 5.1 manda los strings en Latin-1 y Grafana espera UTF-8.
    Invoke-RestMethod -Method Post -Uri "$Grafana/api/annotations" -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
  } catch {
    Write-Warning "No pude anotar en Grafana ($Grafana). ¿Está arriba el perfil observability? El caos sí se aplicó."
  }
}

function Show-Status {
  $p = Invoke-Toxi GET "/proxies/$Proxy"
  $toxics = if ($p.toxics.Count -gt 0) { ($p.toxics | ForEach-Object { "$($_.type) $($_.attributes | ConvertTo-Json -Compress)" }) -join "; " } else { "ninguno" }
  Write-Host ("Toxiproxy {0}: {1} -> {2} | enabled={3} | toxics: {4}" -f $p.name, $p.listen, $p.upstream, $p.enabled, $toxics)
  try {
    $metrics = (Invoke-WebRequest -UseBasicParsing "$KongStatus/metrics").Content -split "`n"
    Write-Host "Salud de Targets según Kong (1 = estado actual):"
    $metrics | Where-Object { $_ -match '^kong_upstream_target_health\{' -and $_ -match ' 1$' } | ForEach-Object { Write-Host "  $_" }
  } catch {
    Write-Warning "No pude leer $KongStatus/metrics (¿kong-dp arriba?)."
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
        $desc = "v2 caída (conexiones rechazadas)"
      }
      "slow" {
        if ($LatencyMs -le 0) { $LatencyMs = 3000 }
        Invoke-Toxi POST "/proxies/$Proxy/toxics" @{ name = "chaos_latency"; type = "latency"; stream = "downstream"; toxicity = 1.0; attributes = @{ latency = $LatencyMs; jitter = 0 } } | Out-Null
        $desc = "v2 lenta: +$LatencyMs ms (supera el timeout del health check)"
      }
      "latency" {
        if ($LatencyMs -le 0) { $LatencyMs = 300 }
        Invoke-Toxi POST "/proxies/$Proxy/toxics" @{ name = "chaos_latency"; type = "latency"; stream = "downstream"; toxicity = 1.0; attributes = @{ latency = $LatencyMs; jitter = [int]($LatencyMs / 10) } } | Out-Null
        $desc = "v2 degradada: +$LatencyMs ms (no llega al timeout: no hay redirección)"
      }
    }
    Add-Annotation "Caos ON: $desc" @("on", $Mode)
    Write-Host "Caos ON: $desc" -ForegroundColor Red
    Write-Host "Mira Grafana: 'Salud de cada Target', 'Reparto por versión' y 'Usuarios por versión'."
    if ($Seconds -gt 0) {
      Write-Host "Se revierte solo en $Seconds s (Ctrl+C para dejarlo así)..."
      Start-Sleep -Seconds $Seconds
      Reset-Chaos
    } else {
      Write-Host "Para revertir:  .\scripts\chaos.ps1 off"
    }
  }
}
