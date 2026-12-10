#Requires -Version 7.0
<#
.SYNOPSIS
    Offline test of Get-NsConsoleFirmware.ps1 against a fake NetScaler Console service API (no Citrix Cloud needed).

.DESCRIPTION
    The fake answers like the Console service did on 2026-12-10: login with ID + Secret returns a session id that
    must come back as cookie SESSID, "ns" lists the managed instances, the image library lists standard, FIPS and
    Linux builds of several releases. Checks:
      1. login (ID, Secret, isCloud header), session cookie on every later request, logout, nothing but GET between
      2. newest build of the same release, compared as numbers (73.66 is newer than 73.9), flavor and release kept
      3. an instance on the newest build is [OK]; an unreadable version or a release without library build [UNKNOWN]
      4. -Instance filters by host name or NSIP with wildcards
      5. -Flavor Fips / Linux pick the other image names
      6. image library error: clear message, logout still sent
      7. failed login: clear message, the secret appears nowhere
      8. table output and summary line
#>
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..' 'scripts' 'Get-NsConsoleFirmware.ps1'

$state = [hashtable]::Synchronized(@{
    loginOk = $true; libraryFail = $false
    requests = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
})

$tcp = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $tcp.Start()
$port = $tcp.LocalEndpoint.Port; $tcp.Stop()
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$port/")
$listener.Start()

$server = Start-ThreadJob -ArgumentList $listener, $state -ScriptBlock {
    param($listener, $state)
    $ver = { param($rel, $build) "NetScaler NS${rel}: Build $build.nc, Date: Nov  9 2026, 16:02:20   (64-bit)" }
    $img = { param($rel, $build, $file) @{ version = $rel; build = $build; name = "$rel-$build"; filename = $file; tag = 'build_img'; type = 'ADC'; remote = $true; sha = ''
                                           end_of_maintenance = 'Tue, 15 Sep 2026 00:00:00 GMT'; end_of_life = 'Wed, 15 Sep 2027 00:00:00 GMT' } }
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        $req  = $ctx.Request
        $body = if ($req.HasEntityBody) { [IO.StreamReader]::new($req.InputStream).ReadToEnd() } else { '' }
        [void]$state.requests.Add([pscustomobject]@{
            Method = $req.HttpMethod; Path = $req.Url.AbsolutePath; Query = [uri]::UnescapeDataString($req.Url.Query); Body = $body
            IsCloud = $req.Headers['isCloud']; Cookie = "$($req.Headers['Cookie'])" })
        $code = 200; $out = @{ errorcode = 0; message = 'Done' }
        $authed = "$($req.Headers['Cookie'])" -match 'SESSID=test-session'
        switch -Regex ($req.Url.AbsolutePath) {
            '^/nitro/v2/config/login$' {
                if ($req.HttpMethod -eq 'POST') {
                    $b = $body | ConvertFrom-Json
                    if ($state.loginOk -and $b.login.ID -eq 'sp-id' -and $b.login.Secret -eq 'sp-secret') { $out.login = @(@{ sessionid = 'test-session'; tenant_name = 'tenant1' }) }
                    else { $code = 401; $out = @{ errorcode = 2138; message = 'Not authorized' } }
                }
            }
            '^/nitro/v2/config/ns$' {
                if (-not $authed) { $code = 401; $out = @{ errorcode = 354; message = 'Not logged in' }; break }
                $out.ns = @(
                    @{ hostname = 'ns02'; ip_address = '192.0.2.12'; version = (& $ver '14.1' '73.58'); ha_master_state = 'Primary';   instance_state = 'Up' }
                    @{ hostname = 'ns01'; ip_address = '192.0.2.11'; version = (& $ver '14.1' '73.58'); ha_master_state = 'Secondary'; instance_state = 'Up' }
                    @{ hostname = 'ns03'; ip_address = '192.0.2.21'; version = (& $ver '14.1' '73.66'); ha_master_state = 'Primary';   instance_state = 'Up' }
                    @{ hostname = 'ns04'; ip_address = '192.0.2.31'; version = (& $ver '13.1' '60.32'); ha_master_state = '';          instance_state = 'Up' }
                    @{ hostname = 'old1'; ip_address = '192.0.2.41'; version = (& $ver '12.1' '65.25'); ha_master_state = '';          instance_state = 'Up' }
                    @{ hostname = 'odd1'; ip_address = '192.0.2.51'; version = '';                         ha_master_state = '';          instance_state = 'Down' }
                )
            }
            '^/resource_library/nitro/v1/config/resources$' {
                if (-not $authed) { $code = 401; $out = @{ errorcode = 354; message = 'Not logged in' }; break }
                if ($state.libraryFail) { $code = 400; $out = @{ errorcode = 10005; message = 'Invalid resource' }; break }
                $out = @{ total_count = 9; resources = @(
                    (& $img '15.1' '9.34'   'build-15.1-9.34_lx_64.tgz')
                    (& $img '14.1' '73.9'   'build-14.1-73.9_nc_64.tgz')
                    (& $img '14.1' '73.66'  'build-14.1-73.66_nc_64.tgz')
                    (& $img '14.1' '73.66'  'build-14.1-73.66_lx_64.tgz')
                    (& $img '14.1' '73.68'  'build-14.1-73.68.fips_nc_64.tgz')
                    (& $img '14.1' '72.61'  'build-14.1-72.61_nc_64.tgz')
                    (& $img '13.1' '64.43'  'build-13.1-64.43_nc_64.tgz')
                    (& $img '13.1' '63.21'  'build-13.1-63.21_nc_64.tgz')
                    (& $img '13.1' '37.296' 'build-13.1-37.296.fips_nc_64.tgz')
                ) }
            }
            default { $code = 400; $out = @{ errorcode = 10005; message = 'Invalid resource' } }
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($out | ConvertTo-Json -Depth 6 -Compress))
        $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = 'application/json'
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
    }
}

