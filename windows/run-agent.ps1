# Chạy agent (portal | influx) và tự khởi động lại khi bị dừng. Task Scheduler gọi lúc máy khởi động (setup.ps1).
param(
    [Parameter(Mandatory)][ValidateSet('portal', 'influx')][string]$Mode,
    [string]$Dir = 'C:\VMMonitorAgent'
)
$ErrorActionPreference = 'Continue'
$data = Join-Path $Dir 'data'
New-Item -ItemType Directory -Force $data | Out-Null

# Bí mật: $Dir\<mode>.env, mỗi dòng KEY=VALUE hoặc KEY='VALUE'
$envFile = Join-Path $Dir "$Mode.env"
if (Test-Path $envFile) {
    foreach ($line in Get-Content $envFile -Encoding UTF8) {
        if ($line -match "^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$") {
            $v = $Matches[2].Trim()
            if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Substring(1, $v.Length - 2) }
            [Environment]::SetEnvironmentVariable($Matches[1], $v, 'Process')
        }
    }
}
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUNBUFFERED = '1'
$py = Join-Path $Dir 'venv\Scripts\python.exe'
if ($Mode -eq 'portal') {
    $env:COLLECTOR_LOG = Join-Path $data 'collector.log'
    $pargs = @((Join-Path $Dir 'app\vcenter_collector.py'))
} else {
    $env:COLLECTOR_LOG = Join-Path $data 'influx-agent.log'
    $pargs = @((Join-Path $Dir 'app\influx_agent.py'), '--config', (Join-Path $Dir 'influx-agent.json'))
}
$crash = Join-Path $data "$Mode-service.log"
while ($true) {
    if ((Test-Path $crash) -and (Get-Item $crash).Length -gt 5MB) { Move-Item -Force $crash "$crash.1" }
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] start $Mode" | Out-File -Append -Encoding utf8 $crash
    & $py @pargs *>> $crash
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Mode dừng (mã $LASTEXITCODE) - chạy lại sau 10 giây" | Out-File -Append -Encoding utf8 $crash
    Start-Sleep -Seconds 10
}
