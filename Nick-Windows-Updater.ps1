#requires -Version 5.1
<#
 Nick Windows Updater - Windows 11 maintenance utility
 Built-in Windows tools only. Run elevated; an elevation prompt will appear when needed.

 Safety/design notes:
 - The full-screen UI never disables mouse/keyboard input. Press ESC to request a safe stop. Windows secure UI and Start can still appear.
 - RustDesk, eDEX-UI, IDM, System32, user patch folders, browser profiles and personal documents
   are excluded from the software cleanup routines.
 - Microsoft Defender is allowed to quarantine confirmed threats; no Defender exclusions are
   created for remote-access tools or any other application.
 - WSL Ubuntu/Kali distributions are unregistered by explicit request. Their Linux data is deleted.
 - No installed application is uninstalled. Large apps, optional Appx packages and probable
   orphaned uninstall entries are reported; Windows has no dependable built-in last-used
   inventory for arbitrary Win32 apps. Defender handles malware/PUA detection.
 - Windows Update remains functional. Peer-to-peer update sharing is disabled, not updates.
 - Windows.old, restore points, Windows Installer cache, WinSxS reset base, and personal backups
   are not force-deleted. Built-in Disk Cleanup/DISM remove only eligible cleanup data.
 - Taskbar shape/blur, shortcut arrows and desktop icon positions are not changed with unsupported
   Explorer patches or undocumented hooks. The borderless topmost window covers the primary display. It does not block keyboard/mouse input or suppress Windows secure UI.
#>

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$global:NickCancelRequested = $false
$global:NickIsRunning = $false
$global:NickLogPath = $null
$global:NickCurrentPhase = 0
$global:NickTotalPhases = 8
$global:NickPhaseIndex = 1
$global:NickEtaWeights = @(20,8,7,4,2,2,1,1) # rough minutes; Defender scan and disk speed vary widely
$global:NickPhaseStarted = Get-Date
$global:NickAppForm = $null
$global:NickStatusLabel = $null
$global:NickProgressBar = $null
$global:NickPhaseLabel = $null
$global:NickFooterLabel = $null
$global:NickHintLabel = $null
$global:NickPercentLabel = $null
$global:NickRingPanel = $null
$global:NickElapsed = [Diagnostics.Stopwatch]::StartNew()
$global:NickErrors = New-Object System.Collections.Generic.List[string]
$global:NickWarnings = New-Object System.Collections.Generic.List[string]

