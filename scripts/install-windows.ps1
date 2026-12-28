<#
.SYNOPSIS
    Tillandsias Windows curl installer.

.DESCRIPTION
    Downloads the latest Tillandsias Windows release from GitHub, verifies the
    SHA-256 checksum, installs to %LOCALAPPDATA%\Programs\Tillandsias\ (no admin
    required), creates a Start Menu shortcut, and launches the tray to provision
    WSL2 (equivalent to `tillandsias --init` on Linux/macOS).

    Usage (paste in PowerShell or Windows Terminal):
        irm https://github.com/8007342/tillandsias/releases/latest/download/install-windows.ps1 | iex

    Or with a pinned version:
        $env:TILLANDSIAS_VERSION="v0.3.260622.4"
        irm https://github.com/8007342/tillandsias/releases/latest/download/install-windows.ps1 | iex

.PARAMETER NoLaunch
    Install but do not launch the tray after installing. The tray's WSL2
    provisioning (equivalent to --init) will run on next launch.

.PARAMETER LoginItem
    Register Tillandsias as a Windows startup entry (auto-start at logon).

.PARAMETER Uninstall
    Remove the installed binary and shortcuts. Leaves WSL2 distro + cache.
    Pass -Purge for full cleanup.

.PARAMETER Purge
    -Uninstall PLUS wsl --unregister tillandsias + remove cache/log dirs.
    Full "as if never installed" cleanup.

.EXAMPLE
    irm https://github.com/8007342/tillandsias/releases/latest/download/install-windows.ps1 | iex
    irm https://.../install-windows.ps1 | iex  # (same URL, short form)

# @trace spec:windows-native-tray, spec:vm-provisioning-lifecycle, spec:host-state-lifecycle
#>
[CmdletBinding()]
param(
    [switch]$NoLaunch,
    [switch]$LoginItem,
    [switch]$Uninstall,
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'

$Repo       = '8007342/tillandsias'
$AppName    = 'Tillandsias'
$ExeName    = 'tillandsias-tray.exe'
# ORDER 1171-ccf2. The headless probe binary ships beside the tray and installs
# beside it. It is NOT added to PATH: that is a permanent change to state the
# platform does not own, made on every install, and the capability probe reaches
# it through the install directory instead (host-capability-probe.lua's
# _windows_install_candidate). Best-effort on install -- a release that predates
# 1171-ccf2 carries no such file and must still install its tray.
$HeadlessName  = 'tillandsias.exe'
$InstallDir = Join-Path $env:LOCALAPPDATA "Programs\$AppName"
$InstalledExe  = Join-Path $InstallDir $ExeName
$StartMenuDir  = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$ShortcutPath  = Join-Path $StartMenuDir "$AppName.lnk"
$StartupDir    = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$StartupLnk    = Join-Path $StartupDir "$AppName.lnk"

# -- Resolve the release channel FIRST (order 1369-sjbc) ----------------------
# Release channels (plan order 305 stable, 621-* unstable):
#   stable   (default) -> /releases/latest/download - newest PROMOTED release.
#   unstable           -> /releases/download/unstable - a rolling prerelease the
#                         release workflow re-points at EVERY daily build.
# `iex`-piped invocations cannot take parameters, so the channel is selected via
# the environment: $env:TILLANDSIAS_CHANNEL='unstable' before the pipe.
#
# ORDER 1369-sjbc. The DEFAULT is the channel of the release this copy was
# published in: the release job rewrites the next line in the copy it uploads
# to `unstable` (scripts/stage-unstable-installers.sh), because a script cannot
# see the URL it was fetched from. Before that, `irm .../unstable/...| iex`
# with no variable set silently installed STABLE and still ran the reset.
# Keep the line exactly as written; the rewrite refuses unless it matches once.
$DefaultChannel = 'stable'
if ($env:TILLANDSIAS_CHANNEL) {
    $Channel = $env:TILLANDSIAS_CHANNEL
    $ChannelSource = 'TILLANDSIAS_CHANNEL'
} else {
    $Channel = $DefaultChannel
    $ChannelSource = 'default of this installer copy'
}
switch ($Channel) {
    'stable'   { $ChannelBase = "https://github.com/$Repo/releases/latest/download" }
    'unstable' { $ChannelBase = "https://github.com/$Repo/releases/download/unstable" }
    default    { throw "Unknown TILLANDSIAS_CHANNEL '$Channel' (want stable or unstable)" }
}

# ORDER 1561-47a8. THE INSTALL LOG. Operator ruling 2026-10-08: "we do not need
# to print any power user messages during install, at all ... a pretty
# installer, rather than an informational/debugging installer." Diagnostic
# detail (channel, base URL, verification output, the WSL platform installer's
# own lines) goes HERE, and the screen gets plain end-user lines; a failure
# names this file. scripts/check-installer-end-user-output.sh holds the line.
$InstallLog = Join-Path $env:TEMP 'tillandsias-install.log'
function Log { param([string]$msg) try { Add-Content -Path $InstallLog -Value $msg -ErrorAction Stop } catch {} }

# ORDER 1369-sjbc. Resolved channel, its source and base URL, recorded before
# anything is downloaded and long before the reset, so a mismatch can still be
# stopped. It goes to the install log; it is printed only under
# TILLANDSIAS_INSTALL_RESOLVE_ONLY=1, the fixture seam, which stops here.
$ResolvedBase = if ($env:TILLANDSIAS_VERSION) { "https://github.com/$Repo/releases/download/v$($env:TILLANDSIAS_VERSION.TrimStart('v'))" } else { $ChannelBase }
$ResolvedLine = "resolved-channel: $Channel ($ChannelSource) base: $ResolvedBase"
Log $ResolvedLine
if ($env:TILLANDSIAS_INSTALL_RESOLVE_ONLY -eq '1') { Write-Host "  $ResolvedLine"; return }  # power-user-only: the resolve-only seam
# windows-260722-3: the tray (and thus its child processes, e.g. the WSL
# keepalive) must NEVER run with the INSTALL dir as CWD -- children that
# outlive a hard-killed tray hold the directory handle and block the next
# update's backup/replace (observed live: orphaned wsl.exe pinning the exe
# dir). Launch and shortcuts point at the data root instead.
$DataRootDir   = Join-Path $env:LOCALAPPDATA 'tillandsias'
New-Item -ItemType Directory -Force -Path $DataRootDir | Out-Null

function Say   { param([string]$msg) Write-Host "  $msg" }
function SayOk { param([string]$msg) Write-Host "  $msg" -ForegroundColor Green }
function SayWn { param([string]$msg) Write-Host "  $msg" -ForegroundColor Yellow }

# -- PENDING ACTIONS banner (order 1380-zmpi, design section 9.4) -------------
# Operator, 2026-09-26: "print some big text with what's pending, like a
# restart for windows hosts where WSL was just enabled." Steps below APPEND to
# $PendingActions as they discover something the user must still do; the
# banner is the script's LAST output, and it prints ONLY when something is
# pending (order 1639-8gfw). 1380-zmpi printed an empty box reading "nothing
# pending" so that silence and nothing-pending differed; the end-user ruling
# (2026-10-08) outranks that, and the line before the banner ("Tray started.
# ...") already tells the user the install finished. With no items this returns
# an empty list.
# Format-PendingBanner is pure (items in, lines out) so the fixture
# scripts/lua/test-installers-print-pending-banner.lua runs it through PowerShell;
# the marker lines around it are what that fixture cuts on.
$PendingActions = New-Object System.Collections.Generic.List[string]
# BEGIN-PENDING-BANNER
function Format-PendingBanner {
    param([string[]]$Items)
    if ($null -eq $Items -or $Items.Count -eq 0) { return ,@() }
    $rule = '=' * 64
    $out = @('', $rule, '  PENDING ACTIONS', $rule)
    foreach ($i in $Items) { $out += "  >> $i" }
    $out += $rule
    $out += ''
    return ,$out
}
# END-PENDING-BANNER
function Die   { param([string]$msg) Write-Host "  ERROR: $msg" -ForegroundColor Red; exit 1 }

function New-Shortcut {
    param([string]$LinkPath, [string]$Target, [string]$Arguments, [string]$WorkDir)
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($LinkPath)
    $sc.TargetPath       = $Target
    $sc.Arguments        = $Arguments
    $sc.WorkingDirectory = $WorkDir
    $sc.IconLocation     = "$Target,0"
    $sc.Description      = 'Tillandsias tray'
    $sc.Save()
}

# -- Uninstall / Purge --------------------------------------------------------
if ($Uninstall -or $Purge) {
    $DataRoot = Join-Path $env:LOCALAPPDATA 'tillandsias'
    $action = if ($Purge) { 'Purging' } else { 'Uninstalling' }
    Say "$action $AppName..."
    Get-Process -Name 'tillandsias-tray' -ErrorAction SilentlyContinue | Stop-Process -Force
    foreach ($p in @($ShortcutPath, $StartupLnk)) {
        if (Test-Path $p) { Remove-Item $p -Force; Log "  removed $p" }
    }
    if (Test-Path $InstallDir) { Remove-Item $InstallDir -Recurse -Force; Log "  removed $InstallDir" }
    # windows-260722-3: Installed-Software entry + every Tillandsias
    # tray-icon settings entry go with the app (uninstall AND purge -- a
    # removed app must vanish from Settings surfaces entirely).
    $UninstKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Tillandsias'
    if (Test-Path $UninstKey) { Remove-Item $UninstKey -Recurse -Force -ErrorAction SilentlyContinue; Log "  removed Installed-Software entry" }
    try {
        $nis = 'HKCU:\Control Panel\NotifyIconSettings'
        if (Test-Path $nis) {
            Get-ChildItem $nis | ForEach-Object {
                $p = (Get-ItemProperty -Path $_.PSPath -Name 'ExecutablePath' -ErrorAction SilentlyContinue).ExecutablePath
                if ($p -and ($p -like '*tillandsias-tray.exe')) {
                    Remove-Item -Path $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue
                    Log "  removed tray-icon settings entry: $p"
                }
            }
        }
    } catch {}
    # Empty leftover Start Menu folders (WSL distro registration creates
    # per-distro folders that `wsl --unregister` leaves behind).
    foreach ($d in @('tillandsias', 'tillandsias-build') | ForEach-Object { Join-Path $StartMenuDir $_ }) {
        if ((Test-Path $d) -and -not (Get-ChildItem $d -ErrorAction SilentlyContinue)) {
            Remove-Item $d -Force -ErrorAction SilentlyContinue; Log "  removed empty $d"
        }
    }
    if ($Purge) {
        $wsl = Get-Command wsl -ErrorAction SilentlyContinue
        if ($wsl) {
            $listed = (& cmd.exe /c "wsl --list --quiet 2>nul") | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ }
            if ($listed -contains 'tillandsias') {
                & cmd.exe /c "wsl --unregister tillandsias 2>nul" | Out-Null
                Log "  unregistered WSL distro 'tillandsias'"
            }
        }
        foreach ($d in @('cache', 'logs', 'wsl') | ForEach-Object { Join-Path $DataRoot $_ }) {
            if (Test-Path $d) { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; Log "  removed $d" }
        }
        # 803-49re: unregistering the distro destroys the guest Vault, which
        # makes the host's copy of THAT vault's identity worse than useless
        # -- the tray delivers it into the next guest unconditionally, the
        # stale share fails to authenticate, and GitHub login is permanently
        # broken. Purging the distro without these is not a purge.
        #
        # The clearing itself moved to scripts/clear-vault-host-credentials.ps1
        # because it was here and ONLY here, while there are two purge paths --
        # see that file for what the second one was still doing on 2026-09-02.
        . (Join-Path $PSScriptRoot 'clear-vault-host-credentials.ps1')
        Clear-TillandsiasVaultHostCredentials -Say { param($m) Say $m }
        # Event Log source registration (HKLM) -- removable only from an
        # elevated shell; best-effort, silent skip otherwise. Already-logged
        # events stay in the Application log by design (they are the record).
        try {
            Remove-EventLog -Source 'Tillandsias' -ErrorAction Stop
            Log "  removed Event Log source 'Tillandsias'"
        } catch {}
        SayOk "Purged."
    } else {
        SayOk "Uninstalled."
    }
    return
}

