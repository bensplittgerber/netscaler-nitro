#Requires -Version 7.0
<#
.SYNOPSIS
    Read-only firmware check through NetScaler Console service (Citrix Cloud): lists the managed NetScaler
    instances with their build and the newest build of the same release in the Console image library.

.DESCRIPTION
    Runs on demand, changes nothing (login, three GET requests, logout):
      1. login with a Citrix Cloud service principal (ID + secret; Console role "ReadOnly" is enough)
      2. GET ns                      managed instances: name, NSIP, build, HA role, state
      3. GET resource_library/...    builds Console offers for upgrade jobs ("image library")
      4. per instance: newest library build of the SAME release (14.1 stays 14.1) and the same flavor
         -> [OK] on the newest build, [UPDATE] newer build available, [UNKNOWN] build not readable or no
            library build for that release

    The image name in the output (build-<release>-<build>_nc_64.tgz) is what a Console upgrade job takes as
    image_name. This script does not start one.

    The image library call is the one the Console GUI uses. It is not part of the published NITRO reference and can
    change; the script then stops with a clear message.

    Service principal: Citrix Cloud > Identity and Access Management > API Access > Service principals, custom
    access, NetScaler Console "ReadOnly". -Credential takes the ID as user name and the secret as password; without
    it the script asks. To keep it on disk (Windows, DPAPI, this user on this machine only):
      Get-Credential | Export-Clixml ~/.secrets/netscaler-console-api.xml

.PARAMETER ConsoleUrl
    The Console service address as shown in the browser, e.g. https://<pop>.adm.cloud.com (host name is enough).

.PARAMETER Instance
    Only these instances: host names or NSIPs, wildcards allowed. Default: all.

.PARAMETER Flavor
    Which library builds count: Standard (build-..._nc_64.tgz), Fips (...fips_nc_64.tgz) or Linux (..._lx_64.tgz).

.EXAMPLE
    ./Get-NsConsoleFirmware.ps1 -ConsoleUrl https://console.example.org
.EXAMPLE
    $cred = Import-Clixml ~/.secrets/netscaler-console-api.xml
    ./Get-NsConsoleFirmware.ps1 -ConsoleUrl https://console.example.org -Credential $cred -Instance 'ns0*' -PassThru |
        Where-Object UpdateAvailable
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConsoleUrl,
    [pscredential]$Credential,              # user name = service principal ID, password = secret; prompted when missing
    [string[]]$Instance,                    # host names or NSIPs, wildcards allowed
    [ValidateSet('Standard', 'Fips', 'Linux')][string]$Flavor = 'Standard',
    [switch]$PassThru,                      # return the result objects (CSV/JSON/monitoring) instead of a table
    [switch]$NoProxy,
    [ValidateRange(5, 600)][int]$TimeoutSec = 60
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($ConsoleUrl -notmatch '^https?://') { $ConsoleUrl = "https://$ConsoleUrl" }
$uri  = [uri]$ConsoleUrl
$root = $uri.GetLeftPart([UriPartial]::Authority)
if (-not $Credential) { $Credential = Get-Credential -Message 'Citrix Cloud service principal: ID / secret' }

$flavorPattern = @{
    Standard = '^build-\d+\.\d+-\d+\.\d+_nc_64\.tgz$'
    Fips     = '^build-\d+\.\d+-\d+\.\d+\.fips_nc_64\.tgz$'
    Linux    = '^build-\d+\.\d+-\d+\.\d+_lx_64\.tgz$'
}[$Flavor]

$session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
$headers = @{ isCloud = 'true'; Accept = 'application/json' }

function Invoke-Console {
    # one request; returns status + parsed body, never throws on an HTTP error status
    param([string]$Method = 'GET', [Parameter(Mandatory)][string]$Path, $Body)
    $p = @{
        Method = $Method; Uri = "$root$Path"; Headers = $headers; WebSession = $session; TimeoutSec = $TimeoutSec
        SkipHttpErrorCheck = $true; StatusCodeVariable = 'status'; NoProxy = [bool]$NoProxy
    }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Depth 5 -Compress); $p.ContentType = 'application/json' }
    $data = Invoke-RestMethod @p
    [pscustomobject]@{ Status = $status; Data = $data }
}

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object -or $Object -is [string]) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value }
}

function Get-ConsoleError($Response) {
    # "HTTP 400, errorcode 10005 Invalid resource" - never the body itself (a login answer could echo the request)
    $text = "HTTP $($Response.Status)"
    $code = Get-Prop $Response.Data 'errorcode'
    if ($null -ne $code) { $text += ", errorcode $code $(Get-Prop $Response.Data 'message')" }
    $text
}

function ConvertTo-Date($Text) {
    $d = [datetime]::MinValue
    if ($Text -and [datetime]::TryParse([string]$Text, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$d)) { $d.ToString('yyyy-MM-dd') }
}