function Write-NickLog {
    param([Parameter(Mandatory=$true)][string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level='INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($global:NickLogPath) {
        try { Add-Content -LiteralPath $global:NickLogPath -Value $line -Encoding UTF8 } catch {}
    }
    if ($Level -eq 'ERROR') { [void]$global:NickErrors.Add($Message) }
    if ($Level -eq 'WARN')  { [void]$global:NickWarnings.Add($Message) }
}

function Update-NickUI {
    param([string]$Status, [int]$Percent = -1, [string]$Phase = '')
    try {
        if ($global:NickStatusLabel -and $Status) { $global:NickStatusLabel.Text = $Status }
        if ($global:NickPhaseLabel -and $Phase) { $global:NickPhaseLabel.Text = $Phase }
        if ($global:NickProgressBar -and $Percent -ge 0) {
            $safePercent = [Math]::Max(0,[Math]::Min(100,$Percent))
            $global:NickProgressBar.Value = $safePercent
            if ($global:NickPercentLabel) { $global:NickPercentLabel.Text = "$safePercent%" }
            if ($global:NickRingPanel) {
                $global:NickRingPanel.Tag = $safePercent
                $global:NickRingPanel.Invalidate()
            }
        }
        Update-NickFooter
        if ($global:NickAppForm) { [System.Windows.Forms.Application]::DoEvents() }
    } catch {
        Write-NickLog "UI refresh issue: $($_.Exception.Message)" 'WARN'
    }
}

function Update-NickFooter {
    try {
        if (-not $global:NickFooterLabel) { return }
        $battery = 'Battery: unavailable'
        try {
            $p = [System.Windows.Forms.SystemInformation]::PowerStatus
            if ($p.BatteryChargeStatus -band [System.Windows.Forms.BatteryChargeStatus]::NoSystemBattery) {
                $battery = 'Desktop / AC power'
            } else {
                $pct = [int][Math]::Round($p.BatteryLifePercent * 100)
                if ($p.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online) {
                    $battery = "Battery: $pct% · plugged in"
                } elseif ($p.BatteryLifeRemaining -gt 0) {
                    $mins = [int][Math]::Round($p.BatteryLifeRemaining / 60)
                    $battery = "Battery: $pct% · about $mins min left"
                } else { $battery = "Battery: $pct%" }
            }
        } catch {}
        $elapsed = [TimeSpan]::FromSeconds($global:NickElapsed.Elapsed.TotalSeconds)
        $elapsedText = '{0:00}:{1:00}' -f [int]$elapsed.TotalMinutes, $elapsed.Seconds
        $etaText = 'ETA: calculating'
        if ($global:NickPhaseIndex -ge 1 -and $global:NickPhaseIndex -le $global:NickEtaWeights.Count) {
            $etaMinutes = 0
            for ($i = $global:NickPhaseIndex - 1; $i -lt $global:NickEtaWeights.Count; $i++) { $etaMinutes += [int]$global:NickEtaWeights[$i] }
            $etaText = "ETA: about $etaMinutes min"
        } elseif ($global:NickPhaseIndex -gt $global:NickEtaWeights.Count) { $etaText = 'ETA: finishing' }
        $global:NickFooterLabel.Text = "$battery     ·     Elapsed: $elapsedText     ·     $etaText"
    } catch {}
}

function Invoke-NickNative {
    param(
        [Parameter(Mandatory=$true)][string]$FilePath,
        [string]$Arguments = '',
        [string]$DisplayName = 'Working'
    )
    if ($global:NickCancelRequested) { return $false }
    Write-NickLog "$DisplayName started."
    try {
        $proc = Start-Process -FilePath $FilePath -ArgumentList $Arguments -PassThru -WindowStyle Hidden -ErrorAction Stop
        $cancelSent = $false
        while (-not $proc.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            Update-NickFooter
            if ($global:NickCancelRequested) {
                if (-not $cancelSent -and $DisplayName -eq 'Microsoft Defender full scan') {
                    try { Start-Process -FilePath $FilePath -ArgumentList '-Cancel' -WindowStyle Hidden -ErrorAction Stop; $cancelSent = $true; Write-NickLog 'Requested cancellation of the Defender scan.' 'WARN' } catch {}
                }
                Update-NickUI -Status 'Stop requested. Letting the current Windows operation finish safely...' -Phase $DisplayName
            }
            Start-Sleep -Milliseconds 250
            try { $proc.Refresh() } catch {}
        }
        $code = $proc.ExitCode
        Write-NickLog "$DisplayName finished with exit code $code."
        if ($code -ne 0) { Write-NickLog "$DisplayName returned a non-zero exit code ($code). Review the log." 'WARN' }
        return ($code -eq 0)
    } catch {
        Write-NickLog "Could not run $DisplayName : $($_.Exception.Message)" 'ERROR'
        return $false
    }
}

function Get-NickMpCmdRun {
    $candidate = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    $platform = Join-Path $env:ProgramData 'Microsoft\Windows Defender\Platform'
    if (Test-Path -LiteralPath $platform) {
        $found = Get-ChildItem -LiteralPath $platform -Filter MpCmdRun.exe -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Invoke-NickDefender {
    Update-NickUI -Status 'Updating Microsoft Defender security intelligence...' -Phase '01 / Security scan'
    try {
        if (Get-Command Update-MpSignature -ErrorAction SilentlyContinue) {
            Update-MpSignature -ErrorAction Stop | Out-Null
            Write-NickLog 'Microsoft Defender signatures updated.'
        } else { Write-NickLog 'Defender signature cmdlet is unavailable.' 'WARN' }
    } catch { Write-NickLog "Defender signature update: $($_.Exception.Message)" 'WARN' }
    try {
        if (Get-Command Set-MpPreference -ErrorAction SilentlyContinue) {
            Set-MpPreference -PUAProtection Enabled -ErrorAction Stop
            Write-NickLog 'Microsoft Defender PUA protection enabled.'
        }
    } catch { Write-NickLog "Could not enable PUA protection: $($_.Exception.Message)" 'WARN' }
    $mp = Get-NickMpCmdRun
    if ($mp) {
        Update-NickUI -Status 'Running a full Microsoft Defender scan. This can take a long time...' -Phase '01 / Security scan'
        [void](Invoke-NickNative -FilePath $mp -Arguments '-Scan -ScanType 2' -DisplayName 'Microsoft Defender full scan')
    } else {
        try {
            Start-MpScan -ScanType FullScan -ErrorAction Stop
            Write-NickLog 'Microsoft Defender full scan requested using Start-MpScan.'
        } catch { Write-NickLog "Could not start Defender scan: $($_.Exception.Message)" 'ERROR' }
    }
    try {
        $detections = Get-MpThreatDetection -ErrorAction SilentlyContinue
        if ($detections) {
            foreach ($d in $detections) {
                Write-NickLog ("Defender detection: ThreatID={0}; ActionSuccess={1}; Resources={2}" -f $d.ThreatID,$d.ActionSuccess,($d.Resources -join '; ')) 'WARN'
            }
        } else { Write-NickLog 'No recent Defender detections were returned.' }
    } catch { Write-NickLog 'Could not read Defender detection history.' 'WARN' }
}

function Invoke-NickSystemRepair {
    Update-NickUI -Status 'Repairing the Windows component store...' -Phase '02 / Windows repair'
    $dism = Join-Path $env:windir 'System32\dism.exe'
    [void](Invoke-NickNative -FilePath $dism -Arguments '/Online /Cleanup-Image /RestoreHealth' -DisplayName 'DISM RestoreHealth')
    if ($global:NickCancelRequested) { return }
    Update-NickUI -Status 'Checking and repairing protected Windows system files...' -Phase '02 / Windows repair'
    $sfc = Join-Path $env:windir 'System32\sfc.exe'
    [void](Invoke-NickNative -FilePath $sfc -Arguments '/scannow' -DisplayName 'System File Checker')
}

function Remove-NickOldTempFiles {
    $cutoff = (Get-Date).AddDays(-2)
    $targets = @($env:TEMP, (Join-Path $env:windir 'Temp')) | Select-Object -Unique
    foreach ($folder in $targets) {
        if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { continue }
        Write-NickLog "Cleaning old temporary files under $folder (older than 48 hours)."
        try {
            Get-ChildItem -LiteralPath $folder -Force -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cutoff -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch {} }
            Get-ChildItem -LiteralPath $folder -Force -Directory -Recurse -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending |
                ForEach-Object { try { if (-not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } } catch {} }
        } catch { Write-NickLog "Temp cleanup issue in $folder : $($_.Exception.Message)" 'WARN' }
    }
}

function Invoke-NickDiskCleanup {
    Update-NickUI -Status 'Removing eligible temporary files and superseded Windows cleanup data...' -Phase '03 / Storage cleanup'
    Remove-NickOldTempFiles
    try {
        if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
            Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
            Write-NickLog 'Delivery Optimization cache cleared.'
        }
    } catch { Write-NickLog "Delivery Optimization cache cleanup: $($_.Exception.Message)" 'WARN' }
    $cleanmgr = Join-Path $env:windir 'System32\cleanmgr.exe'
    if (Test-Path -LiteralPath $cleanmgr) {
        [void](Invoke-NickNative -FilePath $cleanmgr -Arguments '/VERYLOWDISK' -DisplayName 'Windows Disk Cleanup (default safe profile)')
    } else { Write-NickLog 'Disk Cleanup utility was not found.' 'WARN' }
    $dism = Join-Path $env:windir 'System32\dism.exe'
    [void](Invoke-NickNative -FilePath $dism -Arguments '/Online /Cleanup-Image /StartComponentCleanup' -DisplayName 'DISM component cleanup')
}

function Set-NickBackgroundNetworkPolicy {
    Update-NickUI -Status 'Reducing peer-to-peer update traffic and optional diagnostics...' -Phase '04 / Background activity'
    try {
        $key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
        New-ItemProperty -Path $key -Name DODownloadMode -PropertyType DWord -Value 0 -Force | Out-Null
        Write-NickLog 'Delivery Optimization peer-to-peer mode disabled (HTTP downloads remain available).'
    } catch { Write-NickLog "Could not set Delivery Optimization policy: $($_.Exception.Message)" 'WARN' }
    foreach ($serviceName in @('DiagTrack','dmwappushservice')) {
        try {
            $svc = Get-Service -Name $serviceName -ErrorAction Stop
            if ($svc.Status -eq 'Running') { Stop-Service -Name $serviceName -Force -ErrorAction SilentlyContinue }
            Set-Service -Name $serviceName -StartupType Disabled -ErrorAction Stop
            Write-NickLog "Optional diagnostics service $serviceName disabled."
        } catch {
            Write-NickLog "Could not change optional service $serviceName : $($_.Exception.Message)" 'WARN'
        }
    }
    # Do not disable Windows Update, BITS, Defender, Firewall, Search, SysMain, networking,
    # audio, Store, or device services. They are required or may improve normal responsiveness.
}

function Remove-NickWslDistros {
    Update-NickUI -Status 'Removing Ubuntu and Kali Linux distributions from WSL...' -Phase '05 / WSL cleanup'
    $wsl = Join-Path $env:windir 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $wsl)) { Write-NickLog 'WSL executable not found; skipping.'; return }
    try {
        $raw = & $wsl --list --quiet 2>$null
        $distros = @($raw | ForEach-Object { (($_ -replace "`0",'').Trim()) } | Where-Object { $_ })
        $targets = @($distros | Where-Object { $_ -match '^(?i:Ubuntu)(?:$|[-_ ])' -or $_ -match '^(?i:Kali)(?:$|[-_ ])' -or $_ -match '^(?i:kali-linux)$' })
        foreach ($distro in $targets) {
            if ($global:NickCancelRequested) { return }
            Write-NickLog "Unregistering WSL distribution '$distro'. Its Linux data will be permanently deleted." 'WARN'
            try {
                & $wsl --unregister $distro 2>&1 | ForEach-Object { Write-NickLog ([string]$_) }
                if ($LASTEXITCODE -eq 0) { Write-NickLog "Removed WSL distribution '$distro'." }
                else { Write-NickLog "WSL unregister failed for '$distro' (exit $LASTEXITCODE)." 'WARN' }
            } catch { Write-NickLog "WSL unregister error for '$distro' : $($_.Exception.Message)" 'WARN' }
        }
        if (-not $targets) { Write-NickLog 'No Ubuntu or Kali WSL distributions were found.' }
    } catch { Write-NickLog "Could not enumerate WSL distributions: $($_.Exception.Message)" 'WARN' }
    # Remove only Ubuntu/Kali launcher packages. Windows Terminal itself is preserved.
    try {
        $linuxApps = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(CanonicalGroupLimited\.Ubuntu|KaliLinux)' }
        foreach ($app in $linuxApps) {
            try {
                Remove-AppxPackage -Package $app.PackageFullName -AllUsers -ErrorAction Stop
                Write-NickLog "Removed Linux distro app package $($app.Name)."
            } catch { Write-NickLog "Could not remove distro app $($app.Name): $($_.Exception.Message)" 'WARN' }
        }
        $provisionedLinuxApps = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match '^(CanonicalGroupLimited\.Ubuntu|KaliLinux)' }
        foreach ($app in $provisionedLinuxApps) {
            try {
                Remove-AppxProvisionedPackage -Online -PackageName $app.PackageName -ErrorAction Stop | Out-Null
                Write-NickLog "Removed provisioned Linux distro app $($app.DisplayName)."
            } catch { Write-NickLog "Could not remove provisioned distro app $($app.DisplayName): $($_.Exception.Message)" 'WARN' }
        }
    } catch { Write-NickLog "Linux launcher package cleanup issue: $($_.Exception.Message)" 'WARN' }
}

