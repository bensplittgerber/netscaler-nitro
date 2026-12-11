#Requires -Version 7.0
<#
.SYNOPSIS
    Offline test of Update-NsFirmware.ps1 against a fake NITRO API and an scp stub (no NetScaler needed).

.DESCRIPTION
    The fake behaves like NetScaler 14.1 in the lab upgrade of 2026-11-12: install with precheck answers
    synchronously, install with Async returns a job id, nsjob reports InProgress, then Success with errorcode 5221,
    reboot makes the next logins fail for a while, after that nsversion reports the new build. Checks:
      1. -WhatIf only reads (version, HA)
      2. an HA primary is refused
      3. -BuildUrl -PreCheckOnly: pre-check, no install
      4. -BuildFile full run: scp stub, size check, backup, pre-check, install WITHOUT y, job polling, reboot, wait
      5. already on the target build: nothing to do
      6. -DeleteOldKernels: install with y, no separate reboot
      7. failed pre-check stops before the install
      8-11. unsaved config, -SaveConfig, pre-check warning, -IgnoreUnsavedConfig
      12-13. -IgnoreCertCheckErrors, another management key after the reboot
      14-16. -RemoveOldBuilds: -WhatIf lists, full run deletes only old builds before the pre-check, nothing old
      17. config changed during the upload: stop with a hint, or save again (-SaveConfig)
      18-20. release line guard: another release refused (-AllowReleaseChange), downgrade refused (-AllowDowngrade)
#>
$ErrorActionPreference = 'Stop'

$state = [hashtable]::Synchronized(@{
    version = '73.46'; target = '73.58'; ha = @(@{ id = 0; ipaddress = '192.0.2.11'; state = 'Secondary' }, @{ id = 1; ipaddress = '192.0.2.10'; state = 'Primary' })
    loginFailures = 0; precheckFail = $false; jobPolls = 0; uploaded = $null
    requests = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
})

$tcp = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $tcp.Start()
$port = $tcp.LocalEndpoint.Port; $tcp.Stop()
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$port/")
$listener.Start()

