#Requires -Version 7.0
<#
.SYNOPSIS
    Upgrades the firmware of ONE NetScaler node via NITRO: upload or download the build, backup, pre-check,
    install, reboot, wait, verify.

.DESCRIPTION
    Steps:
      1. local SHA256 of -BuildFile (compared with -Sha256 when given)
      2. NITRO login to the node itself (its NSIP, not a floating SNIP): current build, HA role
         - already on the target build -> nothing to do
         - another release line than the running one (e.g. 14.1 -> 15.1) -> stops unless -AllowReleaseChange
         - an older build (downgrade) -> stops unless -AllowDowngrade (a lower release needs both switches)
         - HA primary -> stops (upgrade the secondary first, then "force ha failover", then this node) unless -Force
         - unsaved running config -> stops (the installer refuses it in API mode) unless -SaveConfig (save first) or
           -IgnoreUnsavedConfig (NITRO ignoreUnsavedConfig; unsaved changes are lost at the reboot)
      3. build onto the node:
         -BuildFile  scp to /var/nsinstall/<file> (scp.exe asks for the password itself, or -SshKey); skipped when a
                     file with the same size is already there
         -BuildUrl   the NetScaler downloads the build itself (http/https)
         -RemoveOldBuilds: then old builds are deleted from /var/nsinstall via NITRO (DELETE systemfile): build-*.tgz
                     files other than the target, and the files in old <release>-<build> folders (left by earlier
                     upgrades). The target build, its folder and other files stay. The pre-check fails with
                     "Insufficient disk space available on /var" when old builds fill /var; the old kernel for a
                     rollback is on /flash, not here. -WhatIf lists what would be deleted
      4. system backup (basic) unless -NoBackup
      5. NITRO pre-check (install -preCheck: disk space, saved/synced config, licenses, ...). NITRO answers 201 even
         with warnings, so the result file /var/tmp/install_pre_check.<job>.json is read: any warning or failure
         stops the run. -PreCheckOnly stops here
         -IgnoreCertCheckErrors goes on although the SSL certKey digest check warns (NITRO ignorecertcheckerrors):
         for a certKey whose files differ per node by design, e.g. ns-server-certificate on an HA secondary
      6. NITRO install, async: the job is followed until it ends. Without -DeleteOldKernels the installer runs in API
         mode and KEEPS the old kernel on /flash (rollback = select it in the boot loader); it does not reboot.
         -DeleteOldKernels sends "y" = -answerYesToAll: old kernels, signatures and RSA keys are deleted and the node
         reboots by itself.
      7. NITRO reboot (unless -NoReboot), wait until NITRO answers again, verify the build and the HA state.
    -WhatIf runs steps 1-2 only.

    HA pair, in this order:
      ./Update-NsFirmware.ps1 -NsIp https://<secondary NSIP> ...      # secondary first
      force ha failover   (CLI on the primary; or NITRO hafailover)
      ./Update-NsFirmware.ps1 -NsIp https://<old primary NSIP> ...    # now secondary
    Between the two runs the nodes run different builds: HA sync/propagation shows AUTO DISABLED (expected).

.EXAMPLE
    ./Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildFile ~/Downloads/build-14.1-73.58_nc_64.tgz -PinnedPublicKey 'sha256//...' -PreCheckOnly
