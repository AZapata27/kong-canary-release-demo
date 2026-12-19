<#
.SYNOPSIS
  Genera trafico contra el data plane local y muestra la distribucion v1/v2 (equivalente a traffic.sh).
  Cuenta por el header X-Service-Runtime que devuelve cart-service:
  spring-boot/... = v1 (Spring Boot), quarkus/... = v2 (Quarkus).
.EXAMPLE
  .\scripts\traffic.ps1                              # 100 requests a /version
  .\scripts\traffic.ps1 -Loop                        # repite cada 2 s (ideal en la demo, Ctrl+C para salir)
  .\scripts\traffic.ps1 -Header "X-Canary: always"   # prueba la variante A/B por header
  .\scripts\traffic.ps1 -Url http://localhost:8000/products
#>
param(
  [int]$Requests = 100,
  [string]$Url = "http://localhost:8000/version",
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
  $v1 = 0; $v2 = 0; $limited = 0; $err = 0
  for ($i = 0; $i -lt $Requests; $i++) {
    try {
      $resp = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec 2
      $runtime = "$($resp.Headers['X-Service-Runtime'])"
      if ($runtime -like "spring*") { $v1++ } elseif ($runtime -like "quarkus*") { $v2++ } else { $err++ }
    } catch {
      $status = 0
      if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
      if ($status -eq 429) { $limited++ } else { $err++ }   # 429 = Kong rate-limiting
    }
  }
  "{0}  v1 spring {1,3} {2,-50} | v2 quarkus {3,3} {4,-50} | 429 {5,3} | err {6}" -f (Get-Date -Format "HH:mm:ss"), $v1, (Get-Bar $v1), $v2, (Get-Bar $v2), $limited, $err
}

if ($Loop) {
  while ($true) { Invoke-Round; Start-Sleep -Seconds 2 }
} else {
  Invoke-Round
}