function Audit-NickOptionalApps {
    Update-NickUI -Status 'Reviewing optional Windows apps without removing installed applications...' -Phase '06 / Application audit'
    # User requested that installed applications remain intact. This phase reports
    # optional inbox apps and large packages; it does not uninstall Win32/Appx apps.
    $reportDir = Join-Path $env:ProgramData 'NickWindowsUpdater\Reports'
    New-Item -Path $reportDir -ItemType Directory -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try {
        $optionalPatterns = @('Microsoft.BingNews','Microsoft.BingWeather','Microsoft.GetHelp','Microsoft.Getstarted','Microsoft.MicrosoftSolitaireCollection','Microsoft.People','Microsoft.WindowsFeedbackHub','Microsoft.Xbox*','Microsoft.YourPhone','Microsoft.MicrosoftOfficeHub')
        $candidates = foreach ($pattern in $optionalPatterns) {
            Get-AppxPackage -AllUsers -Name $pattern -ErrorAction SilentlyContinue |
                Select-Object Name,PackageFullName,Version,InstallLocation
        }
        @($candidates) | Export-Csv -LiteralPath (Join-Path $reportDir "Optional-Appx-Candidates-$stamp.csv") -NoTypeInformation -Encoding UTF8
        Write-NickLog "Optional Windows app audit completed. $(@($candidates).Count) candidates reported; no installed applications were uninstalled."
    } catch { Write-NickLog "Optional app audit failed: $($_.Exception.Message)" 'WARN' }
}

