# VM Monitor Influx Agent tren Windows (khong dung Docker). Can Python 3.10+ va: pip install pyvmomi
#
#   .\influx\run-influx-agent.ps1 -Test     ghi thu 1 diem vao InfluxDB
#   .\influx\run-influx-agent.ps1 -DryRun   chay 1 vong, in line protocol ra man hinh
#   .\influx\run-influx-agent.ps1           chay lien tuc, tu khoi dong lai neu bi dung
#
# Bi mat doc tu file .env.influx canh influx-agent.json (INFLUX_TOKEN=..., VCENTER_PASSWORD_<SITE>=...).
# Nen gioi han quyen doc file do: icacls .env.influx /inheritance:r /grant:r "$env:USERNAME:R"
param([switch]$Test, [switch]$DryRun, [string]$Config = '')

$root = Split-Path $PSScriptRoot -Parent
if (-not $Config) { $Config = Join-Path $root 'influx-agent.json' }
$agent = Join-Path $root 'collector\influx_agent.py'
$envFile = Join-Path $root '.env.influx'
if (-not (Test-Path $Config)) { Write-Host "Chua co $Config - chep tu influx-agent.example.json roi sua" -ForegroundColor Yellow; exit 1 }
if (Test-Path $envFile) {
  foreach ($line in Get-Content $envFile -Encoding UTF8) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { Set-Item -Path "env:$($Matches[1])" -Value $Matches[2].Trim() }
  }
}
$env:PYTHONIOENCODING = 'utf-8'
if ($Test) { python $agent --config $Config --test; exit $LASTEXITCODE }
if ($DryRun) { python $agent --config $Config --once --dry-run; exit $LASTEXITCODE }
while ($true) {
  python $agent --config $Config
  Write-Host "Agent dung (ma $LASTEXITCODE) - khoi dong lai sau 10 giay" -ForegroundColor Yellow
  Start-Sleep -Seconds 10
}
