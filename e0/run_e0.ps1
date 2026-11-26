# E0 field test (manuscript Sections 3.4 and 4.1): repeated DNS query times for gwnu.ac.kr
# through Google Public DNS (8.8.8.8) and a local BIND 9.16.37 recursive resolver (127.0.0.1).
#
#   .\e0\run_e0.ps1 [-Reps 30] [-PauseSec 2] [-Name gwnu.ac.kr]
#
# Per repetition, the procedure of the source manuscript is repeated:
#   1. ipconfig /flushdns                (operating-system cache)
#   2. dig @8.8.8.8   NAME A             public path (upstream cache state not controlled)
#   3. rndc flush                        (local BIND cache)
#   4. dig @127.0.0.1 NAME A             first query after local initialization (local cold)
#   5. dig @127.0.0.1 NAME A             repeat query within the TTL (local repeat)
# The latency indicator is dig's "Query time" (ms resolution, as in the source manuscript).
# The elapsed time of each dig process is also recorded (includes process start-up).
# Raw dig outputs are kept under results\e0\<timestamp>\raw.
param([int]$Reps = 30, [double]$PauseSec = 2, [string]$Name = 'gwnu.ac.kr')
# 'Continue': in Windows PowerShell 5.1, stderr of native tools (dig -v, rndc) would otherwise stop the script
$ErrorActionPreference = 'Continue'
$e0 = $PSScriptRoot
$root = Split-Path $e0 -Parent
$bin = Join-Path $e0 'bind'
$conf = Join-Path $e0 'conf\named.conf'
$key = Join-Path $e0 'run\rndc.key'
if (-not (Test-Path $conf) -or -not (Test-Path "$bin\named.exe")) { throw 'BIND is not set up: run .\e0\setup_e0.ps1 first' }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$out = Join-Path $root "results\e0\$stamp"
New-Item -ItemType Directory -Force (Join-Path $out 'raw') | Out-Null

# environment record
$os = Get-CimInstance Win32_OperatingSystem
@(
  "started=$(Get-Date -Format o)"
  "os=$($os.Caption) $($os.Version)"
  "cpu=$((Get-CimInstance Win32_Processor).Name)"
  "ram_gb=$([math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB))"
  "bind=$((& "$bin\named.exe" -v) 2>&1)"
  "dig=$((& "$bin\dig.exe" -v 2>&1 | Out-String).Trim())"
  "name=$Name reps=$Reps pause_s=$PauseSec"
  "named_conf=$conf"
) | Set-Content (Join-Path $out 'environment.txt') -Encoding utf8
Copy-Item $conf (Join-Path $out 'named.conf')

# start the local resolver (foreground mode, log to file)
$log = Join-Path $out 'named.log'
$named = Start-Process -FilePath "$bin\named.exe" -ArgumentList @('-g', '-c', $conf) -PassThru `
  -WindowStyle Hidden -RedirectStandardError $log -RedirectStandardOutput (Join-Path $out 'named.out')
$ready = $false
for ($i = 0; $i -lt 50; $i++) {
  Start-Sleep -Milliseconds 200
  $s = & "$bin\rndc.exe" -k $key -s 127.0.0.1 status 2>&1 | Out-String
  if ($s -match 'server is up and running') { $ready = $true; break }
}
if (-not $ready) { Stop-Process -Id $named.Id -Force; throw "named did not start (see $log)" }

function Invoke-Dig([string]$server, [string]$tag) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $txt = & "$bin\dig.exe" "@$server" $Name A +tries=1 +time=5 2>&1 | Out-String
  $sw.Stop()
  Set-Content -Path (Join-Path $out "raw\$tag.txt") -Value $txt -Encoding utf8
  $q = if ($txt -match 'Query time: (\d+) msec') { [int]$Matches[1] } else { $null }
  $st = if ($txt -match 'status: (\w+)') { $Matches[1] } else { 'no_reply' }
  $ans = [regex]::Matches($txt, "(?m)^$([regex]::Escape($Name))\.\s+(\d+)\s+IN\s+A\s+(\S+)")
  [pscustomobject]@{
    query_ms = $q; status = $st
    ttl = ($ans | ForEach-Object { $_.Groups[1].Value }) -join ' '
    answer = ($ans | ForEach-Object { $_.Groups[2].Value }) -join ' '
    process_ms = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
  }
}

$rows = @()
try {
  for ($r = 1; $r -le $Reps; $r++) {
    ipconfig /flushdns | Out-Null
    $t = Get-Date -Format o
    $p = Invoke-Dig '8.8.8.8' ("r{0:d2}_public" -f $r)
    & "$bin\rndc.exe" -k $key -s 127.0.0.1 flush 2>&1 | Out-Null
    $c = Invoke-Dig '127.0.0.1' ("r{0:d2}_local_cold" -f $r)
    $w = Invoke-Dig '127.0.0.1' ("r{0:d2}_local_repeat" -f $r)
    foreach ($pair in @(@('public', '8.8.8.8', $p), @('local_cold', '127.0.0.1', $c), @('local_repeat', '127.0.0.1', $w))) {
      $o = $pair[2]
      $rows += [pscustomobject]@{ rep = $r; time = $t; kind = $pair[0]; server = $pair[1];
        query_ms = $o.query_ms; status = $o.status; ttl = $o.ttl; answer = $o.answer; process_ms = $o.process_ms }
    }
    Write-Host ("rep {0,2}: public {1,4} ms | local cold {2,4} ms | local repeat {3,4} ms" -f $r, $p.query_ms, $c.query_ms, $w.query_ms)
    Start-Sleep -Milliseconds ([int]($PauseSec * 1000))
  }
} finally {
  & "$bin\rndc.exe" -k $key -s 127.0.0.1 stop 2>&1 | Out-Null
  Start-Sleep -Seconds 1
  if (-not $named.HasExited) { Stop-Process -Id $named.Id -Force }
  $rows | Export-Csv (Join-Path $out 'measurements.csv') -NoTypeInformation -Encoding utf8
  Add-Content (Join-Path $out 'environment.txt') "finished=$(Get-Date -Format o)"
}
Write-Host "results: $out"