function Set-NickDarkMode {
    Update-NickUI -Status 'Applying Windows dark appearance...' -Phase '07 / Appearance'
    try {
        $personalize = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        if (-not (Test-Path $personalize)) { New-Item -Path $personalize -Force | Out-Null }
        New-ItemProperty -Path $personalize -Name AppsUseLightTheme -PropertyType DWord -Value 0 -Force | Out-Null
        New-ItemProperty -Path $personalize -Name SystemUsesLightTheme -PropertyType DWord -Value 0 -Force | Out-Null
        Write-NickLog 'Dark mode enabled for apps and Windows shell.'
    } catch { Write-NickLog "Dark mode change failed: $($_.Exception.Message)" 'WARN' }
}

function Export-NickReports {
    Update-NickUI -Status 'Building software, startup and security reports...' -Phase '08 / System inventory'
    $reportDir = Join-Path $env:ProgramData 'NickWindowsUpdater\Reports'
    New-Item -Path $reportDir -ItemType Directory -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try {
        $uninstallRoots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        $apps = foreach ($root in $uninstallRoots) {
            Get-ItemProperty -Path $root -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName } |
                Select-Object @{n='Name';e={$_.DisplayName}},@{n='Version';e={$_.DisplayVersion}},@{n='Publisher';e={$_.Publisher}},@{n='InstallDate';e={$_.InstallDate}},@{n='EstimatedSizeMB';e={ if ($_.EstimatedSize) { [Math]::Round($_.EstimatedSize/1024,1) } else { $null } }},@{n='InstallLocation';e={$_.InstallLocation}}
        }
        $apps | Sort-Object Name -Unique | Export-Csv -LiteralPath (Join-Path $reportDir "Installed-Apps-$stamp.csv") -NoTypeInformation -Encoding UTF8
        $apps | Where-Object { $_.EstimatedSizeMB -ge 500 } | Sort-Object EstimatedSizeMB -Descending |
            Export-Csv -LiteralPath (Join-Path $reportDir "Large-Apps-$stamp.csv") -NoTypeInformation -Encoding UTF8
        $startup = Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue |
            Select-Object Name,Command,Location,User
        $startup | Export-Csv -LiteralPath (Join-Path $reportDir "Startup-Items-$stamp.csv") -NoTypeInformation -Encoding UTF8
        $largeApps = @($apps | Where-Object { $_.EstimatedSizeMB -ge 500 } | Sort-Object EstimatedSizeMB -Descending)
        $estimatedTotalMB = [double](($apps | Measure-Object -Property EstimatedSizeMB -Sum).Sum)
        $processes = Get-Process -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First 25 ProcessName,Id,@{n='MemoryMB';e={[Math]::Round($_.WorkingSet64/1MB,1)}}
        $processes | Export-Csv -LiteralPath (Join-Path $reportDir "Top-Memory-Processes-$stamp.csv") -NoTypeInformation -Encoding UTF8
        $orphanCandidates = @($apps | Where-Object { $_.InstallLocation -and -not (Test-Path -LiteralPath $_.InstallLocation) })
        $orphanCandidates | Export-Csv -LiteralPath (Join-Path $reportDir "Possible-Orphaned-App-Entries-$stamp.csv") -NoTypeInformation -Encoding UTF8
        $summary = @(
            "Generated: $(Get-Date -Format s)",
            "Installed application entries: $(@($apps).Count)",
            "Estimated installed size (registry estimates; may be incomplete): $([Math]::Round($estimatedTotalMB/1024,2)) GB",
            "Applications estimated at 500 MB or more: $($largeApps.Count)",
            "Possible orphaned uninstall entries (not removed): $($orphanCandidates.Count)",
            "Important: Windows registry size estimates are not a reliable measurement of actual disk usage. No Win32 applications, shared runtimes, installers, backups, or user data were removed by this inventory."
        )
        $summary | Set-Content -LiteralPath (Join-Path $reportDir "Storage-Audit-$stamp.txt") -Encoding UTF8
        Write-NickLog "Software, storage, startup, memory and possible-orphan reports written to $reportDir. Large apps and orphaned entries are reported, not auto-uninstalled. Estimated app size: $([Math]::Round($estimatedTotalMB/1024,2)) GB."
    } catch { Write-NickLog "Report generation failed: $($_.Exception.Message)" 'WARN' }
}

