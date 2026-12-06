[CmdletBinding()]
param([switch]$NoBrowser, [switch]$RestartWorker)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$web = Join-Path $root 'apps\web'
$state = Join-Path $root '.scout-local'
$logs = Join-Path $state 'logs'
$url = 'http://127.0.0.1:5173'
New-Item -ItemType Directory -Force $logs | Out-Null
if (-not (Test-Path -LiteralPath (Join-Path $web '.env.local'))) {
    throw 'Configure apps\web\.env.local with the Scout Supabase URL and publishable key first.'
}
$node = (Get-Command node.exe -ErrorAction Stop).Source
$vite = Join-Path $web 'node_modules\vite\bin\vite.js'
if (-not (Test-Path -LiteralPath $vite)) { throw 'Run npm ci in apps\web first.' }
$running = $false
try {
    $response = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 3
    if ($response.Content -notmatch 'Scout') { throw 'Port 5173 is occupied by another application.' }
    $running = $true
} catch {
    if ($_.Exception.Message -match 'occupied') { throw }
}
if (-not $running) {
    $webProcess = Start-Process -FilePath $node -ArgumentList @(
        ('"' + $vite + '"'), '--host', '127.0.0.1', '--port', '5173', '--strictPort'
    ) -WorkingDirectory $web -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $logs 'web.log') `
        -RedirectStandardError (Join-Path $logs 'web-error.log')
    Set-Content -LiteralPath (Join-Path $state 'web.pid') -Value $webProcess.Id
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        Start-Sleep -Milliseconds 500
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 2
            if ($response.Content -match 'Scout') { $running = $true; break }
        } catch {}
        if ($webProcess.HasExited) { break }
    }
    if (-not $running) { throw "Scout did not start. See $logs\web-error.log" }
}
$credential = Join-Path $env:LOCALAPPDATA 'Scout\worker.xml'
if (Test-Path -LiteralPath $credential) {
    $workerPidFile = Join-Path $state 'worker.pid'
    $existing = $null
    $workerScript = Join-Path $PSScriptRoot 'worker-windows.ps1'
    if (Test-Path -LiteralPath $workerPidFile) {
        $savedPid = 0
        if ([int]::TryParse((Get-Content -LiteralPath $workerPidFile -Raw).Trim(), [ref]$savedPid)) {
            $existing = Get-Process -Id $savedPid -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessName -eq 'powershell' }
        }
    }
    if ($existing -and $RestartWorker) {
        $parentDetails = Get-CimInstance Win32_Process -Filter "ProcessId = $($existing.Id)"
        if (-not $parentDetails.CommandLine -or
            $parentDetails.CommandLine.IndexOf($workerScript, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            throw 'The saved process does not belong to this Scout worker. Restart it manually.'
        }
        function Stop-ScoutChildren([int]$ScoutParentId, [int]$Depth = 0) {
            if ($Depth -gt 8) { throw 'Unexpected Scout process tree depth.' }
            foreach ($workerChild in (Get-CimInstance Win32_Process -Filter "ParentProcessId = $ScoutParentId")) {
                if ($workerChild.ExecutablePath -and
                    $workerChild.ExecutablePath.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -and
                    $workerChild.CommandLine -match '-m\s+scout_worker(?:\.literature)?(?:\s|$)') {
                    Stop-ScoutChildren -ScoutParentId $workerChild.ProcessId -Depth ($Depth + 1)
                    Stop-Process -Id $workerChild.ProcessId -ErrorAction SilentlyContinue
                }
            }
        }
        Stop-ScoutChildren -ScoutParentId $existing.Id
        Stop-Process -Id $existing.Id -ErrorAction SilentlyContinue
        $existing = $null
    }
    if (-not $existing) {
        $workerScript = Join-Path $PSScriptRoot 'worker-windows.ps1'
        $workerProcess = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $workerScript + '"'), 'Run'
        ) -WorkingDirectory $root -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $logs 'worker.log') `
            -RedirectStandardError (Join-Path $logs 'worker-error.log')
        Set-Content -LiteralPath $workerPidFile -Value $workerProcess.Id
    }
    Write-Output 'Worker polling is enabled. Check Operations for its heartbeat.'
} else {
    Write-Output 'The web app is ready. The research worker still needs its scoped credential.'
}
Write-Output "Scout: $url"
Write-Output "Logs: $logs"
if (-not $NoBrowser) { Start-Process $url }
