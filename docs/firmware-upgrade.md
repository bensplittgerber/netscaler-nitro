# Firmware upgrade

`Update-NsFirmware.ps1` upgrades **one** NetScaler node through NITRO: build onto the node, backup, pre-check,
install, reboot, wait, verify. For an HA pair it runs once per node (secondary first).

```powershell
# upload with scp (scp asks for the nsroot password itself, or use -SshKey), pre-check only
./scripts/Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildFile ~/Downloads/build-14.1-73.58_nc_64.tgz `
    -Sha256 <checksum from the download page> -PinnedPublicKey 'sha256//...' -PreCheckOnly

# the whole upgrade (the upload is skipped when the same file is already on the node)
./scripts/Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildFile ~/Downloads/build-14.1-73.58_nc_64.tgz `
    -Sha256 <checksum> -PinnedPublicKey 'sha256//...'

# or let the NetScaler download the build from an internal web server (no upload from PowerShell)
./scripts/Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildUrl https://files.example.org/netscaler/build-14.1-73.58_nc_64.tgz
```

Connect to the node's own NSIP, not to a floating SNIP: the floating address moves to the other node during a
failover.

## What the script does

| Step | How | Notes |
|---|---|---|
| 1. checksum | `Get-FileHash` | compared with `-Sha256` when given |
| 2. node check | `GET nsversion`, `GET hanode`, `GET nsconfig` | already on the target build: stops, nothing to do. **Another release line** or an **older build**: stops (see [Release line and downgrade](#release-line-and-downgrade)). HA **primary**: stops (`-Force` to override). **Unsaved config** (`configchanged`): stops before the upload (`-SaveConfig` saves it before the backup) |
| 3. build onto the node | `-BuildFile`: `scp` to `/var/nsinstall/<file>`, size checked with `GET systemfile?args=filelocation:/var/nsinstall` (listing); `-BuildUrl`: the NetScaler downloads it | NITRO itself cannot upload a 1+ GB build (`systemfile` takes base64 inside JSON). A `GET systemfile` with a file name returns the content and fails with "File too large" for a build, so the script reads the folder listing |
| 3b. old builds (`-RemoveOldBuilds`) | `GET systemfile` listings of `/var/nsinstall` and its `<release>-<build>` folders, `DELETE systemfile/<name>?args=filelocation:<folder>` | deletes `build-*.tgz` other than the target and the files in old build folders; the target, its folder and other files stay, empty folders stay. See [Disk space on /var](#disk-space-on-var) |
| 4. backup | `systembackup ?action=create` (basic) | `-NoBackup` to skip |
| 5. pre-check | `POST install` with `precheck: true`, then the result file `/var/tmp/install_pre_check.<job>.json` | 14 checks: disk space, saved + synced config, licenses, certKey digests, platform, ... ~30 s. NITRO answers 201 **even with warnings**, so the script reads the result file (newest by time: job ids start over after a reboot) and stops on any warning or failure; `-PreCheckOnly` stops here |
| 6. install | `POST install` with `Async: true` -> job id; `GET nsjob/<id>` until `Success` | ~90 s on a VPX; ends with errorcode 5221 "...will not take effect until the system is rebooted" |
| 7. reboot | `POST reboot` `{ warm: false }` | `-NoReboot` to reboot later yourself |
| 8. verify | login again until NITRO answers on the new build | prints the HA state. With `-PinnedPublicKey`: a node that comes back with **another** management key stops the wait with that key in the message (see [HA pair](#ha-pair)) |

`-WhatIf` runs steps 1-2 only (it reports unsaved config without stopping; with `-RemoveOldBuilds` it lists the old
builds it would delete).

### Release line and downgrade

The script installs only newer builds of the release line the node already runs (14.1 -> 14.1). NetScaler Console's
image library lists every release next to each other, so a 15.1 build is easily picked by mistake when a 14.1 node is
meant. Before anything is uploaded the script compares the running release and build with the build file name:

| Target | Default | Override |
|---|---|---|
| newer build, same release (14.1-73.58 -> 14.1-73.66) | installed | - |
| other release line (14.1 -> 15.1) | stops, nothing changed | `-AllowReleaseChange` (prints `[WARN]`) |
| older build, same release (14.1-73.66 -> 14.1-73.58) | stops, nothing changed | `-AllowDowngrade` (prints `[WARN]`) |
| lower release (14.1 -> 13.1) | stops, nothing changed | `-AllowReleaseChange -AllowDowngrade` |

`-WhatIf` stops with the same message. A release change needs its own planning (release notes, feature changes,
the HA peer on the same release); the switches only remove the safety stop.

### Disk space on /var

The pre-check fails with `Disk Space Availability Check: Insufficient disk space available on /var` when earlier
builds still sit in `/var/nsinstall` (an upgrade leaves its build, often in a `<release>-<build>` folder). The JSON
result names no threshold. Seen on a lab VPX with 6.7 GB free on a 14 GB `/var` and two builds of 1.2 GB each in
`/var/nsinstall`.

`-RemoveOldBuilds` deletes the old ones through NITRO before the backup and the pre-check. Check the list first:

```powershell
./scripts/Update-NsFirmware.ps1 -NsIp https://192.0.2.11 -BuildFile ~/Downloads/build-14.1-73.66_nc_64.tgz -RemoveOldBuilds -WhatIf
```

A rollback does not need the old build file: the installer keeps the old kernel on `/flash` (see below). Other
large folders (`/var/nslog`, the firmware blobs in `/var/tmp`) are not touched.

### Unsaved configuration

`show ns config` can say `Config Changed since Last Saved Config: TRUE` while `diff ns config` is empty (a change
that the diff does not show, or one undone by hand). The pre-check only **warns** (`config_unsaved`), but the
installer in API mode then aborts after extracting the build: `Detected configuration changes after the last save.
Error: Installation failed.` (job `Failed`, errorcode 1490, details in `/var/tmp/install`). The script therefore
checks `nsconfig.configchanged` first. Three ways on:

| | What it does | Use when |
|---|---|---|
| `save ns config`, run again | you review `diff ns config` and save | the default |
| `-SaveConfig` | the script saves before the backup | the running config is the one you want to keep |
| `-IgnoreUnsavedConfig` | sends NITRO `ignoreUnsavedConfig: true` with the pre-check and the install (the override the pre-check names for `config_unsaved`); the warning shows as `[IGNORED]` | the "unsaved" flag is a known false alarm (`diff ns config` empty). Unsaved changes are **lost** at the reboot: the node boots from the saved `ns.conf` |

`-SaveConfig` and `-IgnoreUnsavedConfig` exclude each other.

### Certificate digest check

From 14.1 the configuration stores a digest with every certKey (`add ssl certKey ... -CertKeyDigest <md5>`: MD5 over
the certificate file plus the key file). The installer of the target build recomputes it from the files on the node.
A different digest or a missing file gives the pre-check warning `certificate_digest_verification` ("SSL Certificate
File Integrity Check: Certificate digest verification failed"). The pre-check only **warns**; the installer in API
mode then aborts unless it is told to go on. The script stops at the warning.

Which certKey it is (read-only; run on the node, the build is already in `/var/nsinstall` after the pre-check):

```
shell "cd /var/tmp && tar -xzf /var/nsinstall/build-<release>-<build>_nc_64.tgz certificate_check.py && /var/python/bin/python certificate_check.py /nsconfig/ns.conf; cat certkey_digestcheck_details.txt"
```

The list shows each certKey with its files, the digest from the config and the MD5 of the files (`MATCH` /
`MISMATCH`, no key material).

| Result | What to do |
|---|---|
| a certKey you deployed: `MISMATCH` or file missing | the files on this node are not the ones the certKey was added with. On an HA secondary: `sync ha files ssl` on the primary, then run again. Otherwise upload the right files / `update ssl certKey` |
| only `ns-server-certificate`, on an HA **secondary** | `-IgnoreCertCheckErrors` (below) |

`-IgnoreCertCheckErrors` sends NITRO `ignorecertcheckerrors: true` with the pre-check and the install (CLI: `install
<url> -ignorecertcheckerrors`). The warning shows as `[IGNORED]`; any other warning still stops the run.

Seen on a 14.1-73.58 HA pair upgraded to 14.1-73.66: the secondary warned for `ns-server-certificate` only, the
primary passed 14/14. After the upgrade reboot the secondary presented the **primary's** management certificate - see
[HA pair](#ha-pair).

### Old kernel: kept by default

Without `y`, NITRO starts the installer in API mode, which answers **No** to *"Do you wish to delete old rsa keys,
signatures and kernel images?"* and does not reboot. The old kernel stays on `/flash`: the boot loader can still
start it (rollback without reinstalling).

`-DeleteOldKernels` sends `y: true`. NITRO turns that into `-answerYesToAll`: the installer deletes the old kernels,
signatures and RSA keys and reboots by itself. Use it only when `/flash` is short of space.

Do **not** run `install <url> -y` over SSH instead: lower-case `-y` only answers the reboot question, the
installer then waits for the "delete old images" answer on stdin.

## HA pair

```powershell
./scripts/Update-NsFirmware.ps1 -NsIp https://<secondary NSIP> -BuildFile <build> ...
```
```
force ha failover -force          # CLI on the primary
```
```powershell
./scripts/Update-NsFirmware.ps1 -NsIp https://<old primary NSIP> -BuildFile <build> ...
```

- While the nodes run different builds, `show ha node` shows `Sync State` / `Propagation` = `AUTO DISABLED`. After
  the second node is up, sync runs once (`IN PROGRESS`) and returns to `SUCCESS` within a few minutes.
- `force ha failover` warns "HA version mismatch" between the two upgrades. That is expected when the config of both
  nodes is saved.
- The old primary may report unsaved config right after the failover although nothing changed; `save ns config`
  on it (or `-SaveConfig`) and run the script again.
- Fail back afterwards only if something depends on which node is primary.
- **Management certificate of the secondary.** Seen on 14.1-73.58 / 73.66: a secondary that had not rebooted since
  the HA join still presented its own `ns-server` certificate; after its first reboot (this upgrade) it presented
  the primary's (the HA file sync covers `/nsconfig/ssl`, a node loads the files at boot). Two effects:
  the pre-check can warn `certificate_digest_verification` for `ns-server-certificate`
  ([Certificate digest check](#certificate-digest-check)), and a `-PinnedPublicKey` for the secondary's old key no
  longer matches after the reboot. The script then stops the wait and prints the key the node presents. If it is the
  primary's pin, run the script again with that pin: it reports `already on <build> - nothing to do`. From then on
  one pin fits both nodes.
- A LAS license (Fixed Bandwidth, offline activation) stays `ACTIVE` through the upgrade
  (`Invoke-NsLasLicense.ps1` before the failover: check the upgraded secondary first).

## Is a newer build available? (NetScaler Console service)

`Get-NsConsoleFirmware.ps1` answers that for every NetScaler managed by NetScaler Console service (Citrix Cloud).
It only reads: login, the instance list, the image library, logout. It does not download a build and does not start
an upgrade.

```powershell
$cred = Get-Credential        # user name = service principal ID, password = secret
./scripts/Get-NsConsoleFirmware.ps1 -ConsoleUrl https://<pop>.adm.cloud.com -Credential $cred
```
```
Name Ip         Ha        State Current    Latest     Status   Image                      EndOfLife
---- --         --        ----- -------    ------     ------   -----                      ---------
ns01 192.0.2.11 Secondary Up    14.1-73.58 14.1-73.66 [UPDATE] build-14.1-73.66_nc_64.tgz 2030-08-08
ns02 192.0.2.12 Primary   Up    14.1-73.58 14.1-73.66 [UPDATE] build-14.1-73.66_nc_64.tgz 2030-08-08
ns03 192.0.2.21 Primary   Up    14.1-73.66 14.1-73.66 [OK]                                2030-08-08
3 instance(s): 1 on the newest standard build, 2 with an update available, 0 unknown
```

- **Service principal:** Citrix Cloud > Identity and Access Management > API Access > Service principals, custom
  access, NetScaler Console `ReadOnly`. `<pop>.adm.cloud.com` is the host in the browser's address bar when the
  Console is open.
- **Same release, same flavor:** an instance on 14.1 is compared with the newest 14.1 build, never with another
  release. `-Flavor Fips` or `-Flavor Linux` compares with those images instead of the standard `_nc_64` builds.
- **`[UNKNOWN]`:** the instance's version is not readable (for example it is down) or the library has no build for
  its release.
- **`-Instance`** takes host names or NSIPs with wildcards; **`-PassThru`** returns objects
  (`... -PassThru | Where-Object UpdateAvailable`).
- The `Image` column is the name a Console upgrade job takes as its image. The build itself is fetched by Console
  during the job; there is no file to download for `Update-NsFirmware.ps1` from this source.
- The image library request is the one the Console GUI sends. It is not in the published NITRO reference and can
  change; the script then stops with a message that says so.

## Requirements

- 7 GB free in `/var`, 200 MB in `/flash` (the pre-check verifies it). Delete old builds from `/var/nsinstall`.
- `scp.exe` (OpenSSH client, part of Windows 10/11 and every Linux) and SSH (port 22) to the NSIP for `-BuildFile`.
  The first connection asks to confirm the host key.
- Upload time: ~90 s for a 1.2 GB build on a licensed VPX. An unlicensed VPX (Express / Freemium, 20 Mbit/s) is
  capped for all traffic, the NSIP included: ~2.4 MB/s, ~9 min. `-BuildUrl` does not help there (same cap).
- Saved and synced configuration (`save ns config` on the primary).
- A VM snapshot or system backup you can go back to.