function Play-NickIntroTone {
    Update-NickUI -Status 'Preparing the maintenance session...' -Phase 'Ready'
    # Short original synthesized chime (~3.4 s). Console.Beep uses the system's normal audio path.
    try {
        [Console]::Beep(523,300); [Console]::Beep(659,300); [Console]::Beep(784,450)
        [Console]::Beep(659,300); [Console]::Beep(698,300); [Console]::Beep(880,650)
        [Console]::Beep(784,550); [Console]::Beep(1046,500)
    } catch {
        try { [System.Media.SystemSounds]::Asterisk.Play(); Start-Sleep -Milliseconds 3000 } catch {}
    }
}

function Set-NickUiLayout {
    try {
        if (-not $global:NickAppForm) { return }
        $w = $global:NickAppForm.ClientSize.Width
        $h = $global:NickAppForm.ClientSize.Height
        $cx = [int]($w / 2)
        $cy = [int]($h / 2)
        if ($global:NickRingPanel) { $global:NickRingPanel.Location = [System.Drawing.Point]::new($cx - 48, [Math]::Max(105,$cy - 205)) }
        if ($global:NickStatusLabel) { $global:NickStatusLabel.Location = [System.Drawing.Point]::new(40,$cy - 78); $global:NickStatusLabel.Width = [Math]::Max(400,$w - 80) }
        if ($global:NickPhaseLabel) { $global:NickPhaseLabel.Location = [System.Drawing.Point]::new(40,$cy - 31); $global:NickPhaseLabel.Width = [Math]::Max(400,$w - 80) }
        if ($global:NickProgressBar) {
            $barWidth = [Math]::Max(360,[Math]::Min(820,$w - 180))
            $global:NickProgressBar.Width = $barWidth
            $global:NickProgressBar.Location = [System.Drawing.Point]::new($cx - [int]($barWidth / 2),$cy + 35)
        }
        if ($global:NickPercentLabel) {
            $pctX = $cx + [int]($barWidth / 2) + 20
            $global:NickPercentLabel.Location = [System.Drawing.Point]::new([Math]::Min($w - 55,$pctX),$cy + 25)
        }
        if ($global:NickFooterLabel) { $global:NickFooterLabel.Location = [System.Drawing.Point]::new(54,[Math]::Max(90,$h - 54)) }
        if ($global:NickHintLabel) { $global:NickHintLabel.Location = [System.Drawing.Point]::new([Math]::Max(54,$w - 260),[Math]::Max(90,$h - 54)) }
    } catch {
        Write-NickLog "UI layout issue: $($_.Exception.Message)" 'WARN'
    }
}

