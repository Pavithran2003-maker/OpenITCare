[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [ValidateSet('Health','Network','Software','Updates','CleanupTemp','BrowserCache','All')]
    [string]$Task = 'Health',
    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$OutputDir = Join-Path $Root 'output'
$LogDir = Join-Path $OutputDir 'logs'
$ReportDir = Join-Path $OutputDir 'reports'
New-Item -ItemType Directory -Force -Path $LogDir,$ReportDir | Out-Null
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogFile = Join-Path $LogDir "OpenITCare-$Stamp.log"
$script:Results = [System.Collections.Generic.List[object]]::new()

function Write-Log {
    param([string]$Message,[ValidateSet('INFO','WARN','ERROR')][string]$Level='INFO')
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Level,$Message
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}
function Add-Result {
    param([string]$Section,[string]$Name,[object]$Value,[string]$Status='OK')
    $script:Results.Add([pscustomobject]@{Section=$Section;Name=$Name;Value=[string]$Value;Status=$Status})
}
function Get-Settings {
    $path = Join-Path $Root 'config/settings.json'
    if (Test-Path $path) { return (Get-Content -Raw -LiteralPath $path | ConvertFrom-Json) }
    return [pscustomobject]@{CleanupOlderThanDays=7;NetworkTestTargets=@('1.1.1.1','8.8.8.8');BrowserCache=$true}
}
function Invoke-Health {
    Write-Log 'Collecting system health information.'
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $cs = Get-CimInstance Win32_ComputerSystem
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        $uptime = (Get-Date) - $os.LastBootUpTime
        Add-Result 'System' 'Computer' $env:COMPUTERNAME
        Add-Result 'System' 'Manufacturer / model' ("{0} {1}" -f $cs.Manufacturer,$cs.Model)
        Add-Result 'System' 'Windows' ("{0} ({1})" -f $os.Caption,$os.Version)
        Add-Result 'System' 'Last boot' $os.LastBootUpTime
        Add-Result 'System' 'Uptime' ("{0} days, {1} hours" -f [math]::Floor($uptime.TotalDays),$uptime.Hours)
        Add-Result 'System' 'CPU' $cpu.Name
        Add-Result 'System' 'RAM (GB)' ([math]::Round($cs.TotalPhysicalMemory/1GB,2))
        Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
            $freePct = if ($_.Size) { [math]::Round(100*$_.FreeSpace/$_.Size,1) } else { 0 }
            Add-Result 'Disk' ("{0} total (GB)" -f $_.DeviceID) ([math]::Round($_.Size/1GB,2))
            Add-Result 'Disk' ("{0} free (GB)" -f $_.DeviceID) ([math]::Round($_.FreeSpace/1GB,2))
            Add-Result 'Disk' ("{0} free (%)" -f $_.DeviceID) $freePct $(if($freePct -lt 10){'WARN'}else{'OK'})
        }
    } catch { Write-Log $_.Exception.Message 'ERROR' }
}
function Invoke-Network {
    Write-Log 'Collecting network configuration and testing configured targets.'
    Get-NetIPConfiguration | ForEach-Object {
        Add-Result 'Network' 'Interface' $_.InterfaceAlias
        Add-Result 'Network' 'IPv4' (($_.IPv4Address.IPAddress) -join ', ')
        Add-Result 'Network' 'Gateway' (($_.IPv4DefaultGateway.NextHop) -join ', ')
        Add-Result 'Network' 'DNS' (($_.DNSServer.ServerAddresses) -join ', ')
    }
    $settings = Get-Settings
    foreach ($target in $settings.NetworkTestTargets) {
        $ok = Test-Connection -ComputerName $target -Count 2 -Quiet -ErrorAction SilentlyContinue
        Add-Result 'Connectivity' "Ping $target" $(if($ok){'Reachable'}else{'No reply'}) $(if($ok){'OK'}else{'WARN'})
    }
}
function Invoke-Software {
    Write-Log 'Collecting installed application inventory.'
    $paths = @('HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
    foreach ($p in $paths) {
        Get-ItemProperty $p -ErrorAction SilentlyContinue | Where-Object {$_.DisplayName} | ForEach-Object {
            Add-Result 'Software' $_.DisplayName ("Version: {0}; Publisher: {1}" -f $_.DisplayVersion,$_.Publisher)
        }
    }
}
function Invoke-Updates {
    Write-Log 'Checking recent Windows update history (report only).'
    try {
        Get-HotFix -ErrorAction Stop | Sort-Object InstalledOn -Descending | Select-Object -First 20 | ForEach-Object {
            Add-Result 'Windows Updates' $_.HotFixID ("{0} - {1}" -f $_.InstalledOn,$_.Description)
        }
    } catch { Add-Result 'Windows Updates' 'HotFix query' $_.Exception.Message 'WARN' }
    $svc = Get-Service wuauserv -ErrorAction SilentlyContinue
    if ($svc) { Add-Result 'Windows Updates' 'Windows Update service' $svc.Status }
}
function Invoke-SafeCleanup {
    param([string[]]$Targets,[int]$OlderThanDays,[string]$Label)
    $cutoff = (Get-Date).AddDays(-[math]::Abs($OlderThanDays))
    foreach ($target in $Targets) {
        if (-not (Test-Path -LiteralPath $target)) { Write-Log "Skipping missing path: $target" 'WARN'; continue }
        $files = Get-ChildItem -LiteralPath $target -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object {$_.LastWriteTime -lt $cutoff}
        $count = @($files).Count
        Add-Result $Label "Eligible files: $target" $count
        foreach ($file in $files) {
            if ($WhatIf) { Write-Log "WHATIF would remove $($file.FullName)"; continue }
            if (-not $Apply) { Write-Log 'Cleanup not run: pass -Apply to authorize deletion.' 'WARN'; break }
            try {
                if ($PSCmdlet.ShouldProcess($file.FullName,'Delete old temporary file')) {
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                }
            } catch { Write-Log ("Skipped {0}: {1}" -f $file.FullName,$_.Exception.Message) 'WARN' }
        }
    }
}
function Invoke-CleanupTemp {
    $settings = Get-Settings
    $days = [int]$settings.CleanupOlderThanDays
    $targets = @($env:TEMP, (Join-Path $env:WINDIR 'Temp')) | Select-Object -Unique
    Invoke-SafeCleanup -Targets $targets -OlderThanDays $days -Label 'Temp cleanup'
}
function Invoke-BrowserCache {
    $settings = Get-Settings
    if (-not $settings.BrowserCache) { Write-Log 'Browser cache cleanup disabled in settings.'; return }
    $targets = @(
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Default\Cache\Cache_Data'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data\Default\Cache\Cache_Data')
    )
    foreach ($name in @('chrome','msedge')) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) {
            Write-Log "Skipping $name cache because the browser is running. Close it and retry." 'WARN'
            Add-Result 'Browser cache' $name 'Skipped: browser is running' 'WARN'
            $targets = $targets | Where-Object {$_ -notlike "*\$name\*"}
        }
    }
    Invoke-SafeCleanup -Targets $targets -OlderThanDays 0 -Label 'Browser cache'
}
function Export-Reports {
    $csv = Join-Path $ReportDir "OpenITCare-$Stamp.csv"
    $html = Join-Path $ReportDir "OpenITCare-$Stamp.html"
    $script:Results | Export-Csv -NoTypeInformation -Encoding UTF8 -LiteralPath $csv
    $body = $script:Results | ConvertTo-Html -Title 'OpenITCare endpoint report' -PreContent "<h1>OpenITCare endpoint report</h1><p>Computer: $env:COMPUTERNAME | Generated: $(Get-Date)</p>" | Out-String
    Set-Content -LiteralPath $html -Value $body -Encoding UTF8
    Write-Log "Reports saved: $csv and $html"
}

Write-Log "Starting task: $Task"
switch ($Task) {
    'Health' { Invoke-Health }
    'Network' { Invoke-Network }
    'Software' { Invoke-Software }
    'Updates' { Invoke-Updates }
    'CleanupTemp' { Invoke-CleanupTemp }
    'BrowserCache' { Invoke-BrowserCache }
    'All' { Invoke-Health; Invoke-Network; Invoke-Software; Invoke-Updates }
}
Export-Reports
Write-Log 'Completed.'
