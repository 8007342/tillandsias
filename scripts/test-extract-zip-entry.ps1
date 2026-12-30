# @trace order:2828-wdvt
# Fixture for scripts/extract-zip-entry.ps1, and the pin that the release
# workflow's Windows job no longer calls unzip (the runner image dropped it).
#   pwsh -NoProfile -File scripts/test-extract-zip-entry.ps1
# Prints ok:extract-zip-entry:<n> arms, or FAIL lines and exits 1.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$tool = Join-Path $PSScriptRoot 'extract-zip-entry.ps1'
$pw = (Get-Process -Id $PID).Path
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("xze-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$fails = @(); $n = 0
function Arm($label, [bool]$ok, $got) {
    $script:n++
    if ($ok) { Write-Output "ok:   $script:n $label" } else { $script:fails += "FAIL: $script:n $label — got: $got"; Write-Output "FAIL: $script:n $label — got: $got" }
}
function Run($zip, $name, $dest) {
    $o = & $pw -NoProfile -File $tool -Zip $zip -Name $name -Dest $dest 2>&1 | Out-String
    return @{ rc = $LASTEXITCODE; out = $o }
}
try {
    # A zip shaped like the release one: the exe at the root, plus a nested decoy.
    $stage = Join-Path $tmp 'stage'; New-Item -ItemType Directory -Path (Join-Path $stage 'docs') -Force | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $stage 'tillandsias-tray.exe'), [byte[]](1..200 | ForEach-Object { $_ % 256 }))
    Set-Content -LiteralPath (Join-Path $stage 'install-windows.ps1') -Value 'Write-Host hi'
    Set-Content -LiteralPath (Join-Path $stage 'docs/readme.txt') -Value 'doc'
    $zip = Join-Path $tmp 'tillandsias-tray-1.2.3-windows-x64.zip'
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -Force

    $out1 = Join-Path $tmp 'out1'
    $r = Run $zip 'tillandsias-tray.exe' $out1
    $want = (Get-FileHash (Join-Path $stage 'tillandsias-tray.exe')).Hash
    $got = if (Test-Path (Join-Path $out1 'tillandsias-tray.exe')) { (Get-FileHash (Join-Path $out1 'tillandsias-tray.exe')).Hash } else { '<absent>' }
    Arm 'EXTRACT the named exe comes out byte-identical, exit 0' ($r.rc -eq 0 -and $got -eq $want) "rc=$($r.rc) $got $($r.out)"

    $out2 = Join-Path $tmp 'out2'
    $r = Run $zip 'readme.txt' $out2
    Arm 'FLATTEN a nested entry lands directly in Dest (unzip -j)' ($r.rc -eq 0 -and (Test-Path (Join-Path $out2 'readme.txt')) -and -not (Test-Path (Join-Path $out2 'docs'))) "rc=$($r.rc) $($r.out)"

    Set-Content -LiteralPath (Join-Path $out1 'tillandsias-tray.exe') -Value 'stale'
    $r = Run $zip 'tillandsias-tray.exe' $out1
    Arm 'OVERWRITE an existing file is replaced (unzip -o)' ($r.rc -eq 0 -and (Get-FileHash (Join-Path $out1 'tillandsias-tray.exe')).Hash -eq $want) "rc=$($r.rc) $($r.out)"

    $r = Run $zip 'nope.exe' (Join-Path $tmp 'out3')
    Arm 'ABSENT entry refuses, naming it' ($r.rc -eq 1 -and $r.out -match 'no entry named nope.exe') "rc=$($r.rc) $($r.out)"

    $r = Run (Join-Path $tmp 'missing.zip') 'tillandsias-tray.exe' (Join-Path $tmp 'out4')
    Arm 'MISSING zip refuses, naming it' ($r.rc -eq 1 -and $r.out -match 'zip not found') "rc=$($r.rc) $($r.out)"

    $dup = Join-Path $tmp 'dup'; New-Item -ItemType Directory -Path (Join-Path $dup 'a'), (Join-Path $dup 'b') -Force | Out-Null
    Set-Content (Join-Path $dup 'a/x.exe') 'a'; Set-Content (Join-Path $dup 'b/x.exe') 'b'
    $dz = Join-Path $tmp 'dup.zip'; Compress-Archive -Path (Join-Path $dup '*') -DestinationPath $dz -Force
    $r = Run $dz 'x.exe' (Join-Path $tmp 'out5')
    Arm 'AMBIGUOUS two entries with the name refuse' ($r.rc -eq 1 -and $r.out -match '2 entries named x.exe') "rc=$($r.rc) $($r.out)"

    # The workflow pin: the Windows job's alias step uses this helper and no unzip.
    $wf = Get-Content -Raw (Join-Path $repo '.github/workflows/release.yml')
    $m = [regex]::Match($wf, '(?s)- name: Stage version-stable portable aliases.*?(?=\n      - name: )')
    $step = $m.Value
    $calls = [regex]::Matches(($step -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n", '(?m)^\s*unzip\b|[;&|]\s*unzip\b')
    Arm 'WORKFLOW the alias step runs extract-zip-entry.ps1 and never calls unzip' ($m.Success -and $step -match 'extract-zip-entry\.ps1' -and $calls.Count -eq 0) "found=$($m.Success) unzip-calls=$($calls.Count)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fails.Count -gt 0) { Write-Output "violation:extract-zip-entry:$($fails.Count)-failed"; exit 1 }
Write-Output "ok:extract-zip-entry:$n arms"
