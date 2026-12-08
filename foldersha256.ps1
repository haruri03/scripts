#!/usr/bin/env pwsh
[CmdletBinding()]
param(
    [switch]$v,
    [Alias('Help')]
    [switch]$h,
    [Alias('j', 'Jobs', 'ThrottleLimit')]
    [ValidateRange(1, 256)]
    [int]$Threads = [Math]::Min(4, [Math]::Max(1, [Environment]::ProcessorCount)),
    [Parameter(Position = 0)]
    [string]$Folder1,
    [Parameter(Position = 1)]
    [string]$Folder2
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Show-Usage {
    @"
Usage:
  foldersha256 [-Threads <n>] [-v] <folder>       Hash a single folder
  foldersha256 [-Threads <n>] <folder1> <folder2> Compare two folders

Options:
  -Threads, -j <n>  Maximum concurrent file hashes (default: up to 4, CPU-limited)
  -v                Print individual file SHA-256 hashes (single-folder mode)
  -h, -Help         Show this help message

Exit codes:
  0  Success / folders match / help displayed
  1  Folder contents differ
  2  Invalid arguments or hashing error

Examples:
  foldersha256 . -Threads 8
  foldersha256 -j 4 -v "D:\Backups\Source"
  foldersha256 "D:\Backups\Old" "D:\Backups\New" -Threads 8
"@ | Write-Host
}

if ($h) {
    Show-Usage
    exit 0
}

if ([string]::IsNullOrWhiteSpace($Folder1)) {
    [Console]::Error.WriteLine('ERROR: A folder path is required.')
    Show-Usage
    exit 2
}

if ($v -and -not [string]::IsNullOrWhiteSpace($Folder2)) {
    [Console]::Error.WriteLine('ERROR: -v can only be used when hashing one folder.')
    Show-Usage
    exit 2
}

if ($PSVersionTable.PSVersion.Major -lt 7) {
    [Console]::Error.WriteLine('ERROR: PowerShell 7 or later is required for parallel hashing.')
    exit 2
}

function Get-StringSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-FolderManifest {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateRange(1, 256)][int]$Threads
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        throw "Path is not a directory: '$Path'"
    }

    $root = $item.FullName
    $files = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop)

    if ($files.Count -eq 0) {
        return @()
    }

    # Keep the serial path lightweight. For parallel mode, submit one batch per
    # worker instead of scheduling a separate runspace task for every tiny file.
    $results = [System.Collections.Generic.List[object]]::new()

    if ($Threads -eq 1) {
        foreach ($file in $files) {
            try {
                $fileHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
                $relativePath = [System.IO.Path]::GetRelativePath($root, $file.FullName) -replace '\\', '/'

                $results.Add([PSCustomObject]@{
                    RelPath  = $relativePath
                    Hash     = $fileHash
                    Line     = "$fileHash  ./$relativePath"
                    FullName = $file.FullName
                    Error    = $null
                })
            }
            catch {
                $results.Add([PSCustomObject]@{
                    RelPath  = $null
                    Hash     = $null
                    Line     = $null
                    FullName = $file.FullName
                    Error    = $_.Exception.Message
                })
            }
        }
    }
    else {
        # Round-robin distribution keeps similarly sized file workloads balanced.
        $batches = [System.Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $Threads; $i++) {
            $batches.Add([System.Collections.Generic.List[string]]::new())
        }
        for ($i = 0; $i -lt $files.Count; $i++) {
            $batches[$i % $Threads].Add($files[$i].FullName)
        }

        $work = @(
            foreach ($batch in $batches) {
                if ($batch.Count -gt 0) {
                    [PSCustomObject]@{ Paths = $batch.ToArray() }
                }
            }
        )

        $parallelResults = @(
            $work | ForEach-Object -Parallel {
                foreach ($filePath in $_.Paths) {
                    try {
                        $fileHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
                        $relativePath = [System.IO.Path]::GetRelativePath($using:root, $filePath) -replace '\\', '/'

                        [PSCustomObject]@{
                            RelPath  = $relativePath
                            Hash     = $fileHash
                            Line     = "$fileHash  ./$relativePath"
                            FullName = $filePath
                            Error    = $null
                        }
                    }
                    catch {
                        [PSCustomObject]@{
                            RelPath  = $null
                            Hash     = $null
                            Line     = $null
                            FullName = $filePath
                            Error    = $_.Exception.Message
                        }
                    }
                }
            } -ThrottleLimit $Threads
        )

        foreach ($result in $parallelResults) {
            $results.Add($result)
        }
    }

    $failed = @($results | Where-Object { $null -ne $_.Error })
    if ($failed.Count -gt 0) {
        $details = @(
            $failed | Select-Object -First 20 | ForEach-Object {
                "  $($_.FullName): $($_.Error)"
            }
        )
        $message = "Failed to hash $($failed.Count) file(s):" + [Environment]::NewLine + ($details -join [Environment]::NewLine)
        if ($failed.Count -gt 20) {
            $message += [Environment]::NewLine + "  ... and $($failed.Count - 20) more failure(s)"
        }
        throw $message
    }

    # Ordinal sorting and comparison avoid culture-dependent ordering and
    # PowerShell's default case-insensitive Hashtable behavior.
    $manifest = [System.Collections.Generic.SortedDictionary[string, object]]::new(
        [System.StringComparer]::Ordinal
    )

    foreach ($entry in $results) {
        if ($manifest.ContainsKey($entry.RelPath)) {
            throw "Duplicate relative path encountered: '$($entry.RelPath)'"
        }
        $manifest.Add($entry.RelPath, $entry)
    }

    return @($manifest.Values)
}