.EXAMPLE
    ./Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildUrl https://files.example.org/netscaler/build-14.1-73.58_nc_64.tgz -NoProxy
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'File')]
param(
    [Parameter(Mandatory)][string]$NsIp,
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$BuildFile,
    [Parameter(Mandatory, ParameterSetName = 'Url')][string]$BuildUrl,
    [string]$Sha256,                    # expected SHA256 of the build (from the download page); checked for -BuildFile
    [pscredential]$Credential,
    [switch]$SkipCertificateCheck,
    [string]$PinnedPublicKey,
    [switch]$NoProxy,
    [Parameter(ParameterSetName = 'File')][string]$SshUser = 'nsroot',
    [Parameter(ParameterSetName = 'File')][string]$SshKey,       # private key for scp; default: scp asks for the password
    [switch]$SaveConfig,                # save an unsaved running config before the backup (default: stop)
    [switch]$IgnoreUnsavedConfig,       # install anyway (NITRO ignoreUnsavedConfig); unsaved changes are lost at the reboot
    [switch]$IgnoreCertCheckErrors,     # install although the certKey digest check warns (NITRO ignorecertcheckerrors)
    [switch]$RemoveOldBuilds,           # delete old builds from /var/nsinstall before the pre-check (frees /var)
    [switch]$NoBackup,
    [switch]$PreCheckOnly,
    [switch]$NoReboot,
    [switch]$DeleteOldKernels,
    [switch]$Force,                     # allow upgrading an HA primary
    [switch]$AllowReleaseChange,        # allow a build of another release line (e.g. 14.1 -> 15.1); default: refused
    [switch]$AllowDowngrade,            # allow an older build than the running one; default: refused
    [int]$TimeoutMinutes = 30,
    [int]$PollSeconds = 15,             # job polling; the reboot wait uses 4x this before the first login attempt
    [Parameter(ParameterSetName = 'File')][string]$ScpCommand = 'scp.exe'   # tests replace it with a stub
)
$ErrorActionPreference = 'Stop'
if ($SaveConfig -and $IgnoreUnsavedConfig) { throw 'Use -SaveConfig or -IgnoreUnsavedConfig, not both.' }
Import-Module (Join-Path $PSScriptRoot 'NetScalerNitro.psm1') -Force