# -- Platform gates -----------------------------------------------------------
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Die "PowerShell 5+ is required. Please update via Windows Update."
}
if (-not [System.Environment]::Is64BitOperatingSystem) {
    Die "Tillandsias requires a 64-bit Windows installation. Please install it on a 64-bit PC."
}

# -- WSL platform preflight (order 324; mirrors the order-323 tray classifier) -
# A brand-new host can be in states where the tray's first VM create can NEVER
# succeed (recipes: plan/issues/wsl2-reboot-pending-first-install-ux-2026-07-13.md):
#   absent                  wsl.exe missing or Windows ships only the stub (S1)
#   reboot-pending          VirtualMachinePlatform enabled, DISM 3010 (S2)
#   virtualization-disabled VT-x/AMD-V off in firmware (S3)
# The installer owns the restart instruction: on S2/S3 it prints the exact next
# step and does NOT auto-launch the tray, so the first impression is never a
# dead VM create. Classification parity with
# tillandsias-vm-layer wsl.rs classify_wsl_platform (order 323).
function Get-WslPlatformState {
    if (-not (Get-Command wsl -ErrorAction SilentlyContinue)) { return 'absent' }
    # cmd /c relays stderr into stdout so PS 5.1 never wraps native stderr in
    # ErrorRecords under $ErrorActionPreference='Stop'; NUL-strip tolerates
    # the UTF-16 pipe output wsl.exe emits.
    $statusOut = ''
    try { $statusOut = ((& cmd /c "wsl --status 2>&1") | Out-String) -replace "`0", '' } catch {}
    if ($LASTEXITCODE -eq 0) { return 'ok' }   # S4 healthy
    # S1: locale-stable install-URL marker, not English prose.
    if ($statusOut -match 'aka\.ms/wslinstall') { return 'absent' }
    # S3: only when BOTH firmware signals agree (half-known is not confident).
    try {
        $cs  = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if (($cs.HypervisorPresent -eq $false) -and ($cpu.VirtualizationFirmwareEnabled -eq $false)) {
            return 'virtualization-disabled'
        }
    } catch {}
    # S2: WSL app present but unhealthy + a pending servicing reboot.
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        return 'reboot-pending'
    }
    'ok'   # unclassified: the tray's own preflight (order 323) owns it
}

$WslState = Get-WslPlatformState
$NoLaunchReason = ''
switch ($WslState) {
    'absent' {
        # windows-260722-1: don't just instruct -- RUN the idempotent install
        # right here (operator directive 2026-07-22: "make sure our curl
        # install ends with the idempotent wsl --install"). wsl.exe raises
        # its own UAC prompt when elevation is needed; declining or failing
        # degrades to the old warn-only behavior. Afterward re-classify: a
        # healthy platform allows auto-launch; anything else suppresses it
        # (the old arm auto-launched into a provisioning attempt that could
        # never succeed -- the field "crash loop" report of 2026-07-22).
        SayWn "WSL is not installed. Running the one-time platform install now"
        SayWn "(idempotent; you may see a Windows approval prompt)..."
        try {
            & cmd.exe /c "wsl --install --no-distribution 2>&1" | ForEach-Object { Log ($_ -replace "`0", '') }
        } catch {
            Log "wsl --install did not complete ($_)."
        }
        $WslState = Get-WslPlatformState
        switch ($WslState) {
            'ok' { SayOk "WSL platform ready." }
            'reboot-pending' {
                SayWn "WSL2 requires a restart to finish installing."
                SayWn "NEXT: 1) restart Windows   2) launch Tillandsias from the Start Menu."
                $NoLaunchReason = 'restart Windows first, then launch Tillandsias from the Start Menu'
            }
            default {
                SayWn "Windows could not finish setting up WSL automatically."
                SayWn "Restart Windows, then run this installer again. Details: $InstallLog"
                $NoLaunchReason = 'restart Windows, then run the installer again'
            }
        }
    }
    'reboot-pending' {
        SayWn "WSL2 requires a restart to finish installing."
        SayWn "NEXT: 1) restart Windows   2) launch Tillandsias from the Start Menu."
        $NoLaunchReason = 'restart Windows first, then launch Tillandsias from the Start Menu'
    }
    'virtualization-disabled' {
        SayWn "Hardware virtualization is disabled on this machine."
        SayWn "NEXT: enable VT-x/AMD-V in BIOS/UEFI, then launch Tillandsias."
        $NoLaunchReason = 'enable virtualization in BIOS/UEFI first, then launch Tillandsias'
    }
}
if ($NoLaunchReason -and -not $NoLaunch) {
    $NoLaunch = $true
    SayWn "Auto-launch disabled for this install ($WslState): the tray's first VM create cannot succeed yet."
}