function Get-CombinedHash {
    param(
        [AllowEmptyCollection()]
        [object[]]$Manifest = @()
    )

    if ($Manifest.Count -eq 0) {
        return Get-StringSha256 -Text ''
    }

    $lines = [string[]]@($Manifest | ForEach-Object { $_.Line })
    $payload = [string]::Join([string][char]10, $lines) + [char]10
    return Get-StringSha256 -Text $payload
}

try {
    # Mode 1: Single-folder fingerprint
    if ([string]::IsNullOrWhiteSpace($Folder2)) {
        $manifest = @(Get-FolderManifest -Path $Folder1 -Threads $Threads)

        if ($v) {
            foreach ($entry in $manifest) {
                Write-Output $entry.Line
            }
        }
        else {
            Get-CombinedHash -Manifest $manifest
        }

        exit 0
    }

    # Mode 2: Compare two folder fingerprints and list exact differences
    $m1 = @(Get-FolderManifest -Path $Folder1 -Threads $Threads)
    $m2 = @(Get-FolderManifest -Path $Folder2 -Threads $Threads)

    $hash1 = Get-CombinedHash -Manifest $m1
    $hash2 = Get-CombinedHash -Manifest $m2

    if ($hash1 -eq $hash2) {
        Write-Output "MATCH: $hash1"
        exit 0
    }

    Write-Output 'DIFF DETECTED'
    Write-Output "  Folder 1 ($Folder1): $hash1"
    Write-Output "  Folder 2 ($Folder2): $hash2"
    Write-Output ''

    $map1 = [System.Collections.Generic.Dictionary[string, string]]::new(
        [System.StringComparer]::Ordinal
    )
    foreach ($item in $m1) {
        $map1.Add($item.RelPath, $item.Hash)
    }

    $diffs = [System.Collections.Generic.List[string]]::new()

    foreach ($item in $m2) {
        $relativePath = $item.RelPath

        if (-not $map1.ContainsKey($relativePath)) {
            $diffs.Add("[ONLY IN 2] $relativePath")
        }
        elseif ($map1[$relativePath] -ne $item.Hash) {
            $diffs.Add("[MODIFIED]  $relativePath")
            [void]$map1.Remove($relativePath)
        }
        else {
            [void]$map1.Remove($relativePath)
        }
    }

    foreach ($relativePath in $map1.Keys) {
        $diffs.Add("[ONLY IN 1] $relativePath")
    }

    $diffs.Sort([System.StringComparer]::Ordinal)
    foreach ($diff in $diffs) {
        Write-Output $diff
    }

    exit 1
}
catch {
    [Console]::Error.WriteLine("ERROR: {0}", $_.Exception.Message)
    exit 2
}
