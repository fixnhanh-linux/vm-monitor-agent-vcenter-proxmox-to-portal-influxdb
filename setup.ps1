<#
  Menu cài đặt VM Monitor Agent trên Windows (chạy PowerShell bằng Administrator):

    powershell -ExecutionPolicy Bypass -File .\setup.ps1

  Hai kiểu agent, mỗi kiểu chạy bằng Docker (nếu có Docker Desktop) hoặc chạy nền bằng Task Scheduler (tài khoản SYSTEM):
    - Gửi về web admin (portal): vCenter / Proxmox khai báo trên web admin, agent tự lấy về bằng API key.
    - Ghi thẳng InfluxDB (không cần web admin): vCenter / Proxmox khai báo ngay trong menu này.

  Chạy nền: mã + Python venv ở C:\VMMonitorAgent, bí mật ở C:\VMMonitorAgent\*.env (chỉ SYSTEM + Administrators đọc được),
            log ở C:\VMMonitorAgent\data. Cần Python 3.10+ (python.org), pip tải pyvmomi.
  Docker:   dùng docker-compose.yml / docker-compose.influx.yml trong thư mục này (.env / .env.influx / influx-agent.json).
#>
param([string]$Dir = 'C:\VMMonitorAgent')
$ErrorActionPreference = 'Continue'   # lệnh docker / icacls báo lỗi qua mã thoát, không dừng menu
$Here = $PSScriptRoot
$InfluxCompose = Join-Path $Here 'docker-compose.influx.yml'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Chạy PowerShell bằng "Run as Administrator".' -ForegroundColor Red; exit 1 }

function Ok($m) { Write-Host "✔ $m" -ForegroundColor Green }
function Warn($m) { Write-Host "! $m" -ForegroundColor Yellow }
function Err($m) { Write-Host "✘ $m" -ForegroundColor Red }
function Ask([string]$q, [string]$def = '') {
    $s = if ($def) { "$q [$def]" } else { $q }
    $v = Read-Host $s
    if ([string]::IsNullOrWhiteSpace($v)) { $def } else { $v.Trim() }
}
function Ask-Secret([string]$q, [switch]$AllowEmpty) {
    while ($true) {
        $sec = Read-Host $q -AsSecureString
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $v = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
        if ($v -or $AllowEmpty) { return $v }
        Warn 'Không được bỏ trống'
    }
}
function YesNo([string]$q, [string]$def = 'y') {
    $o = if ($def -eq 'y') { 'y/n' } else { 'n/y' }
    $a = Read-Host "$q [$o]"
    if (-not $a) { $a = $def }
    return $a -match '^[YyCc]'
}
function Have-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return $false }
    & docker compose version *> $null
    return $LASTEXITCODE -eq 0
}
function Mode-Of([string]$k) { $f = Join-Path $Dir "mode-$k.txt"; if (Test-Path $f) { (Get-Content $f -Raw).Trim() } else { '' } }
function Set-Mode([string]$k, [string]$m) {
    New-Item -ItemType Directory -Force $Dir | Out-Null
    $f = Join-Path $Dir "mode-$k.txt"
    if ($m) { [IO.File]::WriteAllText($f, $m, $Utf8) } elseif (Test-Path $f) { Remove-Item $f }
}

