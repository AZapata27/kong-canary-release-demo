<#
.SYNOPSIS
  Genera trafico contra el data plane local y muestra la distribucion v1/v2 (equivalente a traffic.sh).
.EXAMPLE
  .\scripts\traffic.ps1                          # 100 requests
  .\scripts\traffic.ps1 -Loop                    # repite cada 2 s (ideal en la demo, Ctrl+C para salir)
  .\scripts\traffic.ps1 -Header "X-Canary: always"   # prueba la variante A/B por header
#>
param(
  [int]$Requests = 100,
  [string]$Url = "http://localhost:8000/orders",
  [string]$Header = "",
  [switch]$Loop
)

$headers = @{}
if ($Header) {
  $name, $value = $Header -split ":\s*", 2
  $headers[$name] = $value
}

function Get-Bar([int]$count) { "#" * [math]::Floor($count * 50 / $Requests) }

function Invoke-Round {
  $v1 = 0; $v2 = 0; $err = 0
  for ($i = 0; $i -lt $Requests; $i++) {
    try {
      $body = (Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec 2).Content
      if ($body -is [byte[]]) { $body = [System.Text.Encoding]::UTF8.GetString($body) }  # sin Content-Type llega como bytes
      if ($body -match '"v1"') { $v1++ } elseif ($body -match '"v2"') { $v2++ } else { $err++ }
    } catch { $err++ }
  }
  "{0}  v1 {1,3} {2,-50} | v2 {3,3} {4,-50} | err {5}" -f (Get-Date -Format "HH:mm:ss"), $v1, (Get-Bar $v1), $v2, (Get-Bar $v2), $err
}

if ($Loop) {
  while ($true) { Invoke-Round; Start-Sleep -Seconds 2 }
} else {
  Invoke-Round
}
