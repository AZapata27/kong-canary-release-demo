<#
.SYNOPSIS
  Genera la llave privada y el certificado del data plane en certs\ (tls.key / tls.crt).
  Usa openssl dentro de un contenedor Docker: no hace falta instalar openssl ni WSL.
  La llave NO sale de tu equipo. Solo el certificado publico (tls.crt) va al repo konnect-iac-poc.
.EXAMPLE
  .\scripts\new-dp-cert.ps1            # no sobrescribe si ya existe
  .\scripts\new-dp-cert.ps1 -Force     # rota el certificado (hay que pinear el nuevo)
#>
param(
  [int]$Days = 365,
  [string]$CommonName = "kong-dp-poc-canary",
  [switch]$Force
)
$ErrorActionPreference = "Stop"

$certs = Join-Path (Split-Path -Parent $PSScriptRoot) "certs"
$crt = Join-Path $certs "tls.crt"
if ((Test-Path $crt) -and -not $Force) {
  Write-Host "Ya existe $crt (usa -Force para rotarlo)."
} else {
  New-Item -ItemType Directory -Force -Path $certs | Out-Null
  docker run --rm -v "${certs}:/certs" alpine/openssl req -x509 -nodes `
    -newkey ec -pkeyopt ec_paramgen_curve:P-384 `
    -keyout /certs/tls.key -out /certs/tls.crt `
    -days $Days -subj "/CN=$CommonName"
  if ($LASTEXITCODE -ne 0) { throw "openssl fallo (Docker Desktop esta corriendo?)" }
  Write-Host "Listo: certs\tls.key (privada, no la compartas) y certs\tls.crt (publico)."
}

Write-Host ""
Write-Host "Siguiente paso: copia el contenido de certs\tls.crt a konnect-iac-poc/terraform/certs/poc-canary.crt (PR)."
Get-Content $crt
