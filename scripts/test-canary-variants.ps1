<#
.SYNOPSIS
  Prueba las variantes del plugin canary contra el data plane local y dice si el resultado
  coincide con lo esperado.
.EXAMPLE
  .\scripts\test-canary-variants.ps1                    # groups + sticky, una pasada
  .\scripts\test-canary-variants.ps1 -Variant groups    # canary solo para testers (key-auth + ACL)
  .\scripts\test-canary-variants.ps1 -Variant sticky    # 20 % de usuarios, sticky (/plugin)
  .\scripts\test-canary-variants.ps1 -Variant ramp      # sigue la rampa automática cada 15 s (Ctrl+C)
#>
param(
  [ValidateSet("all", "groups", "sticky", "ramp")] [string]$Variant = "all",
  [string]$Base = "http://localhost:8000",
  [int]$Users = 50
)

function Get-Version([string]$path, [hashtable]$headers) {
  try {
    $r = Invoke-WebRequest -Uri "$Base$path" -Headers $headers -UseBasicParsing -TimeoutSec 3
    $rt = "$($r.Headers['X-Service-Runtime'])"
    if ($rt -like "spring*") { return "v1" } elseif ($rt -like "quarkus*") { return "v2" } else { return "?" }
  } catch {
    if ($_.Exception.Response) { return [string][int]$_.Exception.Response.StatusCode }
    return "sin conexión"
  }
}

function Test-Case([string]$name, [string]$path, [hashtable]$headers, [string]$expected, [int]$n = 10) {
  $got = 1..$n | ForEach-Object { Get-Version $path $headers } | Group-Object | ForEach-Object { "$($_.Name)x$($_.Count)" }
  $got = $got -join " "
  $ok = ($got -eq "${expected}x$n")
  "{0} {1,-44} esperado {2,-4} obtenido {3}" -f ($(if ($ok) { "[OK]  " } else { "[FALLA]" })), $name, $expected, $got
}

function Test-Sticky([string]$path) {
  $seen = @{}
  for ($round = 0; $round -lt 3; $round++) {
    for ($u = 1; $u -le $Users; $u++) {
      $v = Get-Version $path @{ "X-User-Id" = "user-$u" }
      if (-not $seen["user-$u"]) { $seen["user-$u"] = @{} }
      $seen["user-$u"][$v] = $true
    }
  }
  $onV2 = @($seen.Keys | Where-Object { $seen[$_]['v2'] -and -not $seen[$_]['v1'] }).Count
  $mixed = @($seen.Keys | Where-Object { $seen[$_].Count -gt 1 }).Count
  return @{ OnV2 = $onV2; Mixed = $mixed }
}

if ($Variant -in "all", "groups") {
  "== Variante groups (/plugin-groups): solo el grupo canary-testers va a v2"
  Test-Case "sin API key -> 401 (key-auth)"            "/plugin-groups/version" @{} "401"
  Test-Case "cliente-acme (sin grupo) -> v1"           "/plugin-groups/version" @{ apikey = "demo-key-cliente-acme" } "v1"
  Test-Case "tester-ana (canary-testers) -> v2"        "/plugin-groups/version" @{ apikey = "demo-key-tester-ana" } "v2"
  ""
}

if ($Variant -in "all", "sticky") {
  "== Variante sticky (/plugin): 20 % de usuarios en v2, siempre los mismos"
  $r = Test-Sticky "/plugin/version"
  $pct = [math]::Round($r.OnV2 * 100 / $Users)
  "{0} usuarios en v2: {1}/{2} (~{3} %, esperado ~20 %) | mixtos: {4} (esperado 0)" -f ($(if ($r.Mixed -eq 0 -and $pct -ge 5 -and $pct -le 40) { "[OK]  " } else { "[REVISAR]" })), $r.OnV2, $Users, $pct, $r.Mixed
  Test-Case "X-Canary: always -> v2 (forzado QA)"      "/plugin/version" @{ "X-Canary" = "always"; "X-User-Id" = "user-1" } "v2"
  Test-Case "X-Canary: never -> v1"                    "/plugin/version" @{ "X-Canary" = "never"; "X-User-Id" = "user-1" } "v1"
  ""
}

if ($Variant -eq "ramp") {
  "== Variante ramp (/plugin-ramp): el % de usuarios en v2 sube solo con el tiempo (Ctrl+C para salir)"
  while ($true) {
    $r = Test-Sticky "/plugin-ramp/version"
    $pct = [math]::Round($r.OnV2 * 100 / $Users)
    "{0}  usuarios en v2 {1,3} % {2,-50} | mixtos {3}" -f (Get-Date -Format "HH:mm:ss"), $pct, ("#" * [math]::Floor($pct / 2)), $r.Mixed
    Start-Sleep -Seconds 15
  }
}