# -- WSL2 guest shape report (order 1339-r9xv) -------------------------------
# THE PLATFORM PREFLIGHT ABOVE ANSWERS "CAN WSL RUN AT ALL". This answers a
# different question it never asked: WHAT SHAPE OF GUEST will .wslconfig give
# the user, and is that shape one that can build.
#
# MEASURED, not theorised (yolanda-windows 2026-09-21). On a 16-logical-CPU
# host with 15.16 GiB, WSL defaults produced a guest holding ALL 16 vCPUs
# inside a 4.8 GiB balloon -- roughly 320 MB per vCPU -- and FOUR consecutive
# builds were killed for host memory. The same gates on a FOUR-core machine
# with `processors=4` (100% of that host) and `autoMemoryReclaim=gradual` were
# never killed once. The more capable machine was the unreliable one, and the
# difference was entirely configuration.
#
# THE SHAPE ADVICE (memory, processors) IS REPORTED, NEVER WRITTEN: those keys
# are the user's choice and go to the install log. THE SWAP AND RECLAIM KEYS
# ARE HARD REQUIREMENTS AND ARE ALWAYS ENSURED (order 1560-uam3). Operator,
# 2026-10-12: "HyperV and SWAP should not be prompts, our install should add
# them forcibly as they're hard requirements."
#
# SWAP KEYS (1339-r9xv, design plan/issues/forge-memory-swap-architecture-
# design-2026-09-26.md section 4.2). WSL's default swap is 25% of the guest's
# memory: 2 GB at memory=8GB, below a single forge's spill allowance, so a
# forge that should spill to swap is reaped instead. Target: [wsl2] swap=8GB
# and a swapFile under %LocalAppData%\tillandsias (a path we own; %Temp% is
# purged by cleanup tools); [experimental] sparseVhd=true and
# autoMemoryReclaim=gradual. An ABSENT key is added under a "# tillandsias:"
# comment. A PRESENT key that breaks a hard requirement is replaced in place,
# under a "# tillandsias: replaced" comment naming the old value: swap below the
# 8 GB floor (swap=0 turns swap off), sparseVhd other than true,
# autoMemoryReclaim other than gradual. A present swap at or above the floor
# and a present swapFile are kept. memory and processors are never touched.
#
# .wslconfig IS GLOBAL. WSL2 runs ONE utility VM for every distro, so "our VM"
# is that shared VM; swap and memory reclaim have no per-distro equivalent
# (/etc/wsl.conf carries neither). The tray re-ensures the same keys at startup
# (crates/tillandsias-windows-tray/src/wslconfig_ensure.rs); keep the two rule
# sets identical.
#
# Get-WslConfigMerge is PURE (lines in, lines out, no I/O) and
# Invoke-WslConfigEnsure does the one write (backup first), so the fixture
# scripts/lua/test-installer-merges-wslconfig-swap-keys.lua runs the real functions
# through PowerShell against scratch files rather than reading their source.
# The two marker lines around them are what that fixture cuts on; keep them.
# BEGIN-WSLCONFIG-MERGE
# SWAP SIZE SCALES WITH FREE DISK (operator, 2026-09-26: "start at 8GB, but if
# the host has generous amounts of diskspace ... 16 or 24gb. Disk is the
# cheapest resource."). PROVISIONAL thresholds, pending the design agent's on
# 1339-r9xv: 24 GB at >= 200 GB free, 16 GB at >= 100 GB free, else 8 GB; a
# tier is taken only if it still leaves SwapReserveGB free. 8 GB is the floor
# and is never refused, but a host that cannot keep the reserve is warned.
# WSL creates the file sparse at VM boot and deletes it at `wsl --shutdown`
# (measured on yolanda-windows 2026-09-26), so the size is a ceiling on disk
# use under pressure, not an allocation.
$SwapReserveGB = 20
function Get-WslSwapSizeGB {
    param([double]$FreeGB)
    foreach ($tier in @(@{ Size = 24; Min = 200 }, @{ Size = 16; Min = 100 })) {
        if ($FreeGB -ge $tier.Min -and ($FreeGB - $tier.Size) -ge $SwapReserveGB) {
            return [pscustomobject]@{ SizeGB = $tier.Size; Warn = $false }
        }
    }
    return [pscustomobject]@{ SizeGB = 8; Warn = (($FreeGB - 8) -lt $SwapReserveGB) }
}
# A .wslconfig size ("8GB", "4096MB", "1TB", a bare byte count) in GB; $null
# when it does not parse. WSL reads the suffix case-insensitively.
function ConvertTo-WslSizeGB {
    param([string]$Value)
    $v = "$Value".Trim()
    if ($v -match '^(\d+(?:\.\d+)?)\s*([KMGT]?)B?$') {
        $n = [double]$Matches[1]
        switch ($Matches[2].ToUpperInvariant()) {
            'T' { return $n * 1024 }
            'G' { return $n }
            'M' { return $n / 1024 }
            'K' { return $n / 1048576 }
            default { return $n / 1073741824 }
        }
    }
    return $null
}
function Get-WslConfigMerge {
    param([string[]]$Lines, [string]$SwapFile, [int]$SwapSizeGB = 8)
    if ($null -eq $Lines) { $Lines = @() }
    # .wslconfig does not expand environment variables and wants doubled
    # backslashes in a Windows path.
    $want = [ordered]@{
        'wsl2'         = [ordered]@{ 'swap' = "${SwapSizeGB}GB"; 'swapFile' = ($SwapFile -replace '\\', '\\') }
        'experimental' = [ordered]@{ 'sparseVhd' = 'true'; 'autoMemoryReclaim' = 'gradual' }
    }
    # Does a present value meet the hard requirement? $true keeps it.
    $meets = {
        param([string]$key, [string]$value)
        switch ($key) {
            'swap'              { $gb = ConvertTo-WslSizeGB $value; return ($null -ne $gb -and $gb -ge 8) }
            'swapFile'          { return ($value.Trim() -ne '') }
            'sparseVhd'         { return ($value.Trim() -ieq 'true') }
            'autoMemoryReclaim' { return ($value.Trim() -ieq 'gradual') }
        }
        return $true
    }
    # Pass 1: where each section ends, and where each wanted key sits.
    $section = ''
    $present = @{}      # "sec/key" -> list of line indexes
    $lastLine = @{}
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $t = $Lines[$i].Trim()
        if ($t -match '^\[([^\]]+)\]$') { $section = $Matches[1].Trim().ToLowerInvariant(); $lastLine[$section] = $i; continue }
        if ($t -eq '' -or $t.StartsWith('#') -or $t.StartsWith(';')) { continue }
        if ($t -match '^([^=\s]+)\s*=\s*(.*)$') {
            $pk = "$section/$($Matches[1].ToLowerInvariant())"
            if (-not $present.ContainsKey($pk)) { $present[$pk] = @() }
            $present[$pk] += $i
            $lastLine[$section] = $i
        }
    }
    $added = @()
    $replaced = @()
    $kept = @()
    $replaceAt = @{}    # line index -> replacement lines
    $insertAfter = @{}  # line index -> lines to insert after it
    $appendAtEnd = @()
    foreach ($sec in $want.Keys) {
        $block = @()
        foreach ($k in $want[$sec].Keys) {
            $v = $want[$sec][$k]
            $pk = "$sec/$($k.ToLowerInvariant())"
            if ($present.ContainsKey($pk)) {
                foreach ($idx in $present[$pk]) {
                    $old = ($Lines[$idx].Trim() -replace '^[^=]*=\s*', '')
                    if (& $meets $k $old) {
                        if ($old -ne $v) { $kept += "[$sec] $k=$old" }
                    } else {
                        $replaceAt[$idx] = @("# tillandsias: replaced $k=$old (hard requirement, order 1560-uam3)", "$k=$v")
                        $replaced += "[$sec] $k=$old -> $v"
                    }
                }
                continue
            }
            $block += "# tillandsias: added by the Tillandsias installer (order 1339-r9xv)"
            $block += "$k=$v"
            $added += "[$sec] $k=$v"
        }
        if ($block.Count -eq 0) { continue }
        if ($lastLine.ContainsKey($sec)) {
            $insertAfter[$lastLine[$sec]] = @($insertAfter[$lastLine[$sec]]) + $block | Where-Object { $null -ne $_ }
        } else {
            if ($Lines.Count -gt 0 -or $appendAtEnd.Count -gt 0) { $appendAtEnd += '' }
            $appendAtEnd += "[$sec]"
            $appendAtEnd += $block
        }
    }
    $out = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($replaceAt.ContainsKey($i)) { foreach ($l in $replaceAt[$i]) { $out.Add($l) } } else { $out.Add($Lines[$i]) }
        if ($insertAfter.ContainsKey($i)) { foreach ($l in $insertAfter[$i]) { $out.Add($l) } }
    }
    foreach ($l in $appendAtEnd) { $out.Add($l) }
    # Differs is the old name for Kept; both are returned so a caller reading
    # either sees the present-and-kept values.
    return [pscustomobject]@{ Added = $added; Replaced = $replaced; Kept = $kept; Differs = $kept; Lines = $out.ToArray() }
}
# The ONE write of .wslconfig. Merges, and only when something changed writes
# the backup FIRST (.wslconfig.tillandsias-bak beside it), then the file as
# UTF-8 without a BOM (WSL's parser does not skip one). Returns the merge plus
# Changed and Backup; throws on an I/O failure so the caller can log it.
function Invoke-WslConfigEnsure {
    param([string]$Path, [string]$SwapFile, [int]$SwapSizeGB = 8)
    $lines = @()
    if (Test-Path -LiteralPath $Path) { $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop) }
    $m = Get-WslConfigMerge -Lines $lines -SwapFile $SwapFile -SwapSizeGB $SwapSizeGB
    $changed = ($m.Added.Count + $m.Replaced.Count) -gt 0
    $backup = ''
    if ($changed) {
        if (Test-Path -LiteralPath $Path) {
            $backup = "$Path.tillandsias-bak"
            Copy-Item -LiteralPath $Path -Destination $backup -Force -ErrorAction Stop
        }
        [System.IO.File]::WriteAllLines($Path, [string[]]$m.Lines, (New-Object System.Text.UTF8Encoding($false)))
    }
    return [pscustomobject]@{ Added = $m.Added; Replaced = $m.Replaced; Kept = $m.Kept; Changed = $changed; Backup = $backup; Lines = $m.Lines }
}
# Hyper-V access, decided for the user (order 1560-uam3). $Test answers "does
# this account hold an ENABLED Administrators or Hyper-V Administrators
# membership" (IsInRole); $Add performs the elevated group-add (Windows' own
# UAC dialog is the only thing the user sees). Both are parameters so the
# fixture can run the real decision without touching group membership.
# Outcome: already | active | sign-out (added, but this logon token predates
# it) | failed (the add threw: UAC declined, or no interactive desktop).
function Invoke-HyperVAccessEnsure {
    param([scriptblock]$Test, [scriptblock]$Add)
    if (& $Test) { return [pscustomobject]@{ Outcome = 'already'; SignOut = $false; Error = '' } }
    try { & $Add } catch { return [pscustomobject]@{ Outcome = 'failed'; SignOut = $false; Error = "$_" } }
    if (& $Test) { return [pscustomobject]@{ Outcome = 'active'; SignOut = $false; Error = '' } }
    return [pscustomobject]@{ Outcome = 'sign-out'; SignOut = $true; Error = '' }
}
# When may a changed .wslconfig be applied by restarting the shared WSL VM?
# none-running: nothing to restart, the next VM boot reads it. restart: ours is
# the ONLY running distro, so `wsl --shutdown` stops nothing of the user's.
# deferred: another distro is running; never stop it, the keys apply at the
# next WSL restart. $Running is the `wsl --list --running --quiet` names.
function Get-WslRestartDecision {
    param([string[]]$Running, [string]$Ours = 'tillandsias')
    $names = @($Running | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($names.Count -eq 0) { return 'none-running' }
    if (@($names | Where-Object { $_ -ine $Ours }).Count -eq 0) { return 'restart' }
    return 'deferred'
}
# END-WSLCONFIG-MERGE
$WslCfgPath = Join-Path $env:USERPROFILE '.wslconfig'
$HostLogicalCpus = 0
$HostMemGiB = 0
try {
    $HostLogicalCpus = [int](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).NumberOfLogicalProcessors
    $HostMemGiB = [math]::Round((Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).TotalVisibleMemorySize / 1MB, 2)
} catch {}

# ORDER 1561-47a8: this guest-shape advice is power-user detail, so it goes to
# the install log, not the screen (operator ruling 2026-10-08).
if ($HostLogicalCpus -le 0) {
    # COULD-NOT-MEASURE IS NOT A VERDICT. Say so rather than reporting a shape
    # derived from a host reading we do not have.
    Log "  wsl-shape: could not read this host's CPU/memory; no guest-shape advice given."
} else {
    $CfgProcessors = ''
    $CfgMemory = ''
    $CfgReclaim = ''
    if (Test-Path $WslCfgPath) {
        foreach ($line in (Get-Content $WslCfgPath -ErrorAction SilentlyContinue)) {
            $t = $line.Trim()
            if ($t -match '^processors\s*=\s*(\S+)')       { $CfgProcessors = $Matches[1] }
            elseif ($t -match '^memory\s*=\s*(\S+)')        { $CfgMemory = $Matches[1] }
            elseif ($t -match '^autoMemoryReclaim\s*=\s*(\S+)') { $CfgReclaim = $Matches[1] }
        }
    }
    # WSL defaults when a key is absent: all logical CPUs, and (modern WSL2)
    # 50% of host RAM. State the DERIVED shape, not the file's contents --
    # the user cannot compute this and it is the whole point of the report.
    $EffCpus = if ($CfgProcessors -match '^\d+$') { [int]$CfgProcessors } else { $HostLogicalCpus }
    $EffMemGiB = 0.0
    if ($CfgMemory -match '^(\d+(?:\.\d+)?)\s*GB$') { $EffMemGiB = [double]$Matches[1] }
    elseif ($CfgMemory -match '^(\d+)\s*MB$')         { $EffMemGiB = [math]::Round([double]$Matches[1] / 1024, 2) }
    else { $EffMemGiB = [math]::Round($HostMemGiB / 2, 2) }

    Log "  wsl-shape: guest will take $EffCpus vCPU(s) of $HostLogicalCpus and about $EffMemGiB GiB of $HostMemGiB GiB."
    if (-not (Test-Path $WslCfgPath)) { Log "  wsl-shape: no .wslconfig found; these are WSL defaults." }

    # THE KNOWN-BAD RATIO, NAMED WITH ITS NUMBERS. A generality here would be
    # useless: the user needs to see their own figures next to the measured
    # failure to know whether it applies to them.
    $MbPerCpu = 0
    if ($EffCpus -gt 0) { $MbPerCpu = [int](($EffMemGiB * 1024) / $EffCpus) }
    # PROVISIONAL THRESHOLD, bracketed by two measurements on one host rather
    # than derived: ~320 MB/vCPU killed four consecutive builds, and 512 MB/vCPU
    # (memory=8GB, processors=16, autoMemoryReclaim=gradual) completed a
    # 6704-second gate with no reap (yolanda-windows, 2026-09-21). The first
    # shipped value, 700, flagged that known-good 512 as dangerous. The
    # boundary between 320 and 512 is not measured.
    $RatioBad = ($EffCpus -ge 8 -and $MbPerCpu -gt 0 -and $MbPerCpu -lt 450)
    $ReclaimOff = ($CfgReclaim -eq '')
    # Never recommend the configuration already in force (v56.9.22.1 did: a
    # warning whose advice is a no-op teaches the reader to ignore the next one).
    $AlreadyRecommended = ($CfgMemory -ieq '8GB' -and $CfgProcessors -eq "$HostLogicalCpus" -and -not $ReclaimOff)

    if (($RatioBad -or $ReclaimOff) -and -not $AlreadyRecommended) {
        Log ""
        Log "  Your WSL2 guest is shaped in a way that has killed builds on a host like this."
        if ($RatioBad) {
            Log "    $EffCpus vCPUs sharing $EffMemGiB GiB is about $MbPerCpu MB per vCPU."
            Log "    Measured: ~320 MB per vCPU killed four consecutive builds on a 16-core host."
        }
        if ($ReclaimOff) {
            Log "    autoMemoryReclaim is not set, so the guest never returns memory to Windows."
        }
        Log "  Recommended .wslconfig for this host (processors = ALL of them, not a copied number):"
        Log ""
        Log "    [wsl2]"
        Log "    memory=8GB"
        Log "    processors=$HostLogicalCpus"
        Log ""
        Log "    [experimental]"
        Log "    autoMemoryReclaim=gradual"
        Log ""
        Log "  autoMemoryReclaim lives under [experimental]; appending it to [wsl2] does nothing."
        Log "  Edit $WslCfgPath yourself, then run: wsl --shutdown"
        Log "  This installer sets only the swap and memory-reclaim keys there; memory and processors stay yours."
        Log ""
    }
}

# -- WSL2 swap and memory-reclaim keys: always ensured (orders 1339-r9xv, 1560-uam3)
# No prompt: these are hard requirements (operator, 2026-10-12). Every detail
# goes to the install log; the screen gets one plain line at most.
$SwapFileTarget = Join-Path $env:LOCALAPPDATA 'tillandsias\wsl-swap.vhdx'
$SwapFreeGB = -1
try { $SwapFreeGB = [math]::Round((Get-Item $env:LOCALAPPDATA -ErrorAction Stop).PSDrive.Free / 1GB, 1) } catch {}
if ($SwapFreeGB -lt 0) {
    # Could not measure the volume: take the floor rather than guess upward.
    $SwapSize = [pscustomobject]@{ SizeGB = 8; Warn = $false }
    Log "  wsl-swap: could not read free space for $SwapFileTarget; sizing swap at the 8 GB floor."
} else {
    $SwapSize = Get-WslSwapSizeGB -FreeGB $SwapFreeGB
    Log "  wsl-swap: $SwapFreeGB GB free on the swap volume -> swap=$($SwapSize.SizeGB)GB (8 GB floor; 16 at 100+ GB free, 24 at 200+)."
    if ($SwapSize.Warn) { SayWn "Disk space is low. Free some space so Tillandsias has room to work." }
}
try {
    New-Item -ItemType Directory -Force -Path (Split-Path $SwapFileTarget -Parent) | Out-Null
    $WslEnsure = Invoke-WslConfigEnsure -Path $WslCfgPath -SwapFile $SwapFileTarget -SwapSizeGB $SwapSize.SizeGB
    foreach ($a in $WslEnsure.Added)    { Log "  wsl-swap: added $a" }
    foreach ($r in $WslEnsure.Replaced) { Log "  wsl-swap: replaced $r (hard requirement)" }
    foreach ($k in $WslEnsure.Kept)     { Log "  wsl-swap: present and kept: $k" }
    if (-not $WslEnsure.Changed) {
        Log "  wsl-swap: $WslCfgPath already meets the swap and memory-reclaim requirements."
    } else {
        if ($WslEnsure.Backup) { Log "  wsl-swap: backup written first: $($WslEnsure.Backup)" }
        # .wslconfig is read when the shared WSL VM boots. Restart it only when
        # that stops nothing but our own distro.
        $prevUtf8 = $env:WSL_UTF8
        $env:WSL_UTF8 = '1'
        $running = @(& cmd.exe /c "wsl.exe --list --running --quiet 2>nul" | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ })
        $env:WSL_UTF8 = $prevUtf8
        switch (Get-WslRestartDecision -Running $running) {
            'restart'  { & cmd.exe /c "wsl.exe --shutdown 2>nul"; Log "  wsl-swap: only the tillandsias distro was running; restarted WSL so the keys apply now." }
            'deferred' { Log "  wsl-swap: other WSL distros are running ($($running -join ', ')); the keys apply at the next WSL restart." }
            default    { Log "  wsl-swap: no WSL distro running; the keys apply when WSL next starts." }
        }
        SayOk "WSL memory settings are ready."
    }
} catch {
    Log "  wsl-swap: could not update ${WslCfgPath}: $($_.Exception.Message). Nothing else was changed."
    SayWn "Tillandsias could not update its WSL memory settings. It will try again when it starts. Details: $InstallLog"
}