function Show-NickMaintenanceUI {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = 'Nick Windows Updater'
    $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.TopMost = $true
    $form.ShowInTaskbar = $true
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.ControlBox = $false
    $form.BackColor = [System.Drawing.Color]::FromArgb(12,17,26)
    $form.ForeColor = [System.Drawing.Color]::FromArgb(238,242,248)
    $form.KeyPreview = $true
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
    $form.Bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds

    # Header mark and product title.
    $mark = [System.Windows.Forms.Panel]::new()
    $mark.Size = [System.Drawing.Size]::new(42,42)
    $mark.Location = [System.Drawing.Point]::new(52,42)
    $mark.BackColor = [System.Drawing.Color]::FromArgb(35,105,190)
    $mark.Add_Paint({
        param($sender,$e)
        $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $font = [System.Drawing.Font]::new('Segoe UI',[single]18,[System.Drawing.FontStyle]::Bold)
        $brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
        try { $e.Graphics.DrawString('N',$font,$brush,9,5) } finally { $font.Dispose(); $brush.Dispose() }
    })

    $title = [System.Windows.Forms.Label]::new()
    $title.Text = 'Nick Windows Updater'
    $title.Font = [System.Drawing.Font]::new('Segoe UI',[single]22,[System.Drawing.FontStyle]::Bold)
    $title.ForeColor = [System.Drawing.Color]::White
    $title.AutoSize = $true
    $title.Location = [System.Drawing.Point]::new(108,43)

    $subtitle = [System.Windows.Forms.Label]::new()
    $subtitle.Text = 'SYSTEM MAINTENANCE'
    $subtitle.Font = [System.Drawing.Font]::new('Segoe UI',[single]8,[System.Drawing.FontStyle]::Regular)
    $subtitle.ForeColor = [System.Drawing.Color]::FromArgb(112,139,171)
    $subtitle.AutoSize = $true
    $subtitle.Location = [System.Drawing.Point]::new(110,78)

    # Center progress ring.
    $ring = [System.Windows.Forms.Panel]::new()
    $ring.Size = [System.Drawing.Size]::new(96,96)
    $ring.BackColor = $form.BackColor
    $ring.Tag = 0
    $ring.Add_Paint({
        param($sender,$e)
        $graphics = $e.Graphics
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $rect = [System.Drawing.Rectangle]::new(8,8,[Math]::Max(12,$sender.Width - 16),[Math]::Max(12,$sender.Height - 16))
        $trackPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(47,62,82),6)
        $progressPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(67,153,245),6)
        try {
            $graphics.DrawArc($trackPen,$rect,-90,360)
            $value = 0
            try { $value = [Math]::Max(0,[Math]::Min(100,[int]$sender.Tag)) } catch {}
            if ($value -gt 0) { $graphics.DrawArc($progressPen,$rect,-90,[single](3.6 * $value)) }
        } finally { $trackPen.Dispose(); $progressPen.Dispose() }
    })

    $status = [System.Windows.Forms.Label]::new()
    $status.Text = 'Preparing your PC...'
    $status.Font = [System.Drawing.Font]::new('Segoe UI',[single]20,[System.Drawing.FontStyle]::Regular)
    $status.ForeColor = [System.Drawing.Color]::FromArgb(238,242,248)
    $status.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $status.AutoSize = $false
    $status.Height = 44

    $phase = [System.Windows.Forms.Label]::new()
    $phase.Text = 'Initializing maintenance tasks'
    $phase.Font = [System.Drawing.Font]::new('Segoe UI',[single]10,[System.Drawing.FontStyle]::Regular)
    $phase.ForeColor = [System.Drawing.Color]::FromArgb(132,151,174)
    $phase.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $phase.AutoSize = $false
    $phase.Height = 30

    $bar = [System.Windows.Forms.ProgressBar]::new()
    $bar.Minimum = 0
    $bar.Maximum = 100
    $bar.Value = 0
    $bar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
    $bar.Height = 8

    $percent = [System.Windows.Forms.Label]::new()
    $percent.Text = '0%'
    $percent.Font = [System.Drawing.Font]::new('Segoe UI',[single]10,[System.Drawing.FontStyle]::Bold)
    $percent.ForeColor = [System.Drawing.Color]::FromArgb(132,184,239)
    $percent.AutoSize = $true

    $footer = [System.Windows.Forms.Label]::new()
    $footer.Text = 'Battery: checking     ·     Elapsed: 00:00     ·     ETA: calculating'
    $footer.Font = [System.Drawing.Font]::new('Segoe UI',[single]9,[System.Drawing.FontStyle]::Regular)
    $footer.ForeColor = [System.Drawing.Color]::FromArgb(145,159,178)
    $footer.AutoSize = $true

    $hint = [System.Windows.Forms.Label]::new()
    $hint.Text = 'ESC  ·  Safe stop'
    $hint.Font = [System.Drawing.Font]::new('Segoe UI',[single]9,[System.Drawing.FontStyle]::Regular)
    $hint.ForeColor = [System.Drawing.Color]::FromArgb(91,108,129)
    $hint.AutoSize = $true

    $form.Controls.AddRange([System.Windows.Forms.Control[]]@($mark,$title,$subtitle,$ring,$status,$phase,$bar,$percent,$footer,$hint))

    $form.Add_Resize({ Set-NickUiLayout })
    $form.Add_KeyDown({
        if ($_.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            $global:NickCancelRequested = $true
            if ($global:NickStatusLabel) { $global:NickStatusLabel.Text = 'Stop requested. Finishing the current safe operation...' }
        }
    })
    $form.Add_FormClosing({
        if ($global:NickIsRunning) {
            $_.Cancel = $true
            $global:NickCancelRequested = $true
        }
    })

    $global:NickAppForm = $form
    $global:NickStatusLabel = $status
    $global:NickPhaseLabel = $phase
    $global:NickProgressBar = $bar
    $global:NickFooterLabel = $footer
    $global:NickHintLabel = $hint
    $global:NickPercentLabel = $percent
    $global:NickRingPanel = $ring

    Set-NickUiLayout
    $form.Add_Shown({
        param($sender,$eventArgs)
        try {
            $sender.TopMost = $true
            $sender.Bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $sender.Activate()
            Set-NickUiLayout
            Write-NickLog 'Full-screen maintenance UI displayed successfully.'
        } catch { Write-NickLog "UI shown-event issue: $($_.Exception.Message)" 'WARN' }
    })
    $form.Show()
    $form.Activate()
    [System.Windows.Forms.Application]::DoEvents()
}

