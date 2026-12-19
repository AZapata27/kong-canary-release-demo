<#
.SYNOPSIS
  Observa la rampa automática del plugin canary (/plugin-ramp): cada 15 s consulta con N
  usuarios (X-User-Id) y muestra qué % ya está en v2. "mixtos" = usuarios que cambiaron de
  versión dentro de la misma medición (solo ocurre justo en un escalón de la rampa).
.EXAMPLE
  .\scripts\watch-ramp.ps1
  .\scripts\watch-ramp.ps1 -Users 100 -IntervalSeconds 10
#>
param(
  [string]$Url = "http://localhost:8000/plugin-ramp/version",
  [int]$Users = 50,
  [int]$IntervalSeconds = 15
)

while ($true) {
  $v2 = 0; $err = 0; $mixed = 0
  for ($u = 1; $u -le $Users; $u++) {
    $seen = @{}
    for ($i = 0; $i -lt 2; $i++) {
      try {
        $r = Invoke-WebRequest -Uri $Url -Headers @{ "X-User-Id" = "user-$u" } -UseBasicParsing -TimeoutSec 3
        $rt = "$($r.Headers['X-Service-Runtime'])"
        if ($rt -like "quarkus*") { $seen["v2"] = $true } elseif ($rt -like "spring*") { $seen["v1"] = $true } else { $seen["?"] = $true }
      } catch { $seen["err"] = $true }
    }
    if ($seen["err"] -or $seen["?"]) { $err++ } elseif ($seen.Count -gt 1) { $mixed++ } elseif ($seen["v2"]) { $v2++ }
  }
  $pct = [math]::Round($v2 * 100 / $Users)
  "{0}  usuarios en v2 {1,3} % {2,-50} | mixtos {3} | err {4}" -f (Get-Date -Format "HH:mm:ss"), $pct, ("#" * [math]::Floor($pct / 2)), $mixed, $err
  Start-Sleep -Seconds $IntervalSeconds
}