# ---------- file KEY='VALUE' (dùng chung cho run-agent.ps1 và docker compose env_file) ----------
function Protect-File([string]$f) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls $f /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' "*$($me):F" *> $null   # SYSTEM, Administrators, người cài
}
function Set-EnvValue([string]$f, [string]$k, [string]$v) {
    $lines = @(); if (Test-Path $f) { $lines = @(Get-Content $f -Encoding UTF8 | Where-Object { $_ -notmatch "^$k=" }) }
    $line = if ($v.Contains("'")) { "$k=$v" } else { "$k='$v'" }
    [IO.File]::WriteAllText($f, ((@($lines) + $line) -join "`n") + "`n", $Utf8)
    Protect-File $f
}
function Remove-EnvValue([string]$f, [string]$k) {
    if (-not (Test-Path $f)) { return }
    $lines = @(Get-Content $f -Encoding UTF8 | Where-Object { $_ -notmatch "^$k=" })
    [IO.File]::WriteAllText($f, (($lines -join "`n") + "`n"), $Utf8)
}
function Get-EnvValue([string]$f, [string]$k) {
    if (-not (Test-Path $f)) { return '' }
    $l = @(Get-Content $f -Encoding UTF8 | Where-Object { $_ -match "^$k=" }) | Select-Object -Last 1
    if (-not $l) { return '' }
    $v = $l.Substring($k.Length + 1)
    if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Substring(1, $v.Length - 2) }
    return $v
}

# ---------- đường dẫn theo kiểu chạy ----------
function Influx-Cfg { if ((Mode-Of influx) -eq 'docker') { Join-Path $Here 'influx-agent.json' } else { Join-Path $Dir 'influx-agent.json' } }
function Influx-Env { if ((Mode-Of influx) -eq 'docker') { Join-Path $Here '.env.influx' } else { Join-Path $Dir 'influx.env' } }
function Portal-Env([string]$mode) { if ($mode -eq 'docker') { Join-Path $Here '.env' } else { Join-Path $Dir 'portal.env' } }
function Task-Name([string]$k) { if ($k -eq 'portal') { 'VM Monitor Agent - web admin' } else { 'VM Monitor Agent - InfluxDB' } }
function Container-Name([string]$k) { if ($k -eq 'portal') { 'vm-monitor-agent' } else { 'vm-monitor-influx-agent' } }

# ---------- influx-agent.json ----------
function Read-Cfg { $f = Influx-Cfg; if (Test-Path $f) { Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json } else { [pscustomobject]@{ vcenters = @() } } }
function Save-Cfg($o) {
    if ($null -eq $o.vcenters) { $o | Add-Member -Force -NotePropertyName vcenters -NotePropertyValue @() }
    $o.vcenters = @($o.vcenters)
    $json = $o | ConvertTo-Json -Depth 10
    if (@($o.vcenters).Count -eq 0) { $json = $json -replace '"vcenters":\s*(null|\{\s*\})', '"vcenters": []' }
    [IO.File]::WriteAllText((Influx-Cfg), $json, $Utf8)
}
function Env-Key($v) {
    $lbl = if ($v.site -and $v.site -ne 'auto') { $v.site } else { $v.host }
    'VCENTER_PASSWORD_' + ([regex]::Replace([string]$lbl, '[^A-Za-z0-9]', '_')).ToUpper()
}