# -- Hyper-V Administrators membership (order 312) ---------------------------
# The tray's hvsocket VM lookup (hcsdiag) requires an ENABLED membership in
# Administrators or 'Hyper-V Administrators' (BUILTIN SID S-1-5-32-578) --
# standard-user installs can otherwise never connect to the VM (masked for
# months by elevated dev shells). The block below always runs the elevated
# group-add when access is missing (1560-uam3).
# SIDs, not names: group names are localized ("Administrateurs Hyper-V").
# IsInRole, not token-group scan: it correctly ignores deny-only (UAC-
# filtered) memberships, matching what hcsdiag actually enforces.
function Test-HcsAccess {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    foreach ($sid in 'S-1-5-32-544', 'S-1-5-32-578') {
        $role = New-Object Security.Principal.SecurityIdentifier($sid)
        if ($principal.IsInRole($role)) { return $true }
    }
    return $false
}
# -- Windows Event Log source (@trace spec:windows-event-logging) ------------
# The tray relays INFO/WARN/ERROR to the Application Event Log so failures are
# discoverable in Event Viewer. The relay works WITHOUT registration (events
# render inside Event Viewer's generic wrapper); registering the source under
# HKLM (admin-only) makes them render clean. Never block install on this.
function Test-EventSourceRegistered {
    Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Tillandsias'
}
$RegisterEventSourceCmd = "try { New-EventLog -LogName Application -Source Tillandsias -ErrorAction Stop } catch {}"
$IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not (Test-EventSourceRegistered)) {
    if ($IsElevated) {
        Invoke-Expression $RegisterEventSourceCmd
        if (Test-EventSourceRegistered) { SayOk "Registered Event Log source 'Tillandsias'." }
    } else {
        # Non-elevated: piggyback on the Hyper-V group-add UAC prompt below if
        # it runs; otherwise leave the (fully functional) unregistered mode.
        Say "Event Log source not registered (optional; events still reach Event Viewer)."
    }
}