$server = Start-ThreadJob -ArgumentList $listener, $state -ScriptBlock {
    param($listener, $state)
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        $req  = $ctx.Request
        $path = $req.Url.AbsolutePath -replace '^/nitro/v1/config/', ''
        $query = [uri]::UnescapeDataString($req.Url.Query)
        $body = if ($req.HasEntityBody) { [IO.StreamReader]::new($req.InputStream).ReadToEnd() } else { '' }
        [void]$state.requests.Add("$($req.HttpMethod) $path$query $body")
        $code = 200; $out = @{ errorcode = 0; message = 'Done' }
        switch -Regex ($path) {
            '^login$' {
                if ($state.loginFailures -gt 0) { $state.loginFailures--; $code = 503; $out = @{ errorcode = 1; message = 'Service unavailable' } }
                else { $out.sessionid = 'test-session' }
            }
            '^logout$' { }
            '^nsversion$' { $out.nsversion = @{ version = "NetScaler NS$($state.release): Build $($state.version).nc, Date: Nov  9 2026, 16:02:20   (64-bit)" } }
            '^hanode$' { $out.hanode = @($state.ha) }
            '^nsconfig$' {
                if ($req.HttpMethod -eq 'POST' -and $query -match 'action=save') { $state.configChanged = $false; $code = 201 }
                else { $out.nsconfig = @{ configchanged = $state.configChanged; lastconfigchangedtime = 'Thu Nov  5 14:43:16 2026'; lastconfigsavetime = 'Thu Nov  5 14:42:39 2026' } }
            }
            '^systemfile$' {
                if ($query -match 'filelocation:/var/tmp') {
                    # a stale result with a HIGHER job number from before a reboot, and the current one
                    $stale = '{"global_status":"success","pre_checks":{},"summary":{"passed":14,"total_checks":14}}'
                    $files = @{ 'install_pre_check.300.json' = @('Mon Nov  2 10:00:00 2026', $stale) }
                    if ($state.precheckJson) { $files['install_pre_check.12.json'] = @('Thu Nov 12 19:34:55 2026', $state.precheckJson) }
                    if ($query -match 'filename:([^,]+)') {
                        $f = $files[$Matches[1]]
                        $out.systemfile = @(@{ filename = $Matches[1]; filecontent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($f[1])); fileencoding = 'BASE64' })
                    } else {
                        $out.systemfile = @($files.Keys | ForEach-Object { @{ filename = $_; filelocation = '/var/tmp'; filemodifiedtime = $files[$_][0]; filesize = $files[$_][1].Length } })
                    }
                } elseif ($query -match 'filelocation:/var/nsinstall/([^,&]+)') {
                    # listing of a build folder (old upgrades leave <release>-<build>/ with the tgz in it)
                    $out.systemfile = @($state.nsDirs[$Matches[1]] | Where-Object { $_ } | ForEach-Object { @{ filename = $_.name; filelocation = "/var/nsinstall/$($Matches[1])"; filesize = $_.size } })
                } else {
                    # like the device: a GET with filename returns the content and fails for a build-sized file
                    # ("File too large"); a listing (filelocation only) returns name + size without content
                    $listing = @(@{ filename = 'adc.version'; filelocation = '/var/nsinstall'; filesize = 62 })
                    if ($state.uploaded) { $listing += @{ filename = $state.uploaded.name; filelocation = '/var/nsinstall'; filesize = $state.uploaded.size } }
                    foreach ($t in @($state.nsTop)) { if ($t) { $listing += @{ filename = $t.name; filelocation = '/var/nsinstall'; filesize = $t.size } } }
                    foreach ($d in @($state.nsDirs.Keys)) { $listing += @{ filename = $d; filelocation = '/var/nsinstall'; filesize = 512; filemode = @('DIRECTORY') } }
                    if ($query -match 'filename:') { $code = 599; $out = @{ errorcode = 1; message = 'File too large [Use other method to download the file]' } }
                    else { $out.systemfile = $listing }
                }
            }
            '^systemfile/(.+)$' {
                # DELETE systemfile/<name>?args=filelocation:<folder>
                $name = [uri]::UnescapeDataString($Matches[1])
                if ($query -match 'filelocation:/var/nsinstall/([^,&]+)') {
                    $dir = $Matches[1]; $state.nsDirs[$dir] = @($state.nsDirs[$dir] | Where-Object { $_ -and $_.name -ne $name })
                } else {
                    $state.nsTop = @($state.nsTop | Where-Object { $_ -and $_.name -ne $name })
                }
            }
            '^systembackup$' { $code = 201 }
            '^install$' {
                $b = ($body | ConvertFrom-Json).install
                if ($b.precheck) {
                    if ($state.precheckFail) { $code = 599; $out = @{ errorcode = 3802; message = 'Pre-check failed: config_unsaved' } }
                    else {
                        # like the device: HTTP 201 / errorcode 0 even with warnings; the details are in the result file
                        $checks = [ordered]@{ disk_space = @{ label = 'Disk Space Availability Check'; status = 'success'; message = 'Sufficient disk space' } }
                        if ($state.configChanged) { $checks.config_unsaved = @{ label = 'Unsaved Configuration Check'; status = 'warning'; message = 'Config has been modified since last saved' } }
                        if ($state.certDigestWarn) { $checks.certificate_digest_verification = @{ label = 'SSL Certificate File Integrity Check'; status = 'warning'; message = 'Certificate digest verification failed. This may indicate missing or tampered certificate/key files.' } }
                        if ($state.precheckWarn) { $checks.gateway_logon_customized = @{ label = 'Customized Portal Logon Pages Check'; status = 'warning'; message = 'Customized portal logon pages found' } }
                        $bad = @($checks.Values | Where-Object { $_.status -ne 'success' }).Count
                        $state.precheckJson = @{ global_status = $(if ($bad) { 'warning' } else { 'success' }); pre_checks = $checks
                                                 summary = @{ passed = 14 - $bad; total_checks = 14; warnings = $bad } } | ConvertTo-Json -Depth 5 -Compress
                        $code = 201
                    }
                } else {
                    $state.installY = [bool]$b.y; $state.jobPolls = 0; $code = 201
                    # like the device: API mode aborts on unsaved config unless ignoreUnsavedConfig is sent
                    $state.installUnsavedFail = $state.configChanged -and -not $b.ignoreUnsavedConfig
                    # like the installer: a certKey digest mismatch aborts the API install unless ignorecertcheckerrors is sent
                    if ($state.certDigestWarn -and -not $b.ignorecertcheckerrors) { $state.installUnsavedFail = $true }
                    $out.install = @(@{ id = '211' })
                    if ($b.y) { $state.version = $state.target; $state.loginFailures = 2 }   # -Y: installs and reboots by itself
                }
            }
            '^nsjob/211$' {
                $state.jobPolls++
                if ($state.jobResetOnce -and $state.jobPolls -eq 1) { $abort = $true }    # installer restarts httpd
                elseif ($state.installY) { $code = 503; $out = @{ errorcode = 1; message = 'rebooting' } }
                elseif ($state.installUnsavedFail) { $out.nsjob = @(@{ id = 211; status = 'Failed'; timeelapsed = 25; errorcode = 1490; message = 'Please check the log file /var/tmp/install for more information' }) }
                elseif ($state.jobPolls -lt 2) { $out.nsjob = @(@{ id = 211; status = 'InProgress'; timeelapsed = 30 }) }
                else { $out.nsjob = @(@{ id = 211; status = 'Success'; timeelapsed = 90; errorcode = 5221; message = 'The configuration changes will not take effect until the system is rebooted' }) }
            }
            '^reboot$' { $code = 201; $state.version = $state.target; $state.loginFailures = $state.rebootLoginFailures }
        }
        if ($abort) { $abort = $false; $ctx.Response.Abort(); continue }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($out | ConvertTo-Json -Depth 10 -Compress))
        $ctx.Response.StatusCode = $code
        $ctx.Response.ContentType = 'application/json'
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $ctx.Response.Close()
    }
}