function Write-Step($Text) { Write-Host "`n# $Text" -ForegroundColor Cyan }
function Get-NsBuild {
    $r = Invoke-Nitro -Method GET -Resource 'nsversion'
    if ($r.ErrorCode -ne 0) { throw "GET nsversion failed: $($r.Message)" }
    "$(@($r.Data.nsversion)[0].version)"
}
function Get-HaSelf {
    $r = Invoke-Nitro -Method GET -Resource 'hanode'
    $nodes = @($r.Data.hanode | Where-Object { $_ })
    [pscustomobject]@{
        Pair  = $nodes.Count -gt 1
        State = "$(($nodes | Where-Object { "$($_.id)" -eq '0' } | Select-Object -First 1).state)"
        Peer  = $nodes | Where-Object { "$($_.id)" -ne '0' } | Select-Object -First 1
    }
}
function Get-InstallFile($Name) {
    # list /var/nsinstall instead of GET systemfile?args=filename:...: with a file name NITRO returns the content
    # (base64) and refuses a build-sized file with "File too large"; the listing carries name + size only
    $r = Invoke-Nitro -Method GET -Resource 'systemfile' -Query @{ args = 'filelocation:%2Fvar%2Fnsinstall' }
    if ($r.ErrorCode -ne 0) { throw "GET systemfile (/var/nsinstall listing) failed: $($r.Message)" }
    @($r.Data.systemfile) | Where-Object { $_ -and $_.filename -eq $Name } | Select-Object -First 1
}
function Get-NsFolder($Location) {
    # listing of one folder (name, size, filemode; a folder has filemode DIRECTORY)
    $r = Invoke-Nitro -Method GET -Resource 'systemfile' -Query @{ args = "filelocation:$([uri]::EscapeDataString($Location))" }
    if ($r.ErrorCode -ne 0) { throw "GET systemfile ($Location listing) failed: $($r.Message)" }
    @($r.Data.systemfile) | Where-Object { $_ -and $_.filename }
}
function Get-OldBuild($TargetFile) {
    # old builds in /var/nsinstall: build-*.tgz other than the target, and the files in old <release>-<build> folders.
    # Never the target file, never the target's own folder, never other files (adc.version, ...)
    $targetDir = $TargetFile -replace '^build-(.+?)_nc(_64)?\.tgz$', '$1'          # e.g. 14.1-73.66
    foreach ($e in Get-NsFolder '/var/nsinstall') {
        $isDir = "$($e.filemode)" -match 'DIRECTORY'
        if ($isDir -and $e.filename -match '^\d+\.\d+-\d+\.\d+' -and $e.filename -notmatch "^$([regex]::Escape($targetDir))(\D|$)") {
            foreach ($f in Get-NsFolder "/var/nsinstall/$($e.filename)") {
                if ("$($f.filemode)" -match 'DIRECTORY') { continue }
                [pscustomobject]@{ Location = "/var/nsinstall/$($e.filename)"; Name = $f.filename; Size = [long]$f.filesize }
            }
        } elseif (-not $isDir -and $e.filename -match '^build-.+_nc(_64)?\.tgz$' -and $e.filename -ne $TargetFile) {
            [pscustomobject]@{ Location = '/var/nsinstall'; Name = $e.filename; Size = [long]$e.filesize }
        }
    }
}
function Get-ConfigState {
    $r = Invoke-Nitro -Method GET -Resource 'nsconfig'
    if ($r.ErrorCode -ne 0) { throw "GET nsconfig failed: $($r.Message)" }
    $c = @($r.Data.nsconfig)[0]
    [pscustomobject]@{
        Unsaved = "$($c.configchanged)" -match '^(true|yes)$'
        Changed = $c.lastconfigchangedtime
        Saved   = $c.lastconfigsavetime
    }
}
function ConvertFrom-NsTime($Text) {
    # "Thu Nov 12 19:29:56 2026" / "Thu Nov  5 14:43:16 2026"
    $t = [datetime]::MinValue
    [void][datetime]::TryParseExact(("$Text".Trim() -replace '\s+', ' '), 'ddd MMM d HH:mm:ss yyyy',
        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$t)
    $t
}
function Get-PreCheckResult {
    # the pre-check writes /var/tmp/install_pre_check.<job>.json; NITRO answers 201 for it even with warnings
    $r = Invoke-Nitro -Method GET -Resource 'systemfile' -Query @{ args = 'filelocation:%2Fvar%2Ftmp' }
    if ($r.ErrorCode -ne 0) { return $null }
    $f = @($r.Data.systemfile) | Where-Object { $_ -and $_.filename -match '^install_pre_check\.(\d+)\.json$' } |
        Sort-Object { ConvertFrom-NsTime $_.filemodifiedtime }, { [int]($_.filename -replace '\D', '') } |
        Select-Object -Last 1       # newest by time: job ids start over after a reboot
    if (-not $f) { return $null }
    $r = Invoke-Nitro -Method GET -Resource 'systemfile' -Query @{ args = "filename:$($f.filename),filelocation:%2Fvar%2Ftmp" }
    if ($r.ErrorCode -ne 0) { return $null }
    $content = "$(@($r.Data.systemfile)[0].filecontent)"
    try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($content)) | ConvertFrom-Json } catch { $null }
}
function Connect-Node { Connect-Nitro -NsIp $NsIp -Credential $Credential -SkipCertificateCheck:$SkipCertificateCheck -PinnedPublicKey $PinnedPublicKey -NoProxy:$NoProxy }