# -- Hyper-V Administrators: always ensured (orders 312, 1560-uam3) ----------
# No prompt: a hard requirement (operator, 2026-10-12). When the account lacks
# access, the elevated group-add always runs; Windows' own UAC dialog is the
# only thing the user is asked. The sign-out note appears only when IsInRole is
# still false after a successful add (the logon token predates the membership).
if (-not (Test-HcsAccess)) {
    $me = "${env:USERDOMAIN}\${env:USERNAME}"
    Log "  hyperv: $me lacks an enabled Administrators / Hyper-V Administrators membership (https://aka.ms/hcsadmin); adding."
    $HvResult = Invoke-HyperVAccessEnsure -Test { Test-HcsAccess } -Add {
        # Single UAC prompt does double duty: group-add + (best-effort)
        # Event Log source registration, so we never ask for admin twice.
        Start-Process powershell -Verb RunAs -Wait -ArgumentList @(
            '-NoProfile', '-Command',
            "Add-LocalGroupMember -SID 'S-1-5-32-578' -Member '$me'; $RegisterEventSourceCmd"
        ) -ErrorAction Stop
    }
    Log "  hyperv: outcome=$($HvResult.Outcome) $($HvResult.Error)"
    switch ($HvResult.Outcome) {
        'active'   { SayOk "Hyper-V access is ready." }
        'sign-out' {
            SayOk "Hyper-V access added. SIGN OUT AND BACK IN before launching Tillandsias."
            $PendingActions.Add('SIGN OUT AND BACK IN: Hyper-V access takes effect at your next sign-in.')
        }
        'failed'   {
            Log "  hyperv: to add it by hand, from an elevated PowerShell: Add-LocalGroupMember -SID 'S-1-5-32-578' -Member '$me'"
            SayWn "Windows did not grant Hyper-V access. Run this installer again and approve the Windows prompt. Details: $InstallLog"
            $PendingActions.Add('Run the installer again and approve the Windows prompt, so Tillandsias can reach its VM.')
        }
    }
}