# --- login ---------------------------------------------------------------------------------------------------
$login = Invoke-Console -Method POST -Path '/nitro/v2/config/login' -Body @{
    login = @{ ID = $Credential.UserName; Secret = $Credential.GetNetworkCredential().Password }
}
$sid = Get-Prop (@(Get-Prop $login.Data 'login') | Select-Object -First 1) 'sessionid'
if (-not $sid) { throw "Console login failed at ${root}: $(Get-ConsoleError $login). Check the service principal ID / secret and the Console address." }
$session.Cookies.Add([System.Net.Cookie]::new('SESSID', [string]$sid, '/', $uri.Host))

try {
    # --- managed instances -------------------------------------------------------------------------------------
    $ns = Invoke-Console -Path '/nitro/v2/config/ns'
    if ($ns.Status -ne 200 -or -not $ns.Data.PSObject.Properties['ns']) { throw "Reading the managed instances (ns) failed: $(Get-ConsoleError $ns)" }
    $nodes = @($ns.Data.ns)
    if ($Instance) {
        $nodes = @($nodes | Where-Object { $n = $_; @($Instance | Where-Object { "$(Get-Prop $n 'hostname')" -like $_ -or "$(Get-Prop $n 'ip_address')" -like $_ }).Count })
    }

    # --- image library -----------------------------------------------------------------------------------------
    $lib = Invoke-Console -Path '/resource_library/nitro/v1/config/resources?type=ADC&action=filterEOLVersions&pageno=1&pagesize=1000'
    if ($lib.Status -ne 200 -or $lib.Data -is [string] -or -not $lib.Data.PSObject.Properties['resources']) {
        throw "Reading the Console image library failed: $(Get-ConsoleError $lib). This call is not part of the published API (the Console GUI uses it) and may have changed."
    }
    $images = @($lib.Data.resources | Where-Object { "$(Get-Prop $_ 'filename')" -match $flavorPattern } | ForEach-Object {
        $v = $null
        if ([version]::TryParse("$(Get-Prop $_ 'build')", [ref]$v)) {
            [pscustomobject]@{ Release = "$(Get-Prop $_ 'version')"; Build = $v; Image = $_.filename
                               EndOfMaintenance = ConvertTo-Date (Get-Prop $_ 'end_of_maintenance'); EndOfLife = ConvertTo-Date (Get-Prop $_ 'end_of_life') }
        }
    })
    $total = Get-Prop $lib.Data 'total_count'
    if ($total -and [int]$total -gt @($lib.Data.resources).Count) { Write-Warning "Image library: $(@($lib.Data.resources).Count) of $total builds read; the newest build may be missing." }

    # --- compare -----------------------------------------------------------------------------------------------
    $result = foreach ($n in $nodes) {
        $release = $null; $build = $null
        if ("$(Get-Prop $n 'version')" -match 'NS(\d+\.\d+):\s*Build\s+(\d+\.\d+)') { $release = $Matches[1]; $build = [version]$Matches[2] }
        $latest = $images | Where-Object Release -eq $release | Sort-Object Build -Descending | Select-Object -First 1
        $status = if (-not $build -or -not $latest) { 'UNKNOWN' } elseif ($latest.Build -gt $build) { 'UPDATE' } else { 'OK' }
        [pscustomobject]@{
            Name             = Get-Prop $n 'hostname'
            Ip               = Get-Prop $n 'ip_address'
            Ha               = Get-Prop $n 'ha_master_state'
            State            = Get-Prop $n 'instance_state'
            Current          = if ($build) { "$release-$build" } else { Get-Prop $n 'version' }
            Latest           = if ($latest) { "$($latest.Release)-$($latest.Build)" }
            Status           = $status
            UpdateAvailable  = $status -eq 'UPDATE'
            Image            = if ($status -eq 'UPDATE') { $latest.Image }
            EndOfMaintenance = if ($latest) { $latest.EndOfMaintenance }
            EndOfLife        = if ($latest) { $latest.EndOfLife }
        }
    }
    $result = @($result | Sort-Object Name)
}
finally {
    try { [void](Invoke-Console -Method DELETE -Path '/nitro/v2/config/login') } catch { Write-Verbose "logout: $($_.Exception.Message)" }
}

if ($PassThru) { return $result }

if (-not $result.Count) { Write-Host 'No managed NetScaler instance matches.' -ForegroundColor Yellow; return }
Write-Host (($result | Format-Table Name, Ip, Ha, State, Current, Latest, @{ n = 'Status'; e = { "[$($_.Status)]" } }, Image, EndOfLife -AutoSize |
    Out-String -Width 250).TrimEnd())
$updates = @($result | Where-Object UpdateAvailable).Count
$unknown = @($result | Where-Object Status -eq 'UNKNOWN').Count
$color   = if ($updates -or $unknown) { 'Yellow' } else { 'Green' }
Write-Host ("{0} instance(s): {1} on the newest {2} build, {3} with an update available, {4} unknown" -f $result.Count, ($result.Count - $updates - $unknown), $Flavor.ToLower(), $updates, $unknown) -ForegroundColor $color