# --- 1. build file ------------------------------------------------------------------------------------------------
$fileName = if ($BuildFile) { Split-Path -Leaf $BuildFile } else { Split-Path -Leaf ([uri]$BuildUrl).AbsolutePath }
if ($fileName -notmatch '^build-(\d+\.\d+)-(\d+\.\d+)_nc_64\.tgz$') {
    throw "'$fileName' does not look like a NetScaler build (build-<release>-<build>_nc_64.tgz)."
}
$targetRelease = $Matches[1]; $targetBuild = $Matches[2]
$target = "NS$($Matches[1]): Build $($Matches[2])"     # as in "NetScaler NS14.1: Build 73.58.nc, ..."
if ($BuildFile) {
    $BuildFile = (Resolve-Path $BuildFile).Path
    $size = (Get-Item $BuildFile).Length
    Write-Step "Build file $fileName ($([math]::Round($size / 1MB)) MB)"
    $hash = (Get-FileHash $BuildFile -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Host "  SHA256 $hash"
    if ($Sha256) {
        if ($hash -ne $Sha256.Trim().ToLowerInvariant()) { throw "SHA256 mismatch: expected $Sha256" }
        Write-Host '  [OK]      SHA256 matches -Sha256' -ForegroundColor Green
    } else {
        Write-Host '  compare it with the checksum on the download page (or pass -Sha256)' -ForegroundColor Yellow
    }
    $url = "file:///var/nsinstall/$fileName"
} else {
    $url = $BuildUrl
}

# --- 2. node ------------------------------------------------------------------------------------------------------
if (-not $Credential) { $Credential = Get-Credential -Message "NetScaler NITRO login ($NsIp)" }
Connect-Node
$rebooting = $false
try {
    $before = Get-NsBuild
    $ha = Get-HaSelf
    Write-Step 'Node'
    Write-Host "  running   $before"
    Write-Host "  target    $target"
    Write-Host "  HA        $(if ($ha.Pair) { "$($ha.State) (peer $($ha.Peer.ipaddress): $($ha.Peer.state))" } else { 'standalone' })"
    if ($before -match [regex]::Escape($target) + '\.') {
        Write-Host "  [OK]      already on $target - nothing to do" -ForegroundColor Green
        return
    }
    # release line and direction: a build of another release (14.1 -> 15.1) or an older build is refused unless
    # explicitly allowed - Console's image library lists every release next to each other
    if ($before -notmatch 'NS(\d+\.\d+): Build (\d+\.\d+)') { throw "Cannot read the running release from '$before' - nothing changed." }
    $runRelease = $Matches[1]; $runBuild = $Matches[2]
    $older = [version]$targetRelease -lt [version]$runRelease -or ($targetRelease -eq $runRelease -and [version]$targetBuild -lt [version]$runBuild)
    if ($targetRelease -ne $runRelease) {
        $what = "release change $runRelease -> $targetRelease$(if ($older) { ' (downgrade)' })"
        if (-not $AllowReleaseChange) { throw "Target $target is a $what. Only builds of the running release ($runRelease) are installed unless -AllowReleaseChange is given - nothing changed." }
        if ($older -and -not $AllowDowngrade) { throw "Target $target is a $what - add -AllowDowngrade as well. Nothing changed." }
        Write-Host "  [WARN]    $what (-AllowReleaseChange)" -ForegroundColor Yellow
    } elseif ($older) {
        if (-not $AllowDowngrade) { throw "Target $target is OLDER than the running build $runRelease-$runBuild (downgrade). Use -AllowDowngrade if that is intended - nothing changed." }
        Write-Host "  [WARN]    downgrade $runRelease-$runBuild -> $targetRelease-$targetBuild (-AllowDowngrade)" -ForegroundColor Yellow
    }
    if ($ha.Pair -and $ha.State -eq 'Primary' -and -not $Force) {
        throw "This node is the HA PRIMARY. Upgrade the secondary first, then 'force ha failover', then this node (or -Force)."
    }
    # unsaved config: the pre-check only warns, the installer (API mode) then aborts with
    # "Detected configuration changes after the last save" - stop here, before the upload
    $cfg = Get-ConfigState
    Write-Host "  config    $(if ($cfg.Unsaved) { "UNSAVED changes (last change $($cfg.Changed), last save $($cfg.Saved))" } else { 'saved' })"
    if ($WhatIfPreference) {
        if ($RemoveOldBuilds) {
            $old = @(Get-OldBuild $fileName)
            Write-Host "  old builds $(if ($old) { '' } else { 'none in /var/nsinstall' })"
            foreach ($o in $old) { Write-Host ("  would delete {0}/{1} ({2} MB)" -f $o.Location, $o.Name, [math]::Round($o.Size / 1MB)) }
        }
        Write-Host "`nWhat if: upload/$(if ($RemoveOldBuilds) { 'remove old builds/' })backup/pre-check/install/reboot of $target on $NsIp"
        return
    }
    if ($cfg.Unsaved -and $IgnoreUnsavedConfig) {
        Write-Host '  [WARN]    unsaved changes ignored (-IgnoreUnsavedConfig): they are lost at the reboot' -ForegroundColor Yellow
    } elseif ($cfg.Unsaved -and -not $SaveConfig) {
        throw "The running config has unsaved changes - the installer refuses that. Check 'diff ns config', then 'save ns config' (or -SaveConfig, or -IgnoreUnsavedConfig to install without saving)."
    }

    # --- 3. build onto the node -----------------------------------------------------------------------------------
    if ($BuildFile) {
        Write-Step "Upload to /var/nsinstall/$fileName"
        $remote = Get-InstallFile $fileName
        if ($remote -and [long]$remote.filesize -eq $size) {
            Write-Host "  [EXISTS]  same size already on the node - not uploaded again" -ForegroundColor Yellow
        } else {
            $hostName = ([uri]$NsIp).Host
            $scpArgs = @('-o', 'ServerAliveInterval=30')
            if ($SshKey) { $scpArgs += @('-i', $SshKey, '-o', 'BatchMode=yes') }
            $scpArgs += @($BuildFile, "$SshUser@$($hostName):/var/nsinstall/")
            Write-Host "  scp $fileName -> $SshUser@$($hostName):/var/nsinstall/$(if ($SshKey) { '  (key ' + (Split-Path $SshKey -Leaf) + ')' } else { '  (password prompt comes from scp)' })"
            & $ScpCommand @scpArgs
            if ($LASTEXITCODE -ne 0) { throw "scp failed (exit $LASTEXITCODE)" }
            # the NITRO session may have idled out during a long upload
            Disconnect-Nitro; Connect-Node
            $remote = Get-InstallFile $fileName
            if (-not $remote -or [long]$remote.filesize -ne $size) {
                throw "Upload check failed: node reports $(if ($remote) { "$($remote.filesize) bytes" } else { 'no such file' }) in /var/nsinstall, local file has $size bytes."
            }
            Write-Host "  [OK]      uploaded, size checked ($size bytes)" -ForegroundColor Green
        }
    }

    if ($RemoveOldBuilds) {
        Write-Step 'Remove old builds from /var/nsinstall (-RemoveOldBuilds)'
        $old = @(Get-OldBuild $fileName)
        if (-not $old) { Write-Host '  none found' }
        $freed = 0
        foreach ($o in $old) {
            $r = Invoke-Nitro -Method DELETE -Resource "systemfile/$([uri]::EscapeDataString($o.Name))" -Query @{ args = "filelocation:$([uri]::EscapeDataString($o.Location))" }
            if ($r.ErrorCode -ne 0) { throw "DELETE $($o.Location)/$($o.Name) failed: $($r.ErrorCode) $($r.Message)" }
            $freed += $o.Size
            Write-Host ("  [DELETED] {0}/{1} ({2} MB)" -f $o.Location, $o.Name, [math]::Round($o.Size / 1MB)) -ForegroundColor Yellow
        }
        if ($old) { Write-Host "  [OK]      $([math]::Round($freed / 1MB)) MB freed (empty folders stay)" -ForegroundColor Green }
    }

    # --- 4. backup --------------------------------------------------------------------------------------------------
    # read again: an upload takes minutes, and a Console built-in agent changes the config on its own in that time
    if ($BuildFile -or $RemoveOldBuilds) {
        $was = $cfg.Unsaved; $cfg = Get-ConfigState
        if ($cfg.Unsaved -and -not $was) { Write-Host "  [WARN]    config changed during the upload (last change $($cfg.Changed))" -ForegroundColor Yellow }
        if ($cfg.Unsaved -and -not $SaveConfig -and -not $IgnoreUnsavedConfig) {
            throw "The running config changed since the start ($($cfg.Changed)) - the installer refuses unsaved changes. Run again with -SaveConfig (the build stays on the node, it is not uploaded again)."
        }
    }
    if ($cfg.Unsaved -and $SaveConfig) {
        Write-Step 'Save config (-SaveConfig)'
        [void](Save-NitroConfig)
    }
    if (-not $NoBackup) {
        Write-Step 'Backup'
        [void](New-NitroBackup)
    }

    # --- 5. pre-check ---------------------------------------------------------------------------------------------
    Write-Step "Pre-check $url"
    $pre = @{ url = $url; precheck = $true }
    if ($IgnoreUnsavedConfig) { $pre.ignoreUnsavedConfig = $true }
    if ($IgnoreCertCheckErrors) { $pre.ignorecertcheckerrors = $true }
    $r = Invoke-Nitro -Method POST -Resource 'install' -Body @{ install = $pre }
    if ($r.ErrorCode -ne 0) { throw "Pre-check failed: $($r.ErrorCode) $($r.Message)" }
    $pc = Get-PreCheckResult
    if (-not $pc) {
        Write-Host '  [WARN]    pre-check accepted, but its result file (/var/tmp/install_pre_check.<job>.json) could not be read' -ForegroundColor Yellow
    } else {
        $issues = @($pc.pre_checks.PSObject.Properties | Where-Object { $_.Value.status -ne 'success' })
        # the pre-check reports these two as warnings even when the override is sent; the installer then honours it
        $ignored = @($issues | Where-Object { ($IgnoreUnsavedConfig -and $_.Name -eq 'config_unsaved') -or
                                              ($IgnoreCertCheckErrors -and $_.Name -eq 'certificate_digest_verification') })
        $fatal   = @($issues | Where-Object { $_ -notin $ignored })
        foreach ($i in $issues) {
            $tag = if ($i -in $ignored) { 'IGNORED' } else { $i.Value.status.ToUpper() }
            Write-Host ("  [{0,-7}] {1}: {2}" -f $tag, $i.Value.label, $i.Value.message) -ForegroundColor Yellow
        }
        if ($fatal.Count -or ($pc.global_status -notin 'success', 'warning')) {
            throw "Pre-check $($pc.global_status): $(($fatal | ForEach-Object Name) -join ', ') ($($pc.summary.passed)/$($pc.summary.total_checks) passed). $(if ($fatal | Where-Object Name -eq 'config_unsaved') { 'Run again with -SaveConfig.' } else { 'Fix it and run again.' })"
        }
        Write-Host "  [OK]      pre-check passed ($($pc.summary.passed)/$($pc.summary.total_checks))" -ForegroundColor Green
    }
    if ($PreCheckOnly) { Write-Host "`n-PreCheckOnly: nothing installed."; return }

    # --- 6. install -----------------------------------------------------------------------------------------------
    Write-Step "Install $target$(if ($DeleteOldKernels) { ' (deletes old kernels, reboots by itself)' } else { ' (old kernel kept)' })"
    $body = @{ url = $url; Async = $true }
    if ($DeleteOldKernels) { $body.y = $true }
    if ($IgnoreUnsavedConfig) { $body.ignoreUnsavedConfig = $true }
    if ($IgnoreCertCheckErrors) { $body.ignorecertcheckerrors = $true }
    $r = Invoke-Nitro -Method POST -Resource 'install' -Body @{ install = $body }
    if ($r.ErrorCode -ne 0) { throw "Install failed to start: $($r.ErrorCode) $($r.Message)" }
    $jobId = "$(@($r.Data.install)[0].id)"
    Write-Host "  job $jobId started"
    $end = (Get-Date).AddMinutes($TimeoutMinutes)
    $job = $null; $lost = 0
    while ((Get-Date) -lt $end) {
        Start-Sleep -Seconds $PollSeconds
        # the installer restarts the web services while it copies files: a poll can be reset or the session gone.
        # Log in again and keep polling (seen on a VPX: "An existing connection was forcibly closed")
        $j = $null; $why = $null
        try { $j = Invoke-Nitro -Method GET -Resource "nsjob/$jobId" } catch { $why = $_.Exception.Message }
        if (-not $why -and $j.ErrorCode -ne 0) { $why = "$($j.ErrorCode) $($j.Message)" }
        if ($why) {
            if ($DeleteOldKernels) { break }   # the node is rebooting by itself
            if (++$lost -gt 10) { throw "GET nsjob/$jobId failed $lost times in a row, last: $why" }
            Write-Host "  job $jobId - NITRO not answering ($why); logging in again" -ForegroundColor Yellow
            try { Disconnect-Nitro 6>$null } catch { }
            try { Connect-Node 6>$null } catch { }
            continue
        }
        $lost = 0
        $job = @($j.Data.nsjob)[0]
        Write-Host "  job $jobId $($job.status) ($($job.timeelapsed) s)"
        if ($job.status -ne 'InProgress') { break }
    }
    if ($job -and $job.status -in 'Failed', 'TimedOut') { throw "Install job $jobId $($job.status): $($job.errorcode) $($job.message)" }
    if (-not $DeleteOldKernels -and (-not $job -or $job.status -ne 'Success')) { throw "Install job $jobId did not finish within $TimeoutMinutes minutes." }
    if ($job.message) { Write-Host "  $($job.message)" }     # 5221: takes effect after the reboot

    # --- 7. reboot ------------------------------------------------------------------------------------------------
    if ($DeleteOldKernels) { $rebooting = $true }
    elseif ($NoReboot) { Write-Host "`n-NoReboot: installed, $target becomes active with the next reboot."; return }
    else {
        Write-Step 'Reboot'
        $r = Invoke-Nitro -Method POST -Resource 'reboot' -Body @{ reboot = @{ warm = $false } }
        if ($r.ErrorCode -ne 0) { throw "Reboot failed: $($r.ErrorCode) $($r.Message)" }
        $rebooting = $true
    }
}
finally {
    if ($rebooting) { try { Disconnect-Nitro } catch { } } else { Disconnect-Nitro }
}

# --- wait until the node answers on the new build ---------------------------------------------------------------
Write-Step "Waiting for $NsIp (up to $TimeoutMinutes min)"
Start-Sleep -Seconds (4 * $PollSeconds)
$end = (Get-Date).AddMinutes($TimeoutMinutes)
$after = $null
$seen = $null
$otherKey = 0
while ((Get-Date) -lt $end -and -not $after) {
    try {
        Connect-Node 6>$null
        $seen = Get-NsBuild
        # the node may still answer on the old build for a few seconds before it goes down
        if ($seen -match [regex]::Escape($target) + '\.') { $after = $seen; break }
        Disconnect-Nitro 6>$null
        $otherKey = 0
        Write-Host "  still on the old build ($((Get-Date).ToString('HH:mm:ss')))" -ForegroundColor DarkGray
    } catch {
        # a node that is up but presents another management key is not "down": the pinned login can never succeed.
        # Seen on an HA secondary: its first reboot after the HA join loads the primary's ns-server certificate
        # (copied by the HA file sync). Stop after three such answers in a row instead of waiting for the timeout.
        $livePin = $null
        if ($PinnedPublicKey) { try { $livePin = Get-NitroPin -NsIp $NsIp } catch { } }
        if ($livePin -and $livePin -ne $PinnedPublicKey) {
            if (++$otherKey -ge 3) {
                throw "$NsIp is up again, but its management certificate has another key: $livePin (pinned: $PinnedPublicKey). The reboot loaded a different ns-server certificate - on an HA secondary usually the primary's, copied by the HA file sync. Compare the new pin with the peer's pin (or out of band), then run again with -PinnedPublicKey '<new pin>' to verify the build."
            }
            Write-Host "  answers with another key than the pinned one ($((Get-Date).ToString('HH:mm:ss')))" -ForegroundColor Yellow
        } else {
            $otherKey = 0
            Write-Host "  not answering yet ($((Get-Date).ToString('HH:mm:ss')))" -ForegroundColor DarkGray
        }
    }
    Start-Sleep -Seconds $PollSeconds
}
if (-not $after) { throw "$NsIp is not on $target after $TimeoutMinutes minutes (last seen: $(if ($seen) { $seen } else { 'no answer' })) - check the console." }
try {
    $ha = Get-HaSelf
    Write-Host "  running   $after"
    if ($ha.Pair) { Write-Host "  HA        $($ha.State) (peer $($ha.Peer.ipaddress): $($ha.Peer.state)) - HA sync shows AUTO DISABLED while the peer runs another build; once both run '$target' it syncs again" }
} finally { Disconnect-Nitro }
Write-Host "  [OK]      $target" -ForegroundColor Green
