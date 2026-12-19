<#
.SYNOPSIS
  (Re)programa la rampa automática del plugin canary (ruta /plugin-ramp): reescribe "start"
  en kong/kong.yaml a "ahora + N minutos". Luego súbelo por PR; al mergear, decK lo aplica.
.EXAMPLE
  .\scripts\start-ramp.ps1                 # la rampa empieza en 5 minutos
  .\scripts\start-ramp.ps1 -InMinutes 15   # deja margen para revisar y mergear el PR
#>
param([int]$InMinutes = 5)

$file = Join-Path $PSScriptRoot "..\kong\kong.yaml"
$start = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + ($InMinutes * 60)
$text = [IO.File]::ReadAllText($file)
$pattern = '(start:\s*)\d+(\s*# canary:ramp-start)'
if ($text -notmatch $pattern) { throw "No encontré la línea '# canary:ramp-start' en kong.yaml" }
$text = [regex]::Replace($text, $pattern, "`${1}$start`${2}")
[IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding $false))   # UTF-8 sin BOM

$local = [DateTimeOffset]::FromUnixTimeSeconds($start).ToLocalTime().ToString("HH:mm:ss")
"Rampa programada: empieza a las $local (start=$start), 0 % -> 100 % en 10 min."
"Siguiente paso: git switch -c canary/ramp; git commit -am 'canary: rampa a las $local'; git push -u origin canary/ramp y abre el PR."
