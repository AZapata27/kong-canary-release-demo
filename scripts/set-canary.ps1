<#
.SYNOPSIS
  Cambia el % de usuarios en v2 reescribiendo el percentage del plugin canary en kong/kong.yaml.
  No aplica nada en Kong: el cambio llega a Konnect con git push (el workflow corre deck gateway sync).
.EXAMPLE
  .\scripts\set-canary.ps1 50          # la mitad de los usuarios en v2
  .\scripts\set-canary.ps1 100 -Push   # ademas hace commit y push
#>
param(
  [Parameter(Mandatory = $true)][ValidateRange(0, 100)][int]$Percent,
  [switch]$Push
)
$ErrorActionPreference = "Stop"

$file = Join-Path (Split-Path -Parent $PSScriptRoot) "kong\kong.yaml"

# Lee y escribe en UTF-8 sin BOM (Windows PowerShell 5.1 usa ANSI por defecto y decK espera UTF-8).
$utf8 = New-Object System.Text.UTF8Encoding($false)
$text = [System.IO.File]::ReadAllText($file, $utf8)
# La linea se identifica por el comentario "# canary:v2".
$patron = '(percentage: )\d+( # canary:v2)'
if ($text -notmatch $patron) { throw "No encontre la linea 'percentage: N # canary:v2' en $file" }
$text = [regex]::Replace($text, $patron, "`${1}$Percent`${2}")
[System.IO.File]::WriteAllText($file, $text, $utf8)

Write-Host "Plugin canary: $Percent % de los usuarios en v2 (Quarkus), $(100 - $Percent) % en v1 (Spring Boot)"
git --no-pager diff --stat -- $file

if ($Push) {
  git add $file
  git commit -m "canary: cart v2 (Quarkus) al $Percent%"
  git push
}