$work = Join-Path ([IO.Path]::GetTempPath()) "nitro-fw-test-$port"
New-Item -ItemType Directory -Path $work -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot '..' 'scripts' '*.ps*1') $work
$update = Join-Path $work 'Update-NsFirmware.ps1'
$build  = Join-Path $work 'build-14.1-73.58_nc_64.tgz'
[IO.File]::WriteAllBytes($build, [byte[]](1..200))
$sha = (Get-FileHash $build -Algorithm SHA256).Hash
# scp stub: records its arguments and "uploads" by telling the fake the file name and size
$scpLog = Join-Path $work 'scp-args.txt'
$scpStub = Join-Path $work 'fake-scp.ps1'
@"
`$args -join ' ' | Set-Content '$scpLog'
`$f = Get-Item `$args[-2]
`$global:FakeUpload = @{ name = `$f.Name; size = `$f.Length }
exit 0
"@ | Set-Content $scpStub
$nsip = "http://127.0.0.1:$port"
$cred = [pscredential]::new('nitro-test', (ConvertTo-SecureString 'fake-nitro-test' -AsPlainText -Force))
$common = @{ NsIp = $nsip; Credential = $cred; PollSeconds = 1; TimeoutMinutes = 2 }

$failures = 0
function Assert($Condition, $Text) {
    if ($Condition) { Write-Host "  PASS  $Text" -ForegroundColor Green }
    else            { Write-Host "  FAIL  $Text" -ForegroundColor Red; $script:failures++ }
}
function Invoke-Update([hashtable]$Params) {
    $err = $null
    $buf = [System.Collections.Generic.List[string]]::new()     # keeps the output written before a throw
    try { & $update @common @Params 6>&1 | ForEach-Object { $buf.Add("$_") } } catch { $err = $_.Exception.Message }
    [pscustomobject]@{ Out = $buf -join "`n"; Error = $err }
}
function Get-Writes { @($state.requests | Where-Object { $_ -match '^POST (install|reboot|systembackup|nsconfig)|^DELETE ' }) }
function Reset-Fake([string]$Role = 'Secondary') {
    $state.version = '73.46'; $state.release = '14.1'; $state.ha[0].state = $Role; $state.loginFailures = 0; $state.precheckFail = $false
    $state.configChanged = $false; $state.precheckWarn = $false; $state.precheckJson = $null; $state.installUnsavedFail = $false
    $state.jobResetOnce = $false; $state.certDigestWarn = $false; $state.rebootLoginFailures = 2; $state.nsTop = @(); $state.nsDirs = @{}
    $state.uploaded = $null; $state.installY = $false; $state.requests.Clear()
}