$failures = 0
function Assert($Condition, $Text) {
    if ($Condition) { Write-Host "  [PASS] $Text" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Text" -ForegroundColor Red; $script:failures++ }
}
$cred = [pscredential]::new('sp-id', (ConvertTo-SecureString 'sp-secret' -AsPlainText -Force))
function Invoke-Check([hashtable]$Params = @{}) {
    $state.requests.Clear()
    $r = [pscustomobject]@{ Out = @(); Text = ''; Error = $null }
    try {
        $all = & $script -ConsoleUrl "http://127.0.0.1:$port" -Credential $cred -NoProxy @Params 6>&1 3>&1
        $r.Out  = @($all | Where-Object { $_ -is [pscustomobject] })
        $r.Text = ($all | Out-String -Width 300)
    } catch { $r.Error = "$($_.Exception.Message)" }
    $r
}

try {
    Write-Host '== 1. session handling' -ForegroundColor Cyan
    $r = Invoke-Check @{ PassThru = $true }
    $q = @($state.requests)
    Assert (-not $r.Error) "no error ($($r.Error))"
    Assert ($q[0].Method -eq 'POST' -and $q[0].Path -eq '/nitro/v2/config/login' -and $q[0].Body -match '"ID":"sp-id"' -and $q[0].Body -match '"Secret":"sp-secret"') 'login posts ID and Secret'
    Assert (@($q | Where-Object { $_.IsCloud -ne 'true' }).Count -eq 0) 'isCloud: true on every request'
    Assert (@($q | Select-Object -Skip 1 | Where-Object { $_.Cookie -notmatch 'SESSID=test-session' }).Count -eq 0) 'session cookie SESSID on every request after the login'
    Assert ($q[-1].Method -eq 'DELETE' -and $q[-1].Path -eq '/nitro/v2/config/login') 'logout last'
    Assert (@($q | Select-Object -Skip 1 | Select-Object -SkipLast 1 | Where-Object Method -ne 'GET').Count -eq 0 -and $q.Count -eq 4) 'between login and logout: two GET requests, nothing else'
    Assert ($q[2].Query -match 'type=ADC' -and $q[2].Query -match 'action=filterEOLVersions') 'image library query as the Console GUI sends it'

    Write-Host "`n== 2. newest build of the same release" -ForegroundColor Cyan
    $by = @{}; $r.Out | ForEach-Object { $by[$_.Name] = $_ }
    Assert ($r.Out.Count -eq 6 -and ($r.Out.Name -join ',') -eq 'ns01,ns02,ns03,ns04,odd1,old1') 'six instances, sorted by name'
    Assert ($by.ns01.Current -eq '14.1-73.58' -and $by.ns01.Latest -eq '14.1-73.66' -and $by.ns01.Status -eq 'UPDATE' -and $by.ns01.UpdateAvailable) '14.1-73.58 -> 14.1-73.66 (73.66 beats 73.9; FIPS 73.68, Linux and 15.1 ignored)'
    Assert ($by.ns01.Image -eq 'build-14.1-73.66_nc_64.tgz') 'image name for an upgrade job'
    Assert ($by.ns04.Latest -eq '13.1-64.43' -and $by.ns04.Status -eq 'UPDATE' -and $by.ns04.Image -eq 'build-13.1-64.43_nc_64.tgz') '13.1 stays on 13.1'
    Assert ($by.ns01.EndOfLife -eq '2027-09-15' -and $by.ns01.EndOfMaintenance -eq '2026-09-15') 'end of maintenance / life as dates'
    Assert ($by.ns01.Ha -eq 'Secondary' -and $by.ns02.Ha -eq 'Primary' -and $by.ns01.Ip -eq '192.0.2.11') 'HA role and NSIP passed through'

    Write-Host "`n== 3. OK and UNKNOWN" -ForegroundColor Cyan
    Assert ($by.ns03.Status -eq 'OK' -and -not $by.ns03.UpdateAvailable -and -not $by.ns03.Image) 'on the newest build: OK, no image'
    Assert ($by.old1.Status -eq 'UNKNOWN' -and $by.old1.Current -eq '12.1-65.25' -and -not $by.old1.Latest) 'release without a library build: UNKNOWN'
    Assert ($by.odd1.Status -eq 'UNKNOWN' -and -not $by.odd1.UpdateAvailable) 'unreadable version: UNKNOWN'

    Write-Host "`n== 4. -Instance" -ForegroundColor Cyan
    $r = Invoke-Check @{ PassThru = $true; Instance = 'ns0[12]', '192.0.2.31' }
    Assert (($r.Out.Name -join ',') -eq 'ns01,ns02,ns04') 'host name wildcard and NSIP'
    $r = Invoke-Check @{ Instance = 'nothing*' }
    Assert (-not $r.Error -and $r.Text -match 'No managed NetScaler instance matches') 'no match: message, no error'

    Write-Host "`n== 5. -Flavor" -ForegroundColor Cyan
    $r = Invoke-Check @{ PassThru = $true; Flavor = 'Fips'; Instance = 'ns01', 'ns04' }
    Assert ($r.Out[0].Image -eq 'build-14.1-73.68.fips_nc_64.tgz' -and $r.Out[1].Latest -eq '13.1-37.296' -and $r.Out[1].Status -eq 'OK') 'Fips: FIPS images only (13.1-37.296 is older than 60.32: OK)'
    $r = Invoke-Check @{ PassThru = $true; Flavor = 'Linux'; Instance = 'ns01', 'ns04' }
    Assert ($r.Out[0].Image -eq 'build-14.1-73.66_lx_64.tgz' -and $r.Out[1].Status -eq 'UNKNOWN') 'Linux: lx image, none for 13.1'

    Write-Host "`n== 6. image library error" -ForegroundColor Cyan
    $state.libraryFail = $true
    $r = Invoke-Check @{ PassThru = $true }
    $state.libraryFail = $false
    Assert ($r.Error -match 'image library failed: HTTP 400, errorcode 10005' -and $r.Error -match 'not part of the published API') "clear message ($($r.Error))"
    Assert (@($state.requests)[-1].Method -eq 'DELETE') 'logout still sent'

    Write-Host "`n== 7. failed login" -ForegroundColor Cyan
    $state.loginOk = $false
    $r = Invoke-Check @{ PassThru = $true }
    $state.loginOk = $true
    Assert ($r.Error -match 'Console login failed' -and $r.Error -match 'HTTP 401, errorcode 2138') "clear message ($($r.Error))"
    Assert ($r.Error -notmatch 'sp-secret' -and @($state.requests).Count -eq 1) 'secret not in the message, no request after the failed login'

    Write-Host "`n== 8. table and summary" -ForegroundColor Cyan
    $r = Invoke-Check
    Assert ($r.Text -match 'ns01\s+192\.0\.2\.11\s+Secondary\s+Up\s+14\.1-73\.58\s+14\.1-73\.66\s+\[UPDATE\]\s+build-14\.1-73\.66_nc_64\.tgz') 'table row with status and image'
    Assert ($r.Text -match '6 instance\(s\): 1 on the newest standard build, 3 with an update available, 2 unknown') 'summary line'
    Assert ($r.Text -notmatch 'sp-secret|test-session') 'no secret or session id in the output'
}
finally {
    $listener.Stop()
    $server | Stop-Job -PassThru | Remove-Job -Force
}

Write-Host ''
if ($failures) { Write-Host "$failures check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
