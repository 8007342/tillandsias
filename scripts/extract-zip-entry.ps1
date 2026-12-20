# @trace order:2828-wdvt
# extract-zip-entry.ps1 — copy ONE file out of a zip, by its file name, into a
# directory, flattening any folder it sits in (what `unzip -o -j ZIP NAME -d DIR`
# did). The release workflow's Windows job used unzip, and the windows runner
# image stopped shipping it (v56.12.12.1, run 48952128698: exit 127). .NET's
# ZipFile is part of PowerShell on every runner, so nothing else is needed.
#
# Refuses (exit 1, naming what it saw) when the zip is missing, when no entry
# has that name, or when more than one does: picking one of two would publish
# a file nobody chose.
#
#   pwsh -NoProfile -File scripts/extract-zip-entry.ps1 -Zip a.zip -Name x.exe -Dest .
param(
    [Parameter(Mandatory = $true)][string]$Zip,
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Dest = '.'
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not (Test-Path -LiteralPath $Zip -PathType Leaf)) {
    [Console]::Error.WriteLine("extract-zip-entry: refused — zip not found: $Zip")
    exit 1
}
$zipPath = (Resolve-Path -LiteralPath $Zip).ProviderPath
$archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $hits = @($archive.Entries | Where-Object { $_.Name -ceq $Name })
    if ($hits.Count -eq 0) {
        [Console]::Error.WriteLine("extract-zip-entry: refused — $Zip has no entry named $Name")
        exit 1
    }
    if ($hits.Count -gt 1) {
        $paths = ($hits | ForEach-Object { $_.FullName }) -join ', '
        [Console]::Error.WriteLine("extract-zip-entry: refused — $Zip has $($hits.Count) entries named ${Name}: $paths")
        exit 1
    }
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    $out = Join-Path (Resolve-Path -LiteralPath $Dest).ProviderPath $Name
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($hits[0], $out, $true)
    Write-Output "extract-zip-entry: wrote $out ($($hits[0].Length) bytes from $($hits[0].FullName))"
} finally {
    $archive.Dispose()
}
