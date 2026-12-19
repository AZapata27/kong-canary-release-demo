<#
.SYNOPSIS
  Cambia el % de trafico de v2 reescribiendo los pesos de los Targets en kong/kong.yaml (equivalente a set-canary.sh).
  No aplica nada en Kong: el cambio llega a Konnect con git push (el workflow corre deck gateway sync).
.EXAMPLE
  .\scripts\set-canary.ps1 50          # v1=50, v2=50
  .\scripts\set-canary.ps1 100 -Push   # ademas hace commit y push
#>
param(
  [Parameter(Mandatory = $true)][ValidateRange(0, 100)][int]$Percent,
  [switch]$Push
)
$ErrorActionPreference = "Stop"

$v1 = 100 - $Percent
$v2 = $Percent
$file = Join-Path (Split-Path -Parent $PSScriptRoot) "kong\kong.yaml"

# Lee y escribe en UTF-8 sin BOM (Windows PowerShell 5.1 usa ANSI por defecto y decK espera UTF-8).
$utf8 = New-Object System.Text.UTF8Encoding($false)
$text = [System.IO.File]::ReadAllText($file, $utf8)
$text = [regex]::Replace($text, '(target: orders-v1:\d+\r?\n\s*weight: )\d+', "`${1}$v1")
$text = [regex]::Replace($text, '(target: orders-v2:\d+\r?\n\s*weight: )\d+', "`${1}$v2")
[System.IO.File]::WriteAllText($file, $text, $utf8)

Write-Host "Pesos: orders-v1=$v1  orders-v2=$v2"
git --no-pager diff --stat -- $file

if ($Push) {
  git add $file
  git commit -m "canary: orders-v2 al $Percent%"
  git push
}