Write-Host ""
Say "Tillandsias Installer"
Say "====================="
Say "Target: Windows x64"
Log "Install path: $InstalledExe"
Write-Host ""

# -- Resolve version and base URL ---------------------------------------------
# The channel itself is resolved at the top of this script (order 1369-sjbc),
# before any host-side step runs; $Channel and $ChannelBase are set there.

if ($env:TILLANDSIAS_VERSION) {
    $Version = $env:TILLANDSIAS_VERSION.TrimStart('v')
    $Base = "https://github.com/$Repo/releases/download/v$Version"
    Log "Pinned to v$Version"
} else {
    $Base = $ChannelBase
    Log "Channel: $Channel"
    if ($Channel -eq 'unstable') {
        # The end user is told what it means, not which variable chose it.
        SayWn "  !! Preview build: the newest daily version, not yet released as stable."
        SayWn "     It may have problems."
    }
    Log "Resolving latest release..."
}

# -- Temp workspace ------------------------------------------------------------
$Tmp = Join-Path $env:TEMP "tillandsias-install-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Force -Path $Tmp | Out-Null

try {
    # -- Download SHA256SUMS-windows -------------------------------------------
# BEGIN-SUMS-DOWNLOAD
    $SumsUrl = "$Base/SHA256SUMS-windows"
    # ONE end-user line for resolve, fetch, download and verify (coordinator
    # ruling 2026-10-10 under the SOFT installer rule): the steps, the URLs, the
    # asset name and the digest go to the install log; a failure says what
    # happened in plain words and shows the log by path.
    Say "Getting Tillandsias ready..."
    Log "Fetching $SumsUrl"
    try {
        # ORDER 1420-jmp4: Invoke-WebRequest's own bar is slow and flickers on
        # PowerShell 5, so it runs silenced in a child scope; the script's
        # Write-Progress elsewhere keeps its default preference.
        & {
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $SumsUrl -OutFile "$Tmp\SHA256SUMS-windows" -UseBasicParsing -ErrorAction Stop
        }
    } catch {
        Log "Could not download $SumsUrl ($_)"
        Die "Tillandsias could not be downloaded. Check your internet connection and try again. Details: $InstallLog"
    }
# END-SUMS-DOWNLOAD

    # Find zip filename (e.g. tillandsias-tray-0.3.260622.4-windows-x64.zip)
    $SumsContent = Get-Content "$Tmp\SHA256SUMS-windows" -Raw
    $ZipName = ($SumsContent -split "`n" | Where-Object { $_ -match 'tillandsias-tray-.*-windows-x64\.zip' } |
                Select-Object -First 1 | ForEach-Object { ($_ -split '\s+')[1] }).Trim()
    if (-not $ZipName) {
        Log "No tillandsias-tray-*-windows-x64.zip entry in $SumsUrl"
        Die "This Tillandsias release is incomplete, so nothing was installed. Please try again in an hour, when the release is complete. Details: $InstallLog"
    }
    Log "Asset: $ZipName"

    # -- Download zip ----------------------------------------------------------
    $ZipUrl = "$Base/$ZipName"
    Log "Downloading $ZipUrl"
# BEGIN-PROGRESS-DOWNLOAD
    # ORDER 1420-jmp4: one clean progress bar for the release zip. The download
    # is streamed here and reported with Write-Progress once per whole percent,
    # instead of Invoke-WebRequest's bar, which on PowerShell 5 redraws per
    # chunk, flickers, and slows the download itself several-fold.
    function Save-WithProgress {
        param([string]$Url, [string]$OutFile, [string]$Activity)
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $client = New-Object System.Net.Http.HttpClient
        $in = $null; $out = $null
        try {
            $resp = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            [void]$resp.EnsureSuccessStatusCode()
            $total = $resp.Content.Headers.ContentLength
            $in = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $out = [System.IO.File]::Create($OutFile)
            $buf = New-Object byte[] 262144
            $done = [long]0; $last = -1
            $tick = [Diagnostics.Stopwatch]::StartNew()
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $n)
                $done += $n
                if ($total -gt 0) {
                    $pct = [int][Math]::Floor(100 * $done / $total)
                    if ($pct -ne $last) {
                        $last = $pct
                        Write-Progress -Activity $Activity -PercentComplete $pct `
                            -Status ('{0:N1} of {1:N1} MB' -f ($done / 1MB), ($total / 1MB))
                    }
                } elseif ($tick.ElapsedMilliseconds -ge 250) {
                    # No Content-Length: report bytes, throttled, without a percent.
                    $tick.Restart()
                    Write-Progress -Activity $Activity -Status ('{0:N1} MB' -f ($done / 1MB))
                }
            }
        } finally {
            if ($out) { $out.Dispose() }
            if ($in) { $in.Dispose() }
            $client.Dispose()
            Write-Progress -Activity $Activity -Completed
        }
    }
    # The tillandsia palette's leaf green (LEAF, crates/tillandsias-progress-tty)
    # for the bar where PowerShell can style it (7.2+). PowerShell 5 draws its
    # own fixed colours.
    if ($PSStyle) { $PSStyle.Progress.Style = "$([char]27)[38;2;79;138;91m" }
    try {
        Save-WithProgress -Url $ZipUrl -OutFile "$Tmp\$ZipName" -Activity "Downloading Tillandsias"
    } catch {
        Log "Download of $ZipUrl failed ($_)"
        Die "Tillandsias could not be downloaded. Check your internet connection and try again. Details: $InstallLog"
    }
# END-PROGRESS-DOWNLOAD

    # -- Verify SHA-256 --------------------------------------------------------
    $Expected = ($SumsContent -split "`n" | Where-Object { $_ -match [regex]::Escape($ZipName) } |
                 Select-Object -First 1 | ForEach-Object { ($_ -split '\s+')[0] }).ToLower()
    $Actual = (Get-FileHash "$Tmp\$ZipName" -Algorithm SHA256).Hash.ToLower()
    if ($Expected -ne $Actual) {
        Log "SHA-256 mismatch for ${ZipName}: expected $Expected, got $Actual"
        Die "The download was damaged, so nothing was installed. Please try again. Details: $InstallLog"
    }
    Log "sha256: ok ($Expected)"

    # -- Stop running tray + back up --------------------------------------------
    Get-Process -Name 'tillandsias-tray' -ErrorAction SilentlyContinue | Stop-Process -Force
    if (Test-Path $InstallDir) {
        $Backup = "$InstallDir.bak"
        Remove-Item -Recurse -Force $Backup -ErrorAction SilentlyContinue
        Log "Backing up existing install to $Backup..."
        Rename-Item $InstallDir $Backup
    }

    # -- Extract ----------------------------------------------------------------
    Log "Extracting to $InstallDir..."
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Expand-Archive -Path "$Tmp\$ZipName" -DestinationPath $InstallDir -Force
    if (-not (Test-Path $InstalledExe)) {
        Log "Extraction did not produce $InstalledExe -- zip may be corrupt."
        Die "The download was damaged, so nothing was installed. Please try again. Details: $InstallLog"
    }
    # ORDER 1171-ccf2. Expand-Archive already places everything the zip carries,
    # so the headless probe binary needs no copy step -- only a word about
    # whether it arrived. Best-effort and NEVER fatal: a release cut before
    # 1171-ccf2 carries no tillandsias.exe and must still install its tray.
    # Recorded because its ABSENCE is the condition that left a Windows host
    # unable to publish a capability row at all, and silence is what made that
    # hard to see. It goes to the install log, not the screen (order 1639-8gfw:
    # an end user cannot act on it).
    $InstalledHeadless = Join-Path $InstallDir $HeadlessName
    if (Test-Path $InstalledHeadless) {
        Log "  capability probe binary: $InstalledHeadless"
    } else {
        Log "  note: this release carries no $HeadlessName; the capability probe will have no runnable binary at this locus (1171-ccf2)"
    }

    # -- Start Menu shortcut ---------------------------------------------------
    New-Shortcut -LinkPath $ShortcutPath -Target $InstalledExe -Arguments '' -WorkDir $DataRootDir
    Log "Start Menu shortcut: $ShortcutPath"
    SayOk "Added Tillandsias to the Start menu."

    if ($LoginItem) {
        New-Shortcut -LinkPath $StartupLnk -Target $InstalledExe -Arguments '' -WorkDir $DataRootDir
        Log "Startup entry: $StartupLnk"
    }

    # -- Verify installation ---------------------------------------------------
    Say "Checking Tillandsias..."
    $VerTmp = Join-Path $env:TEMP "tillandsias-ver-$([guid]::NewGuid().ToString('N')).txt"
    & cmd.exe /c "`"$InstalledExe`" --version > `"$VerTmp`" 2>nul"
    $VerExit = $LASTEXITCODE
    $VerLine = (Get-Content $VerTmp -Raw -ErrorAction SilentlyContinue) -replace '\s+$', ''
    Remove-Item $VerTmp -ErrorAction SilentlyContinue
    if ($VerExit -ne 0 -or -not $VerLine) {
        Log "tillandsias-tray --version failed (exit $VerExit)."
        Die "The downloaded Tillandsias does not start, so it was not set up. Restart Windows and run the installer again. Details: $InstallLog"
    }
    Log "tillandsias-tray --version: $VerLine"

    # -- Verify the install bits via --diagnose --json (order 1258-8wfb) ------
    # RESTORED. Added by d7bfcdd9f (2026-05-28), extended by 567009f68
    # (build_commit) and a9163cdaa (os_version / wsl_version), and removed by
    # 6cdaa8ac2 (2026-06-23) inside a wholesale installer rewrite that kept the
    # --version layer above and dropped this one. The litmus step guarding it
    # then reported PASS for three months, because its seven-conjunct grep
    # chain was adjudicated on NON-EMPTY OUTPUT instead of exit code: the first
    # conjunct matched, printed a line, and the step passed while five of the
    # seven returned rc=1. Do not weaken that step back to non-empty output.
    #
    # THIS CHECKS THE INSTALL, NOT THE PROVISIONING, and that distinction is
    # the only reason it can run here at all. From exit_code_from() in
    # crates/tillandsias-windows-tray/src/notify_icon.rs:
    #   exit 0 = re-install over an already-provisioned tray (phase Ready).
    #   exit 3 = distro registered and wire reachable, guest still converging.
    #            Explicitly not a failure.
    #   exit 2 = first install: the binary works and the distro is not
    #            provisioned yet, because --init has not run. THIS IS THE
    #            EXPECTED RESULT ON A CLEAN MACHINE and must not fail anything.
    #   exit 1 = the binary did not produce a verdict at all. exit_code_from()
    #            never returns 1, so this means crashed or unlaunchable: the
    #            install bits really are broken.
    # FAILING ON ANY NON-ZERO WOULD FAIL EVERY FIRST INSTALL. That is why the
    # test below is -eq 1 and not -ne 0, and why changing it needs this comment
    # read first.
    #
    # Ordering (agreed with yolanda for 1286-4437): this runs BEFORE anything
    # destructive, so a broken binary aborts here and never gets as far as
    # resetting a distro. The post-reprovision readiness check belongs to that
    # order, not to this one.
    #
    # Captured through cmd.exe for the same reason as --version above: the
    # release tray is GUI-subsystem and PowerShell's direct stdout capture is
    # unreliable for large writes.
    Log "Verifying install bits via --diagnose --json..."
    $DiagTmp = Join-Path $env:TEMP "tillandsias-install-diag-$([guid]::NewGuid().ToString('N')).json"
    & cmd.exe /c "`"$InstalledExe`" --diagnose --json > `"$DiagTmp`" 2>nul"
    $DiagExit = $LASTEXITCODE
    $DiagJson = Get-Content $DiagTmp -Raw -ErrorAction SilentlyContinue
    Remove-Item $DiagTmp -ErrorAction SilentlyContinue
    if ($DiagExit -eq 1) {
        Log "tillandsias-tray --diagnose --json hard-failed (exit $DiagExit)."
        Die "The downloaded Tillandsias failed its self-check. Restart Windows and run the installer again. Details: $InstallLog"
    }
    if ($DiagJson) {
        try {
            $DiagReport = $DiagJson | ConvertFrom-Json -ErrorAction Stop
            $DiagCommit = if ($DiagReport.build_commit) { $DiagReport.build_commit } else { '(unknown)' }
            $DiagOsVer  = if ($DiagReport.os_version)   { $DiagReport.os_version }   else { '(not detected)' }
            $DiagWslVer = if ($DiagReport.wsl_version)  { $DiagReport.wsl_version }  else { '(not detected -- run wsl --install)' }
            Log "diagnose: version=$($DiagReport.version) commit=$DiagCommit (--diagnose exit $DiagExit)"
            Log "host:     OS=$DiagOsVer; WSL=$DiagWslVer"
        } catch {
            Log "--diagnose ran (exit $DiagExit) but its JSON did not parse; the binary may still be sound."
        }
    } else {
        Log "--diagnose ran (exit $DiagExit) but captured no JSON output."
    }

    # -- Reset and reprovision the local state (order 1286-4437) --------------
    # THE OPERATOR'S RULING: an irm|iex install is also the REPAIR for a broken
    # local state, so the install resets and reprovisions rather than leaving a
    # wedged guest in place. Ephemeral AND idempotent.
    #
    # WHY IT IS HERE AND NOT EARLIER. esme's --diagnose check above certifies
    # the INSTALL BITS and Dies on exit 1, so a binary that cannot run aborts
    # BEFORE anything is destroyed. This block certifies the RESULT. Two
    # verdicts, two subjects, and the order is the safety property: never
    # destroy on the strength of a binary you have not proven runnable.
    #
    # SYNCHRONOUS, AND THE INSTALLER EXITS WITH ITS STATUS. Measured on yolanda
    # 2026-09-20 across two smokes of v56.9.19.2: before this, the installer
    # ended by Start-Process'ing the tray and exiting 0 while provisioning ran
    # in the background, so it could not fail on a failed provision. A success
    # code that cannot fail is worse than an honest deferral, because it tells
    # the operator nothing is wrong.
    #
    # THE BINARY OWNS THE OPT-OUT. TILLANDSIAS_DESTRUCTIVE_RESET_OK=0 is the one
    # documented affordance and --reset-state honors it itself, announcing the
    # skip and provisioning the existing state. This script therefore calls the
    # flag UNCONDITIONALLY and never reads that variable: one decision, one
    # place, so the installer and the binary cannot disagree.
    #
    # cmd.exe /c is the same wrapper the --version and --diagnose checks above
    # use, and for the same reason: the tray is a GUI-subsystem binary, so a
    # bare call does not wait and records no exit status (see the OUTPUT NOTE
    # in `tillandsias-tray.exe --help`).
    Write-Host ""
    # THE RESET IS ITS OWN CAPABILITY PROBE (order 1565-qtuk). This installer
    # always DOWNLOADS the tray, and TILLANDSIAS_VERSION can pin an older tag --
    # which is exactly what the release smoke does. A tray from before
    # 1286-4437 does not know --reset-state and exits 2 with "unknown flag",
    # so an exit 2 here means "installed, but this tray cannot reset": say so
    # and do not Die. Every tray that knows the flag exits 0 (Ready) or 1
    # (failed), and a 1 is a real failure of the reset that RAN.
    #
    # PROBE BY ATTEMPT, NOT BY ADVERTISEMENT (1323-5taw) still holds: the call
    # below IS the attempt. A --help that mentions a flag its parser rejects
    # (v56.9.20.1's Linux headless did) gets the same exit 2 and the same
    # outcome, and a refusing parser has done nothing at all.
    #
    # WHY THERE IS NO SEPARATE PROBE ANY MORE. Until 1565-qtuk the installer
    # first ran --reset-state with TILLANDSIAS_DESTRUCTIVE_RESET_OK=0 and read
    # its outcome (1323-5taw; 1449-4qqu added the skip line). But that opt-out
    # skips only the WIPE: the tray still provisions the existing state to
    # Ready, so every install provisioned the guest TWICE. Measured on yolanda
    # 2026-10-09, two v56.10.9.1 SOFT installs: tray.log carried two
    # "reset-state (SOFT): VM Ready" cycles per install (17:18:13Z and
    # 17:18:59Z; 17:42:52Z and 17:43:28Z), ~35 s of the install each time. The
    # probe never guarded against destruction, only against Dying on exit 2,
    # and the real call answers that question itself. 1449-4qqu's case (the
    # flag accepted, the re-init of a broken state failed) is gone with the
    # probe: the SOFT reset that was the repair now runs first.
# BEGIN-RESET-PROBE
    # @trace spec:host-state-lifecycle, order:1559-sqzp, order:1437-3iux, order:1565-qtuk
    # SOFT, ALWAYS, AND QUIET. Operator ruling 2026-10-08, verbatim: "we do not
    # ask end users to do power user stuff. That's our guideline. An install
    # prompt asking for destructive cases should not be an acceptable case. End
    # user is NOT a power user. No prompts like those, we make all the decisions
    # for them, on their behalf, for their best interests. So SOFT reset is the
    # default only and forever. A power user wanting to do a hard reset should be
    # capable of figuring out where to place a flag and which flag, we do not
    # need to print any power user messages during install, at all. Install
    # should be for END USER (NOT POWER USER) and be a pretty installer, rather
    # than an informational/debugging installer. As frictionless as possible for
    # end users." So: the SOFT reset (it keeps the distro, the Vault store, the
    # sign-ins and the downloads), no reset kind, no prompt, no flag names, and
    # the tray's own reset log stays in a file, shown by path only on failure.
    # stdin is NUL so the GUI-subsystem tray can never wait on a prompt nobody
    # can see. scripts/lua/test-installer-reset-kind.lua pins all of it, and
    # scripts/lua/test-installer-provisions-once.lua pins ONE provisioning per
    # install, through the SOFT reset. No line of its own: "Getting Tillandsias
    # ready..." was said once, before the download, and covers this step too.
    $ResetLog = Join-Path $env:TEMP "tillandsias-setup.log"
    & cmd.exe /c "`"$InstalledExe`" --reset-state < NUL > `"$ResetLog`" 2>&1"
    $ResetExit = $LASTEXITCODE
    # Exit 2 is the parser's refusal and nothing ran; everything else is the
    # reset's own verdict.
    $HasResetState = ($ResetExit -ne 2)
# END-RESET-PROBE
    if (-not $HasResetState) {
        Remove-Item $ResetLog -Force -ErrorAction SilentlyContinue
        SayWn "Tillandsias is installed. Restart it from the Start menu to finish setting up."
    } elseif ($ResetExit -ne 0) {
        Log "tillandsias-tray --reset-state failed (exit $ResetExit)."
        Die "Tillandsias is installed but could not finish setting up. Restart Windows, then open Tillandsias from the Start menu. Details: $ResetLog"
    } else {
        Remove-Item $ResetLog -Force -ErrorAction SilentlyContinue
        SayOk "Tillandsias is ready."
    }

    # -- Installed-Software registration (windows-260722-3) -------------------
    # ONE idempotent HKCU key, SAME name every install: DisplayVersion is
    # updated in place, so Settings > Apps always shows exactly the latest
    # release and repeated updates can never accumulate entries. -Uninstall /
    # -Purge remove it. Publisher carries the macron via a codepoint so this
    # file stays pure ASCII (PS5.1 encoding gate, litmus-pinned).
    $InstalledVersion = ($VerLine -split '\s+')[1]
    $Publisher = "Tlato$([char]0x0101)ni"
    $UninstKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Tillandsias'
    try {
        New-Item -Path $UninstKey -Force | Out-Null
        Set-ItemProperty -Path $UninstKey -Name 'DisplayName'     -Value 'Tillandsias'
        Set-ItemProperty -Path $UninstKey -Name 'DisplayVersion'  -Value $InstalledVersion
        Set-ItemProperty -Path $UninstKey -Name 'Publisher'       -Value $Publisher
        Set-ItemProperty -Path $UninstKey -Name 'InstallLocation' -Value $InstallDir
        Set-ItemProperty -Path $UninstKey -Name 'DisplayIcon'     -Value $InstalledExe
        Set-ItemProperty -Path $UninstKey -Name 'UninstallString' -Value "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$InstallDir\install-windows.ps1`" -Uninstall"
        Set-ItemProperty -Path $UninstKey -Name 'QuietUninstallString' -Value "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$InstallDir\install-windows.ps1`" -Purge"
        Set-ItemProperty -Path $UninstKey -Name 'NoModify' -Value 1 -Type DWord
        Set-ItemProperty -Path $UninstKey -Name 'NoRepair' -Value 1 -Type DWord
        $sizeKb = [int]((Get-Item $InstalledExe).Length / 1KB)
        Set-ItemProperty -Path $UninstKey -Name 'EstimatedSize' -Value $sizeKb -Type DWord
        Log "Registered in Installed Software (v$InstalledVersion)."
    } catch {
        Log "Installed-Software registration failed ($_) - continuing."
    }

    # -- Tray-icon settings hygiene (windows-260722-3) ------------------------
    # Windows keys 'Taskbar corner / Other system tray icons' entries by
    # executable path. Old installs at other paths (or deleted binaries)
    # leave dead entries that read as duplicates. Drop every
    # tillandsias-tray.exe entry whose path is NOT the canonical installed
    # exe or whose target no longer exists.
    try {
        $nis = 'HKCU:\Control Panel\NotifyIconSettings'
        if (Test-Path $nis) {
            Get-ChildItem $nis | ForEach-Object {
                $p = (Get-ItemProperty -Path $_.PSPath -Name 'ExecutablePath' -ErrorAction SilentlyContinue).ExecutablePath
                if ($p -and ($p -like '*tillandsias-tray.exe') -and (($p -ne $InstalledExe) -or -not (Test-Path $p))) {
                    # ORDER 1450-23if: an approval ("show on the taskbar") must
                    # outlive the entry it lived in. Windows keys it on the exe
                    # PATH, and this prune runs before the new tray ever has, so
                    # remember it; the tray carries it into its own entry.
                    if ((Get-ItemProperty -Path $_.PSPath -Name 'IsPromoted' -ErrorAction SilentlyContinue).IsPromoted -eq 1) {
                        New-Item -Path 'HKCU:\Software\Tillandsias' -Force | Out-Null
                        New-ItemProperty -Path 'HKCU:\Software\Tillandsias' -Name 'TrayIconPromoted' -Value 1 -PropertyType DWord -Force | Out-Null
                    }
                    Remove-Item -Path $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue
                    Log "  removed stale tray-icon entry: $p"
                }
            }
        }
    } catch {}

    # -- Launch (triggers WSL2 provisioning = tillandsias --init) -------------
    Write-Host ""
    if (-not $NoLaunch) {
        Say "Starting Tillandsias..."
        Start-Process -FilePath $InstalledExe -WorkingDirectory $DataRootDir
        SayOk "Tray started. Look for the Tillandsias icon in the notification area."
        SayOk "(Right-click the icon for the menu; provisioning runs in the background.)"
    } else {
        Say "Installation complete. Start Tillandsias from the Start menu."
        if ($NoLaunchReason) {
            SayWn "Reminder: $NoLaunchReason."
        }
    }
    Write-Host ""

} finally {
    Remove-Item -Recurse -Force $Tmp -ErrorAction SilentlyContinue
}

# -- PENDING ACTIONS (order 1380-zmpi): the last thing on the terminal --------
# The WSL platform state was classified near the top (Get-WslPlatformState);
# reboot-pending is VirtualMachinePlatform just enabled, DISM 3010.
if ($WslState -eq 'reboot-pending') {
    $PendingActions.Insert(0, 'RESTART REQUIRED: WSL was just enabled. Restart Windows, then launch Tillandsias from the Start Menu.')
} elseif ($NoLaunchReason) {
    $PendingActions.Insert(0, "BEFORE FIRST LAUNCH: $NoLaunchReason.")
}
foreach ($l in (Format-PendingBanner -Items $PendingActions.ToArray())) {
    Write-Host $l -ForegroundColor Yellow
}