# ---------- chạy nền (Task Scheduler) ----------
function Find-Python {
    foreach ($c in @(@('py', '-3'), @('python'))) {
        if (Get-Command $c[0] -ErrorAction SilentlyContinue) {
            $exe = & $c[0] @($c | Select-Object -Skip 1) -c 'import sys; print(sys.executable if sys.version_info >= (3, 10) else "")' 2>$null
            if ($LASTEXITCODE -eq 0 -and $exe -and -not ($exe -match 'WindowsApps')) { return $exe.Trim() }
        }
    }
    return ''
}
function Install-Code {
    $py = Find-Python
    if (-not $py) { Err 'Cần Python 3.10+ (tải ở python.org, tick "Add python.exe to PATH"), rồi chạy lại.'; return $false }
    foreach ($d in $Dir, "$Dir\app", "$Dir\data") { New-Item -ItemType Directory -Force $d | Out-Null }
    Copy-Item -Force (Join-Path $Here 'collector\*.py') "$Dir\app\"
    Copy-Item -Force (Join-Path $Here 'windows\run-agent.ps1') "$Dir\run-agent.ps1"
    $vpy = "$Dir\venv\Scripts\python.exe"
    $okv = $false
    if (Test-Path $vpy) { & $vpy -c 'import pyVmomi' 2>$null; $okv = $LASTEXITCODE -eq 0 }
    if (-not $okv) {
        Write-Host 'Tạo môi trường Python + cài pyvmomi (cần tải từ pypi.org)...'
        & $py -m venv "$Dir\venv"
        & $vpy -m pip install -q --disable-pip-version-check -r (Join-Path $Here 'requirements.txt')
        if ($LASTEXITCODE -ne 0) { Err 'Không cài được pyvmomi (máy không ra được internet?)'; return $false }
    }
    & icacls $Dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' *> $null
    Ok "Đã cài mã agent vào $Dir"
    return $true
}
function Register-Agent([string]$k) {
    $name = Task-Name $k
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Dir\run-agent.ps1`" -Mode $k -Dir `"$Dir`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
}
function Stop-Agent([string]$k) {
    $name = Task-Name $k
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue }
    $script = if ($k -eq 'portal') { 'vcenter_collector.py' } else { 'influx_agent.py' }
    $pat = [regex]::Escape("$Dir\app\$script")
    Get-CimInstance Win32_Process | Where-Object { ($_.Name -match '^(python|powershell)') -and $_.CommandLine -and ($_.CommandLine -match $pat -or $_.CommandLine -match ("run-agent\.ps1.*-Mode $k")) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}
function Start-Agent([string]$k) {
    if ((Mode-Of $k) -eq 'docker') {
        Push-Location $Here
        try {
            if ($k -eq 'portal') { & docker compose up -d --force-recreate } else { & docker compose -f $InfluxCompose up -d --force-recreate }
        } finally { Pop-Location }
    } else {
        Stop-Agent $k
        Register-Agent $k
        Start-ScheduledTask -TaskName (Task-Name $k)
    }
}

function Ask-Limits([string]$k, [string]$mode) {
    if ($mode -ne 'docker') { return }   # chạy nền trên Windows: không giới hạn được bằng Task Scheduler
    $pre = if ($k -eq 'portal') { 'AGENT' } else { 'INFLUX_AGENT' }
    $envf = Join-Path $Here '.env'
    Write-Host 'Giới hạn tài nguyên cho container (vCenter vài nghìn VM nên để RAM 1g):'
    $c0 = Get-EnvValue $envf "$($pre)_CPUS"; if (-not $c0) { $c0 = '1' }
    $m0 = Get-EnvValue $envf "$($pre)_MEM"; if (-not $m0) { $m0 = '512m' }
    do { $cpu = Ask '  CPU tối đa (số lõi, vd 0.5 / 1 / 2)' $c0 } until ($cpu -match '^\d+(\.\d+)?$' -and [double]$cpu -gt 0)
    do { $mem = (Ask '  RAM tối đa (vd 256m / 512m / 1g)' $m0).ToLower() } until ($mem -match '^[1-9]\d*[mg]$')
    Set-EnvValue $envf "$($pre)_CPUS" $cpu
    Set-EnvValue $envf "$($pre)_MEM" $mem
}

function Choose-Mode([string]$k) {
    $cur = Mode-Of $k
    if ($cur) { Write-Host "  Đang cài kiểu: $cur - chạy lại để cập nhật cấu hình."; return $cur }
    if (Have-Docker) {
        $m = Ask 'Chạy bằng: 1 = Docker, 2 = chạy nền Task Scheduler' '2'
        if ($m -eq '1') { return 'docker' } else { return 'service' }
    }
    Write-Host '  Không thấy Docker - cài dạng chạy nền (Task Scheduler).'
    return 'service'
}

