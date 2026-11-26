# E0 setup (Windows): local BIND 9.16.37 for the field test. Run once before run_e0.ps1.
#
#   .\e0\setup_e0.ps1
#
# 1. downloads BIND9.16.37.x64.zip from ISC (skipped if present) and checks its SHA-256
# 2. extracts it to e0\bind
# 3. creates the rndc key in e0\run
# 4. writes e0\conf\named.conf from e0\conf\named.conf.in for this folder and checks it
# 5. warns if Windows reserves UDP ports inside the query source-port range of named.conf
$ErrorActionPreference = 'Stop'
$e0 = $PSScriptRoot
$zipUrl = 'https://downloads.isc.org/isc/bind9/9.16.37/BIND9.16.37.x64.zip'
$zipSha256 = '01670B81B503B70A7BD34FB35816D50A7C16498851A6631CF05C4B957CFDC87A'
$dl = Join-Path $e0 'download'
$zip = Join-Path $dl 'BIND9.16.37.x64.zip'
$bin = Join-Path $e0 'bind'
$run = Join-Path $e0 'run'

New-Item -ItemType Directory -Force $dl, $run | Out-Null
if (-not (Test-Path $zip)) {
  Write-Host "downloading $zipUrl"
  $ProgressPreference = 'SilentlyContinue'
  Invoke-WebRequest -Uri $zipUrl -OutFile $zip -UseBasicParsing
}
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash
if ($hash -ne $zipSha256) { throw "SHA-256 mismatch for $zip ($hash)" }
Write-Host "zip SHA-256 ok"

if (-not (Test-Path (Join-Path $bin 'named.exe'))) {
  Expand-Archive $zip -DestinationPath $bin -Force
}
Write-Host ((& "$bin\named.exe" -v) 2>&1)

$key = Join-Path $run 'rndc.key'
if (-not (Test-Path $key)) {
  $ErrorActionPreference = 'Continue'   # rndc-confgen reports on stderr
  & "$bin\rndc-confgen.exe" -a -c $key -k e0-key 2>&1 | Out-Null
  $ErrorActionPreference = 'Stop'
}

$conf = Join-Path $e0 'conf\named.conf'
$text = [IO.File]::ReadAllText((Join-Path $e0 'conf\named.conf.in')).Replace('@E0@', ($e0 -replace '\\', '/'))
[IO.File]::WriteAllText($conf, $text, (New-Object Text.UTF8Encoding($false)))
$ErrorActionPreference = 'Continue'
& "$bin\named-checkconf.exe" $conf 2>&1 | Out-String | Write-Host
if ($LASTEXITCODE -ne 0) { throw "named-checkconf failed for $conf" }
Write-Host "wrote $conf"

# Windows-reserved UDP ports inside the source-port range of named.conf (54000-65535)?
$overlap = netsh int ipv4 show excludedportrange protocol=udp | ForEach-Object {
  if ($_ -match '^\s*(\d+)\s+(\d+)') { if ([int]$Matches[2] -ge 54000) { $_.Trim() } }
}
if ($overlap) {
  Write-Warning "reserved UDP ports overlap 54000-65535; adjust use-v4-udp-ports in conf\named.conf.in: $($overlap -join '; ')"
} else {
  Write-Host 'reserved UDP ports: no overlap with 54000-65535'
}
Write-Host 'E0 setup done. Next: .\e0\run_e0.ps1'