# --- Preflight and elevation ---
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    if ([int]$os.BuildNumber -lt 22000) {
        Write-Host 'Nick Windows Updater requires Windows 11 (build 22000 or later).' -ForegroundColor Red
        return
    }
} catch { Write-Host 'Could not verify the Windows version.' -ForegroundColor Red; return }

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if (-not $PSCommandPath) { Write-Host 'Save this script as a .ps1 file, then run it again.' -ForegroundColor Yellow; return }
    $argsLine = '-NoProfile -STA -ExecutionPolicy Bypass -NoExit -File "{0}"' -f $PSCommandPath
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try { Start-Process -FilePath $windowsPowerShell -Verb RunAs -ArgumentList $argsLine; return }
    catch { Write-Host "Administrator elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red; return }
}

$logDir = Join-Path $env:ProgramData 'NickWindowsUpdater\Logs'
New-Item -Path $logDir -ItemType Directory -Force | Out-Null
$global:NickLogPath = Join-Path $logDir ('NickWU-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
Write-NickLog 'Nick Windows Updater started on Windows 11.'
Write-NickLog "User: $env:USERDOMAIN\$env:USERNAME"
Write-NickLog 'Protected software: RustDesk, eDEX-UI, IDM. No System32 or patch-folder edits are performed.'
Write-NickLog 'No blanket 130 GB deletion: app sizes, large processes and probable orphaned uninstall entries are audited; installed apps, shared runtimes, backups and user data are not guessed/deleted.' 'WARN'
Write-NickLog 'The maintenance UI is borderless, full-screen and topmost. Windows Start/secure desktop/Task View can still appear; mouse and keyboard remain available, with ESC requesting a safe stop.' 'WARN'

try {
    Show-NickMaintenanceUI
} catch {
    Write-NickLog "Could not create the maintenance screen: $($_.Exception.Message)" 'ERROR'
    if ($_.ScriptStackTrace) { Write-NickLog ([string]$_.ScriptStackTrace) 'ERROR' }
    Write-Host "Nick Windows Updater UI failed. Log: $global:NickLogPath" -ForegroundColor Red
    throw
}
$global:NickIsRunning = $true
Play-NickIntroTone

$phases = @(
    @{ Name='01 / Security scan'; Action={ Invoke-NickDefender } },
    @{ Name='02 / Windows repair'; Action={ Invoke-NickSystemRepair } },
    @{ Name='03 / Storage cleanup'; Action={ Invoke-NickDiskCleanup } },
    @{ Name='04 / Background activity'; Action={ Set-NickBackgroundNetworkPolicy } },
    @{ Name='05 / WSL cleanup'; Action={ Remove-NickWslDistros } },
    @{ Name='06 / Application audit'; Action={ Audit-NickOptionalApps } },
    @{ Name='07 / Appearance'; Action={ Set-NickDarkMode } },
    @{ Name='08 / System inventory and storage audit'; Action={ Export-NickReports } }
)
$global:NickTotalPhases = $phases.Count
$completed = 0
foreach ($item in $phases) {
    if ($global:NickCancelRequested) { break }
    $completed++
    $global:NickPhaseIndex = $completed
    $pct = [int](($completed - 1) / $global:NickTotalPhases * 100)
    Update-NickUI -Status 'Maintenance is in progress...' -Percent $pct -Phase $item.Name
    Write-NickLog "Phase $completed/$($global:NickTotalPhases): $($item.Name)"
    try { & $item.Action } catch { Write-NickLog "Phase failed: $($_.Exception.Message)" 'ERROR' }
    $pct = [int]($completed / $global:NickTotalPhases * 100)
    Update-NickUI -Percent $pct
}

$global:NickIsRunning = $false
if ($global:NickCancelRequested) {
    Update-NickUI -Status 'Maintenance stopped safely. No automatic restart will be scheduled.' -Percent 100 -Phase 'Stopped'
    Write-NickLog 'User requested a stop. Automatic restart cancelled.' 'WARN'
    Start-Sleep -Seconds 5
    try { $global:NickAppForm.Close() } catch {}
    Write-Host "Log: $global:NickLogPath"
    return
}

# Final summary and automatic, cancellable 60-second restart.
Update-NickUI -Status 'Maintenance finished. Preparing to restart your PC...' -Percent 100 -Phase 'Finish'
$global:NickPhaseIndex = $global:NickEtaWeights.Count + 1
Write-NickLog 'All scheduled maintenance phases have completed.'
if ($global:NickErrors.Count -gt 0) { Write-NickLog ("Completed with {0} error(s). See log: {1}" -f $global:NickErrors.Count,$global:NickLogPath) 'WARN' }
if ($global:NickWarnings.Count -gt 0) { Write-NickLog ("Completed with {0} warning(s)." -f $global:NickWarnings.Count) 'WARN' }

$shutdown = Join-Path $env:windir 'System32\shutdown.exe'
try { Start-Process -FilePath $shutdown -ArgumentList '/r /t 60 /c "Nick Windows Updater maintenance completed"' -WindowStyle Hidden }
catch { Write-NickLog "Could not schedule automatic restart: $($_.Exception.Message)" 'ERROR' }
for ($remaining = 60; $remaining -gt 0; $remaining--) {
    if ($global:NickCancelRequested) {
        try { Start-Process -FilePath $shutdown -ArgumentList '/a' -WindowStyle Hidden }
        catch {}
        Update-NickUI -Status 'Restart cancelled. You can restart Windows manually later.' -Phase 'Finish'
        Write-NickLog 'Restart cancelled by user.' 'WARN'
        Start-Sleep -Seconds 5
        try { $global:NickAppForm.Close() } catch {}
        Write-Host "Log: $global:NickLogPath"
        return
    }
    Update-NickUI -Status "Maintenance complete. Restarting in $remaining seconds..." -Phase 'Finish'
    Start-Sleep -Seconds 1
}
Write-NickLog 'Restart countdown completed; Windows is restarting.'
try { $global:NickAppForm.Close() } catch {}
Write-Host "Log: $global:NickLogPath"