# ---------- 1. gửi về web admin ----------
function Test-Portal([string]$url, [string]$key, [bool]$insecure) {
    try {
        if ($insecure) { [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true } }
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-RestMethod -Uri "$url/api/v1/collector/config?name=setup-check" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 15 | Out-Null
        Ok 'Kết nối web admin OK, API key hợp lệ'; return $true
    } catch {
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -in 401, 403) { Err "Web admin từ chối API key (HTTP $code) - kiểm tra lại key (vai trò collector)" }
        elseif ($code) { Warn "Web admin trả HTTP $code" }
        else { Err "Không kết nối được $url ($($_.Exception.Message))" }
        return $false
    } finally { [Net.ServicePointManager]::ServerCertificateValidationCallback = $null }
}
function Setup-Portal {
    Write-Host ''
    Write-Host 'Agent gửi về web admin: vCenter / Proxmox khai báo trên web admin (Cài đặt → vCenter / ESXi hoặc Proxmox), agent tự lấy về.' -ForegroundColor White
    Write-Host 'Trước tiên: web admin → Cài đặt → Collector → ＋ Thêm collector cho site ở xa → copy API key.'
    $mode = Choose-Mode portal
    $envf = Portal-Env $mode
    $url = (Ask 'Địa chỉ web admin (vd https://monitor.congty.vn:3443)' (Get-EnvValue $envf MONITOR_SERVER)).TrimEnd('/')
    if (-not $url) { Err 'Thiếu địa chỉ web admin'; return }
    $old = Get-EnvValue $envf MONITOR_TOKEN
    $key = if ($old) { Ask-Secret 'API key collector (Enter = giữ key cũ)' -AllowEmpty } else { Ask-Secret 'API key collector' }
    if (-not $key) { $key = $old }
    $ins = $false
    if ($url -like 'https:*') { $ins = YesNo 'Web admin dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?' 'n' }
    if (-not (Test-Portal $url $key $ins)) { if (-not (YesNo 'Vẫn tiếp tục cài?' 'n')) { return } }
    Ask-Limits portal $mode
    if ($mode -eq 'service') { if (-not (Install-Code)) { return } } else { New-Item -ItemType Directory -Force $Dir | Out-Null }
    Set-EnvValue $envf MONITOR_SERVER $url
    Set-EnvValue $envf MONITOR_TOKEN $key
    Set-EnvValue $envf MONITOR_INSECURE ($(if ($ins) { '1' } else { '0' }))
    if (-not (Get-EnvValue $envf TZ)) { Set-EnvValue $envf TZ 'Asia/Ho_Chi_Minh' }
    Set-Mode portal $mode
    Start-Agent portal
    Ok "Đã chạy agent gửi về web admin ($mode). Thêm vCenter / Proxmox trên web admin, chọn 'Chạy bởi collector' = tên API key."
    Start-Sleep 6; Show-Logs portal 15
}

function Influx-Portal([string]$envf) {
    $cur = Get-EnvValue $envf MONITOR_SERVER
    if (-not (YesNo 'Báo trạng thái agent về web admin (hiện trong Cài đặt → Collector)?' $(if ($cur) { 'y' } else { 'n' }))) {
        Remove-EnvValue $envf MONITOR_SERVER; Remove-EnvValue $envf MONITOR_TOKEN; Remove-EnvValue $envf MONITOR_INSECURE; return
    }
    Write-Host '  Web admin → Cài đặt → Collector → ＋ Thêm collector cho site ở xa → copy API key.'
    $url = (Ask 'Địa chỉ web admin (vd https://monitor.example.com:3443)' $cur).TrimEnd('/')
    if (-not $url) { Warn 'Thiếu địa chỉ - bỏ qua báo trạng thái'; return }
    $old = Get-EnvValue $envf MONITOR_TOKEN
    $key = if ($old) { Ask-Secret 'API key collector (Enter = giữ key cũ)' -AllowEmpty } else { Ask-Secret 'API key collector' }
    if (-not $key) { $key = $old }
    $ins = $false
    if ($url -like 'https:*') { $ins = YesNo 'Web admin dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?' $(if ((Get-EnvValue $envf MONITOR_INSECURE) -eq '1') { 'y' } else { 'n' }) }
    if (-not (Test-Portal $url $key $ins)) { if (-not (YesNo 'Vẫn lưu?' 'n')) { return } }
    Set-EnvValue $envf MONITOR_SERVER $url
    Set-EnvValue $envf MONITOR_TOKEN $key
    Set-EnvValue $envf MONITOR_INSECURE ($(if ($ins) { '1' } else { '0' }))
}