try {
    Write-Host "`n== 1. -WhatIf" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; WhatIf = $true }
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ((Get-Writes).Count -eq 0) 'nothing sent besides reads'
    Assert ($r.Out -match 'running\s+NetScaler NS14\.1: Build 73\.46' -and $r.Out -match 'HA\s+Secondary') 'shows build and HA role'

    Write-Host "`n== 2. HA primary" -ForegroundColor Cyan
    Reset-Fake 'Primary'
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz' }
    Assert ($r.Error -match 'HA PRIMARY') 'primary refused'
    Assert ((Get-Writes).Count -eq 0) 'nothing changed'

    Write-Host "`n== 3. -BuildUrl -PreCheckOnly" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; PreCheckOnly = $true; NoBackup = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($w.Count -eq 1 -and $w[0] -match '"precheck":true' -and $w[0] -match 'https://files.example.org/build-14.1-73.58_nc_64.tgz') 'only the pre-check sent, with the URL'

    Write-Host "`n== 4. -BuildFile full run" -ForegroundColor Cyan
    Reset-Fake
    # the stub runs in this process: hand its upload to the fake after scp "finished"
    $stubWrapper = Join-Path $work 'scp-wrapper.ps1'
    @"
& '$scpStub' @args
`$state = `$global:FakeState
`$state.uploaded = `$global:FakeUpload
"@ | Set-Content $stubWrapper
    $global:FakeState = $state
    $r = Invoke-Update @{ BuildFile = $build; Sha256 = $sha; ScpCommand = $stubWrapper; SshKey = 'C:\keys\id_test' }
    $w = @(Get-Writes)
    $scp = Get-Content -Raw $scpLog
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($r.Out -match 'SHA256 matches') 'SHA256 checked'
    Assert ($scp -match '-i C:\\keys\\id_test' -and $scp -match 'nsroot@127\.0\.0\.1:/var/nsinstall/') "scp called with key and target ($scp)"
    Assert ($r.Out -match 'uploaded, size checked') 'upload size checked via systemfile'
    Assert (-not (@($state.requests) -match 'systemfile\?args=filename:[^ ]*/var/nsinstall'))'size read from the /var/nsinstall listing, not by file name (File too large)'
    Assert ($w[0] -match '^POST systembackup') 'backup first'
    Assert ($w[1] -match '"precheck":true' -and $w[1] -match 'file:///var/nsinstall/build-14.1-73.58_nc_64.tgz') 'pre-check with file:// URL'
    Assert ($r.Out -match 'pre-check passed \(14/14\)') 'pre-check result file read (14/14)'
    Assert ($w[2] -match '^POST install' -and $w[2] -match '"Async":true' -and $w[2] -notmatch '"y":') 'install async WITHOUT y (old kernel kept)'
    Assert ($r.Out -match 'job 211 InProgress' -and $r.Out -match 'job 211 Success') 'job followed until Success'
    Assert ($w[3] -match '^POST reboot' -and $w[3] -match '"warm":false') 'cold reboot sent'
    Assert ($r.Out -match 'not answering yet' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'waited through the reboot, new build verified'

    Write-Host "`n== 5. already on target" -ForegroundColor Cyan
    $state.requests.Clear()
    $r = Invoke-Update @{ BuildFile = $build; ScpCommand = $stubWrapper }
    Assert ($r.Out -match 'already on NS14\.1: Build 73\.58' -and (Get-Writes).Count -eq 0) 'nothing to do'

    Write-Host "`n== 6. -DeleteOldKernels" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; DeleteOldKernels = $true; NoBackup = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert (@($w | Where-Object { $_ -match '^POST install' -and $_ -match '"y":true' }).Count -eq 1) 'install with y'
    Assert (-not ($w -match '^POST reboot')) 'no separate reboot (installer reboots itself)'
    Assert ($r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'new build verified'

    Write-Host "`n== 7. failed pre-check" -ForegroundColor Cyan
    Reset-Fake; $state.precheckFail = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; NoBackup = $true }
    Assert ($r.Error -match 'Pre-check failed: 3802') "stops with the pre-check error ($($r.Error))"
    Assert (-not ((Get-Writes) -match '"Async"')) 'no install sent'

    Write-Host "`n== 8. unsaved config" -ForegroundColor Cyan
    Reset-Fake; $state.configChanged = $true
    Remove-Item $scpLog -ErrorAction SilentlyContinue
    $r = Invoke-Update @{ BuildFile = $build; ScpCommand = $stubWrapper }
    Assert ($r.Error -match 'unsaved changes' -and $r.Error -match '-SaveConfig') "stops before anything is sent ($($r.Error))"
    Assert ((Get-Writes).Count -eq 0 -and -not (Test-Path $scpLog)) 'no upload, no writes'
    $r = Invoke-Update @{ BuildFile = $build; ScpCommand = $stubWrapper; WhatIf = $true }
    Assert (-not $r.Error -and $r.Out -match 'config\s+UNSAVED') '-WhatIf reports it without stopping'

    Write-Host "`n== 9. -SaveConfig" -ForegroundColor Cyan
    Reset-Fake; $state.configChanged = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; SaveConfig = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($w[0] -match '^POST nsconfig\?action=save' -and $w[1] -match '^POST systembackup') 'saved, then backup'
    Assert ($r.Out -match 'pre-check passed \(14/14\)' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'clean pre-check, upgraded'

    Write-Host "`n== 10. pre-check warning (HTTP 201)" -ForegroundColor Cyan
    Reset-Fake; $state.precheckWarn = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; NoBackup = $true }
    Assert ($r.Error -match 'Pre-check warning: gateway_logon_customized \(13/14') "stops on the warning from the newest result file ($($r.Error))"
    Assert ($r.Out -match '\[WARNING\] Customized Portal Logon Pages Check') 'warning printed'
    Assert (-not ((Get-Writes) -match '"Async"')) 'no install sent'

    Write-Host "`n== 11. -IgnoreUnsavedConfig" -ForegroundColor Cyan
    Reset-Fake; $state.configChanged = $true; $state.jobResetOnce = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; IgnoreUnsavedConfig = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($r.Out -match 'NITRO not answering .*logging in again' -and $r.Out -match 'job 211 Success') 'connection reset during the job: logged in again, job followed to Success'
    Assert (-not ($w -match '^POST nsconfig')) 'config not saved'
    Assert (@($w | Where-Object { $_ -match '^POST install' -and $_ -match '"ignoreUnsavedConfig":true' }).Count -eq 2) 'ignoreUnsavedConfig sent with pre-check and install'
    Assert ($r.Out -match '\[IGNORED\] Unsaved Configuration Check' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'warning shown as IGNORED, upgraded'
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; IgnoreUnsavedConfig = $true; SaveConfig = $true }
    Assert ($r.Error -match 'not both') 'with -SaveConfig: refused'

    Write-Host "`n== 12. -IgnoreCertCheckErrors" -ForegroundColor Cyan
    Reset-Fake; $state.certDigestWarn = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; NoBackup = $true }
    Assert ($r.Error -match 'Pre-check warning: certificate_digest_verification \(13/14') "without the switch: stops on the digest warning ($($r.Error))"
    Assert (-not ((Get-Writes) -match '"Async"')) 'no install sent'
    Reset-Fake; $state.certDigestWarn = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; IgnoreCertCheckErrors = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert (@($w | Where-Object { $_ -match '^POST install' -and $_ -match '"ignorecertcheckerrors":true' }).Count -eq 2) 'ignorecertcheckerrors sent with pre-check and install'
    Assert (-not ($w -match '"ignoreUnsavedConfig"')) 'ignoreUnsavedConfig not sent'
    Assert ($r.Out -match '\[IGNORED\] SSL Certificate File Integrity Check' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'warning shown as IGNORED, upgraded'
    Reset-Fake; $state.certDigestWarn = $true; $state.precheckWarn = $true
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; IgnoreCertCheckErrors = $true; NoBackup = $true }
    Assert ($r.Error -match 'Pre-check warning: gateway_logon_customized \(12/14') "another warning still stops the run ($($r.Error))"

    Write-Host "`n== 13. another management key after the reboot" -ForegroundColor Cyan
    # the fake speaks plain HTTP, so the pin is never checked: the login fails (503) while the module copy reports
    # another live key - what a pinned login sees when the node comes back with a different ns-server certificate
    Add-Content (Join-Path $work 'NetScalerNitro.psm1') "`nfunction Get-NitroPin { param([string]`$NsIp) `$global:FakeLivePin }`nExport-ModuleMember -Function *"
    $pinOld = 'sha256//' + ('A' * 43) + '='; $pinNew = 'sha256//' + ('B' * 43) + '='
    Reset-Fake; $state.rebootLoginFailures = 50; $global:FakeLivePin = $pinNew
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; NoBackup = $true; PinnedPublicKey = $pinOld }
    Assert ($r.Error -match 'has another key' -and $r.Error -match [regex]::Escape($pinNew)) "stops and names the live key ($("$($r.Error)".Substring(0, [Math]::Min(90, "$($r.Error)".Length)))...)"
    Assert (@($r.Out -split "`n" | Where-Object { $_ -match 'answers with another key' }).Count -eq 2) 'two notices, stopped at the third answer'
    Reset-Fake; $global:FakeLivePin = $pinOld
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; NoBackup = $true; PinnedPublicKey = $pinOld }
    Assert (-not $r.Error -and $r.Out -match 'not answering yet' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') "same key: waits as before, upgraded ($($r.Error))"; $state.nsTop = @(); $state.nsDirs = @{}

    Write-Host "`n== 14. -RemoveOldBuilds -WhatIf" -ForegroundColor Cyan
    function Set-OldBuilds {
        # like a lab node before an upgrade: an old build folder, a loose old tgz, the target's own folder
        $state.nsTop  = @(@{ name = 'build-14.1-73.40_nc_64.tgz'; size = 1200MB })
        $state.nsDirs = @{
            '14.1-73.46' = @(@{ name = 'build-14.1-73.46_nc_64.tgz'; size = 1150MB }, @{ name = 'ns-14.1-73.46.gz'; size = 300MB })
            '14.1-73.58' = @(@{ name = 'build-14.1-73.58_nc_64.tgz'; size = 200 })
        }
    }
    Reset-Fake; Set-OldBuilds
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; RemoveOldBuilds = $true; WhatIf = $true }
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ((Get-Writes).Count -eq 0) 'nothing deleted'
    Assert (([regex]::Matches($r.Out, 'would delete')).Count -eq 3 -and $r.Out -match 'would delete /var/nsinstall/14\.1-73\.46/ns-14\.1-73\.46\.gz') 'lists the 3 old files'
    Assert ($r.Out -notmatch 'would delete .*73\.58' -and $r.Out -notmatch 'would delete .*adc\.version') 'target folder and other files not listed'

    Write-Host "`n== 15. -RemoveOldBuilds full run" -ForegroundColor Cyan
    Reset-Fake; Set-OldBuilds
    $r = Invoke-Update @{ BuildFile = $build; Sha256 = $sha; ScpCommand = $stubWrapper; RemoveOldBuilds = $true }
    $w = @(Get-Writes)
    $del = @($w | Where-Object { $_ -match '^DELETE ' })
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($del.Count -eq 3) "3 files deleted ($($del.Count))"
    Assert (@($del | Where-Object { $_ -match 'systemfile/build-14\.1-73\.40_nc_64\.tgz\?args=filelocation:/var/nsinstall ' }).Count -eq 1) 'loose old tgz deleted from /var/nsinstall'
    Assert (@($del | Where-Object { $_ -match 'filelocation:/var/nsinstall/14\.1-73\.46' }).Count -eq 2) 'both files of the old folder deleted'
    Assert (-not ($del -match '73\.58|adc\.version')) 'target build, its folder and other files kept'
    Assert ($w.IndexOf($del[-1]) -lt $w.IndexOf(@($w | Where-Object { $_ -match '"precheck":true' })[0])) 'deleted before the pre-check'
    Assert ($r.Out -match '2650 MB freed' -and $r.Out -match '\[OK\]\s+NS14\.1: Build 73\.58') 'freed space reported, upgraded'

    Write-Host "`n== 16. -RemoveOldBuilds, nothing old" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.58_nc_64.tgz'; RemoveOldBuilds = $true; PreCheckOnly = $true; NoBackup = $true }
    Assert (-not $r.Error -and $r.Out -match 'none found' -and -not ((Get-Writes) -match '^DELETE')) 'none found, nothing deleted'

    Write-Host "`n== 17. config changes during the upload (Console agent)" -ForegroundColor Cyan
    $dirtyWrapper = Join-Path $work 'scp-dirty.ps1'
    @"