# ---------- 2. ghi thẳng InfluxDB ----------
function Setup-Influx {
    Write-Host ''
    Write-Host 'Influx Agent: đọc vCenter / Proxmox rồi ghi thẳng InfluxDB (vsphere_* / proxmox_*), không cần web admin.' -ForegroundColor White
    $mode = Choose-Mode influx
    Set-Mode influx $mode
    if ($mode -eq 'service') { if (-not (Install-Code)) { Set-Mode influx ''; return } }
    else {
        Push-Location $Here; try { & docker compose -f $InfluxCompose build } finally { Pop-Location }
        if ($LASTEXITCODE -ne 0) { Err 'Không build được image'; Set-Mode influx ''; return }
    }
    $envf = Influx-Env
    $ver = Ask 'Phiên bản InfluxDB (2 = 2.x/3.x token, 1 = 1.x database)' '2'
    $url = (Ask 'URL InfluxDB (vd http://10.0.0.5:8086)').TrimEnd('/')
    if (-not $url) { Err 'Thiếu URL'; return }
    $cfg = Read-Cfg
    $ic = [ordered]@{ url = $url; version = [int]$ver }
    if ($ver -eq '1') {
        $ic.database = Ask 'Database' 'vm_monitor'
        $user = Ask 'Username (bỏ trống nếu không bật auth)'
        if ($user) { $ic.username = $user; Set-EnvValue $envf INFLUX_PASSWORD (Ask-Secret 'Mật khẩu InfluxDB') }
        Remove-EnvValue $envf INFLUX_TOKEN
    } else {
        $ic.org = Ask 'Organization'
        $ic.bucket = Ask 'Bucket' 'vm-monitor'
        $old = Get-EnvValue $envf INFLUX_TOKEN
        $tok = if ($old) { Ask-Secret 'Token ghi bucket (Enter = giữ token cũ)' -AllowEmpty } else { Ask-Secret 'Token ghi bucket' }
        if ($tok) { Set-EnvValue $envf INFLUX_TOKEN $tok }
        Remove-EnvValue $envf INFLUX_PASSWORD
    }
    $ic.insecure = $false
    if ($url -like 'https:*') { $ic.insecure = YesNo 'InfluxDB dùng chứng chỉ tự ký (bỏ kiểm tra HTTPS)?' 'n' }
    $prev = $cfg.influxdb
    $ic.include = if ($prev -and $prev.include) { @($prev.include) } else { @() }
    $ic.batchSeconds = if ($prev -and $prev.batchSeconds) { $prev.batchSeconds } else { 10 }
    $ic.heartbeat = $true
    $name = Ask 'Tên agent (tag agent trong vm_agent)' $(if ($cfg.name) { $cfg.name } else { $env:COMPUTERNAME })
    Ask-Limits influx $mode
    Influx-Portal $envf
    if (-not (Get-EnvValue $envf TZ)) { Set-EnvValue $envf TZ 'Asia/Ho_Chi_Minh' }
    $out = [pscustomobject]([ordered]@{ name = $name; influxdb = [pscustomobject]$ic; vcenters = @($cfg.vcenters | Where-Object { $_ }) })
    Save-Cfg $out
    Ok "Đã lưu $(Influx-Cfg)"
    if (-not (Test-Influx)) { if (-not (YesNo 'Ghi thử lỗi - vẫn tiếp tục?' 'n')) { return } }
    if (@((Read-Cfg).vcenters | Where-Object { $_ }).Count -eq 0) {
        $web = Get-EnvValue $envf MONITOR_SERVER
        if ($web) { Write-Host 'vCenter / Proxmox có thể khai báo trên web admin (Chạy bởi collector = API key này) hoặc thêm trên máy agent.' }
        if (-not $web -or (YesNo 'Thêm vCenter / Proxmox trên máy agent ngay bây giờ?' 'n')) {
            if (-not $web) { Write-Host 'Thêm vCenter / Proxmox đầu tiên:' }
            Add-Conn -NoRestart
            while (YesNo 'Thêm kết nối khác?' 'n') { Add-Conn -NoRestart }
        }
    }
    Start-Influx
}
function Invoke-WithEnv([string]$envf, [scriptblock]$sb) {
    $saved = @{}
    if (Test-Path $envf) {
        foreach ($l in Get-Content $envf -Encoding UTF8) {
            if ($l -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
                $k = $Matches[1]; $v = $Matches[2]
                if ($v.Length -ge 2 -and $v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Substring(1, $v.Length - 2) }
                $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process'); [Environment]::SetEnvironmentVariable($k, $v, 'Process')
            }
        }
    }
    try { & $sb } finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
}
function Test-Influx {
    Write-Host 'Ghi thử 1 điểm vmportal_test vào InfluxDB...'
    if ((Mode-Of influx) -eq 'docker') {
        Push-Location $Here; try { & docker compose -f $InfluxCompose run --rm -T influx-agent --test } finally { Pop-Location }
    } else {
        $env:PYTHONIOENCODING = 'utf-8'; $env:COLLECTOR_LOG = "$Dir\data\influx-agent.log"
        Invoke-WithEnv (Influx-Env) { & "$Dir\venv\Scripts\python.exe" "$Dir\app\influx_agent.py" --config (Influx-Cfg) --test }
    }
    return $LASTEXITCODE -eq 0
}
function Start-Influx {
    if (@((Read-Cfg).vcenters | Where-Object { $_ }).Count -eq 0) {
        if (-not (Get-EnvValue (Influx-Env) MONITOR_SERVER)) { Warn 'Chưa có vCenter / Proxmox nào - thêm bằng mục 3 (hoặc kết nối web admin ở mục 2) rồi agent sẽ chạy'; return }
        Write-Host 'Chưa có vCenter / Proxmox trên máy agent - agent sẽ nhận các vCenter / Proxmox giao trên web admin.'
    }
    Start-Agent influx
    Ok "Influx Agent đang chạy ($(Mode-Of influx))"
    Start-Sleep 8; Show-Logs influx 12
}

# ---------- 3. thêm / xoá kết nối ----------
function Need-Influx { if (-not (Mode-Of influx)) { Warn 'Chưa cài Influx Agent - chọn mục 2 trước'; return $false }; return $true }
function Add-Conn([switch]$NoRestart) {
    if (-not (Need-Influx)) { return }
    $t = Ask 'Loại: 1 = VMware vCenter, 2 = Proxmox VE' '1'
    if ($t -eq '2') {
        $typ = 'proxmox'; $dport = '8006'; $duser = 'monitor@pve!portal'
        Write-Host '  Proxmox: Datacenter → Permissions → API Tokens → Add (bỏ tick Privilege Separation), gán role PVEAuditor ở path /.'
    } else { $typ = 'vmware'; $dport = '443'; $duser = 'monitor@vsphere.local' }
    $h = Ask 'Địa chỉ (IP / tên miền)'
    if (-not $h) { Err 'Thiếu địa chỉ'; return }
    $port = Ask 'Cổng' $dport
    if ($port -notmatch '^\d+$') { Err 'Cổng không hợp lệ'; return }
    $user = Ask $(if ($typ -eq 'proxmox') { 'Tài khoản (user@realm!tokenid)' } else { 'Tài khoản' }) $duser
    while ($true) {
        $site = Ask 'Tên site (chữ, số, - . _; dùng làm tag site)'
        if ($site -match '^[A-Za-z0-9][A-Za-z0-9._-]*$') { break }
        Warn 'Tên site chỉ gồm chữ không dấu, số, - . _'
    }
    $pw = Ask-Secret $(if ($typ -eq 'proxmox') { 'Secret của API token' } else { 'Mật khẩu vCenter' })
    $cfg = Read-Cfg
    $v = [ordered]@{ type = $typ; host = $h; port = [int]$port; user = $user; site = $site }
    if ($typ -eq 'vmware') { $v.include = @('*'); $v.exclude = @('vCLS-*') }
    $vcs = @($cfg.vcenters | Where-Object { $_ -and -not (([string]$_.host).ToLower() -eq $h.ToLower() -and [int]$_.port -eq [int]$port) })
    $cfg.vcenters = @($vcs + [pscustomobject]$v)
    Save-Cfg $cfg
    $key = Env-Key ([pscustomobject]$v)
    Set-EnvValue (Influx-Env) $key $pw
    Ok "Đã thêm $typ $h (site $site); mật khẩu lưu ở $(Influx-Env) ($key)"
    if (-not $NoRestart) { Start-Influx }
}
function List-Conn {
    if (-not (Need-Influx)) { return $false }
    Write-Host "Kết nối của Influx Agent ($(Influx-Cfg)):" -ForegroundColor White
    $i = 0
    foreach ($v in @((Read-Cfg).vcenters | Where-Object { $_ })) {
        $i++
        $site = if ($v.site) { $v.site } else { 'auto' }
        Write-Host ("{0}) {1,-8} {2}:{3}  user={4}  site={5}{6}" -f $i, $(if ($v.type) { $v.type } else { 'vmware' }), $v.host, $v.port, $v.user, $site, $(if ($v.enabled -eq $false) { '  (đã tắt)' } else { '' }))
    }
    return $true
}
function Remove-Conn {
    if (-not (List-Conn)) { return }
    $n = Ask 'Số thứ tự cần xoá (Enter = huỷ)'
    if (-not $n) { return }
    $cfg = Read-Cfg
    $vcs = [Collections.ArrayList]@($cfg.vcenters | Where-Object { $_ })
    $i = [int]$n - 1
    if ($i -lt 0 -or $i -ge $vcs.Count) { Err "Không có mục $n"; return }
    $v = $vcs[$i]; $vcs.RemoveAt($i)
    $cfg.vcenters = @($vcs)
    Save-Cfg $cfg
    $key = Env-Key $v
    if (-not ($vcs | Where-Object { (Env-Key $_) -eq $key })) { Remove-EnvValue (Influx-Env) $key }
    Ok 'Đã xoá'
    Start-Influx
}