& '$scpStub' @args
`$state = `$global:FakeState
`$state.uploaded = `$global:FakeUpload
`$state.configChanged = `$true
"@ | Set-Content $dirtyWrapper
    Reset-Fake; $global:FakeState = $state
    $r = Invoke-Update @{ BuildFile = $build; Sha256 = $sha; ScpCommand = $dirtyWrapper; SshKey = 'C:\keys\id_test' }
    $w = @(Get-Writes)
    Assert ($r.Error -match 'changed since the start' -and $r.Error -match '-SaveConfig') "stops after the upload with a hint ($($r.Error))"
    Assert (-not ($w -match '"precheck":true|systembackup')) 'no backup, no pre-check'
    Assert ($r.Out -match '\(key id_test\)' -and $r.Out -notmatch 'password prompt comes from scp') 'scp line names the key, no password hint'
    Reset-Fake; $global:FakeState = $state
    $r = Invoke-Update @{ BuildFile = $build; Sha256 = $sha; ScpCommand = $dirtyWrapper; SaveConfig = $true }
    $w = @(Get-Writes)
    Assert (-not $r.Error) "no error with -SaveConfig ($($r.Error))"
    Assert ($r.Out -match 'config changed during the upload' -and @($w | Where-Object { $_ -match 'action=save' }).Count -eq 1) 'warned and saved once'
    Assert ($w.IndexOf(@($w | Where-Object { $_ -match 'action=save' })[0]) -lt $w.IndexOf(@($w | Where-Object { $_ -match '"precheck":true' })[0])) 'saved before the pre-check'

    Write-Host "`n== 18. another release line is refused" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-15.1-12.34_nc_64.tgz'; NoBackup = $true }
    Assert ($r.Error -match 'release change 14\.1 -> 15\.1' -and $r.Error -match '-AllowReleaseChange') "refused with a hint ($($r.Error))"
    Assert ((Get-Writes).Count -eq 0) 'nothing sent'
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-15.1-12.34_nc_64.tgz'; WhatIf = $true }
    Assert ($r.Error -match 'release change 14\.1 -> 15\.1') '-WhatIf shows the same refusal'

    Write-Host "`n== 19. -AllowReleaseChange" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-15.1-12.34_nc_64.tgz'; AllowReleaseChange = $true; PreCheckOnly = $true; NoBackup = $true }
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($r.Out -match '\[WARN\]\s+release change 14\.1 -> 15\.1 \(-AllowReleaseChange\)') 'warned'
    Assert (@((Get-Writes) | Where-Object { $_ -match '"precheck":true' -and $_ -match 'build-15\.1-12\.34' }).Count -eq 1) 'pre-check of the 15.1 build sent'

    Write-Host "`n== 20. downgrade" -ForegroundColor Cyan
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.40_nc_64.tgz'; NoBackup = $true }
    Assert ($r.Error -match 'OLDER than the running build 14\.1-73\.46' -and $r.Error -match '-AllowDowngrade') "same release, older build refused ($($r.Error))"
    Assert ((Get-Writes).Count -eq 0) 'nothing sent'
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-14.1-73.40_nc_64.tgz'; AllowDowngrade = $true; PreCheckOnly = $true; NoBackup = $true }
    Assert (-not $r.Error -and $r.Out -match '\[WARN\]\s+downgrade 14\.1-73\.46 -> 14\.1-73\.40') "-AllowDowngrade: warned, goes on ($($r.Error))"
    Reset-Fake
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-13.1-60.29_nc_64.tgz'; AllowReleaseChange = $true; NoBackup = $true }
    Assert ($r.Error -match 'release change 14\.1 -> 13\.1 \(downgrade\)' -and $r.Error -match '-AllowDowngrade') "lower release needs -AllowDowngrade too ($($r.Error))"
    $r = Invoke-Update @{ BuildUrl = 'https://files.example.org/build-13.1-60.29_nc_64.tgz'; AllowReleaseChange = $true; AllowDowngrade = $true; PreCheckOnly = $true; NoBackup = $true }
    Assert (-not $r.Error -and $r.Out -match '\[WARN\]\s+release change 14\.1 -> 13\.1 \(downgrade\)') "both switches: warned, goes on ($($r.Error))"
}
finally {
    $listener.Stop()
    $server | Stop-Job -PassThru | Remove-Job -Force
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable FakeState, FakeUpload, FakeLivePin -Scope Global -ErrorAction SilentlyContinue
}

Write-Host ''
if ($failures) { Write-Host "$failures check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