# ---------- trạng thái, log, gỡ ----------
function State-Of([string]$k) {
    switch (Mode-Of $k) {
        'docker' { $s = & docker inspect -f '{{.State.Status}}' (Container-Name $k) 2>&1 | Where-Object { $_ -is [string] }; if (-not $s) { $s = 'chưa chạy' }; "docker: $s" }
        'service' {
            $t = Get-ScheduledTask -TaskName (Task-Name $k) -ErrorAction SilentlyContinue
            if ($t) { "chạy nền (Task Scheduler): $($t.State)" } else { 'chạy nền: chưa đăng ký task' }
        }
        default { 'chưa cài' }
    }
}
function Show-Logs([string]$k, [int]$n = 40) {
    switch (Mode-Of $k) {
        'docker' { & docker logs --tail $n (Container-Name $k) 2>&1 | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" } } }
        'service' {
            $f = if ($k -eq 'portal') { "$Dir\data\collector.log" } else { "$Dir\data\influx-agent.log" }
            if (Test-Path $f) { Get-Content $f -Tail $n -Encoding UTF8 } else { Write-Host "(chưa có log $f)" }
        }
        default { Write-Host "($k`: chưa cài)" }
    }
}
function Pick-Kind { if ((Ask 'Agent nào: 1 = gửi web admin, 2 = Influx Agent' '1') -eq '2') { 'influx' } else { 'portal' } }
function Uninstall-Agent {
    $k = Pick-Kind
    $m = Mode-Of $k
    if (-not $m) { Warn "$k chưa cài"; return }
    if (-not (YesNo "Gỡ agent $k ($m)?" 'n')) { return }
    if ($m -eq 'docker') {
        Push-Location $Here
        try { if ($k -eq 'portal') { & docker compose down } else { & docker compose -f $InfluxCompose down } } finally { Pop-Location }
    } else {
        Stop-Agent $k
        Unregister-ScheduledTask -TaskName (Task-Name $k) -Confirm:$false -ErrorAction SilentlyContinue
    }
    if (YesNo 'Xoá luôn cấu hình + mật khẩu đã lưu của agent này?' 'n') {
        $files = if ($k -eq 'portal') { @("$Dir\portal.env", (Join-Path $Here '.env')) } else { @("$Dir\influx.env", "$Dir\influx-agent.json", (Join-Path $Here '.env.influx'), (Join-Path $Here 'influx-agent.json')) }
        foreach ($f in $files) { if (Test-Path $f) { Remove-Item -Force $f } }
    }
    Set-Mode $k ''
    if (-not (Mode-Of portal) -and -not (Mode-Of influx) -and (Test-Path "$Dir\app") -and (YesNo "Không còn agent chạy nền nào - xoá $Dir\app, venv, data?" 'n')) {
        foreach ($d in "$Dir\app", "$Dir\venv", "$Dir\data", "$Dir\run-agent.ps1") { if (Test-Path $d) { Remove-Item -Recurse -Force $d } }
    }
    Ok "Đã gỡ $k"
}

# ---------- menu ----------
while ($true) {
    Write-Host ''
    Write-Host '══════════ VM Monitor Agent ══════════' -ForegroundColor Cyan
    Write-Host "  Gửi về web admin : $(State-Of portal)"
    Write-Host "  Influx Agent     : $(State-Of influx)"
    Write-Host '──────────────────────────────────────' -ForegroundColor Cyan
    Write-Host '  1) Cài / cập nhật agent GỬI VỀ WEB ADMIN (portal)'
    Write-Host '  2) Cài / cập nhật agent GHI THẲNG INFLUXDB (không cần web admin)'
    Write-Host '  3) Influx Agent: thêm vCenter / Proxmox'
    Write-Host '  4) Influx Agent: xem / xoá vCenter, Proxmox'
    Write-Host '  5) Influx Agent: ghi thử InfluxDB'
    Write-Host '  6) Xem log'
    Write-Host '  7) Khởi động lại agent'
    Write-Host '  8) Gỡ cài đặt'
    Write-Host '  0) Thoát'
    $c = Read-Host 'Chọn'
    if ($null -eq $c) { break }
    try {
        switch ($c.Trim()) {
            '1' { Setup-Portal }
            '2' { Setup-Influx }
            '3' { Add-Conn }
            '4' { Remove-Conn }
            '5' { if (Need-Influx) { [void](Test-Influx) } }
            '6' { Show-Logs (Pick-Kind) 40 }
            '7' { $k = Pick-Kind; if (Mode-Of $k) { Start-Agent $k; Ok 'Đã khởi động lại' } else { Warn "$k chưa cài" } }
            '8' { Uninstall-Agent }
            { $_ -in '0', 'q', 'Q' } { exit 0 }
            default { Warn 'Chọn 0-8' }
        }
    } catch { Err $_.Exception.Message }
}
