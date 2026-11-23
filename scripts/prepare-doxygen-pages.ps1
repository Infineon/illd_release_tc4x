# actions/deploy-pages replaces the whole GitHub Pages site on every run, so the artifact has to
# contain every published release: the documentation of this checkout plus each release tag
# (vX.Y.Z >= MinimumVersion) rebuilt from its own sources. latest/ only holds redirects to the
# newest release so that the site stays below the GitHub Pages size limit.
[CmdletBinding()]
param(
    [string]$DoxygenHtmlDirectory,
    [string]$OutputDirectory,
    [string]$WarningReportPath,
    # Oldest release tag whose documentation is published.
    [version]$MinimumVersion = "2.7.0",
    # GitHub Pages sites may not exceed 1 GB; the oldest releases are dropped to stay below this.
    [int]$MaximumSiteSizeMB = 900,
    # Where release tags are extracted and built; must not be inside a "build" directory because
    # build-doxygen.ps1 excludes */build/* from the documented sources.
    [string]$ReleaseBuildDirectory,
    [string]$DoxygenExecutable = "doxygen",
    # Publish only the documentation of this checkout, e.g. for a quick local preview.
    [switch]$SkipReleaseTags
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))

function Copy-DirectoryContent {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$DestinationDirectory
    )

    New-Item -ItemType Directory -Force -Path $DestinationDirectory | Out-Null
    Get-ChildItem -LiteralPath $SourceDirectory -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $DestinationDirectory -Recurse -Force
    }
}

function Write-PublishWarning {
    param([Parameter(Mandatory = $true)][string]$Message)

    if ($env:GITHUB_ACTIONS -eq "true") {
        Write-Host "::warning title=Documentation versions::$Message"
    }
    else {
        Write-Warning $Message
    }
}

function Get-LldVersion {
    param([Parameter(Mandatory = $true)][string]$LibrariesPath)

    $headerPath = Join-Path $LibrariesPath "IfxLldVersion.h"
    if (-not (Test-Path -LiteralPath $headerPath)) {
        throw "iLLD version header not found: $headerPath"
    }

    $parts = foreach ($part in "MAJOR", "MINOR", "PATCH") {
        $versionMatch = Select-String -LiteralPath $headerPath -Pattern "IFX_LLD_VERSION_$part\s+(\d+)" | Select-Object -First 1
        if (-not $versionMatch) {
            throw "IFX_LLD_VERSION_$part not found in $headerPath"
        }

        [int]$versionMatch.Matches[0].Groups[1].Value
    }

    return [version]::new($parts[0], $parts[1], $parts[2])
}

function Get-ReleaseTag {
    $tags = @(& git -C $repoRoot tag --list)
    if ($LASTEXITCODE -ne 0) {
        throw "Could not list the git tags of $repoRoot (use -SkipReleaseTags to publish only this checkout)"
    }

    $releaseTags = [System.Collections.Generic.List[object]]::new()
    foreach ($tag in $tags) {
        if ($tag -match "^[vV](\d+)\.(\d+)\.(\d+)$") {
            $version = [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
            # Tags that only differ in the case of the "v" name the same release.
            if (-not ($releaseTags | Where-Object Version -eq $version)) {
                $releaseTags.Add([pscustomobject]@{ Tag = $tag; Version = $version })
            }
        }
    }

    return $releaseTags
}

function Build-ReleaseTagDocumentation {
    param(
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][string]$WorkDirectory
    )

    if (Test-Path -LiteralPath $WorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force
    }

    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
    $archivePath = Join-Path $WorkDirectory "sources.zip"
    & git -C $repoRoot archive --format=zip "--output=$archivePath" $Tag -- src/Libraries
    if ($LASTEXITCODE -ne 0) {
        throw "Could not export src/Libraries from git tag $Tag"
    }

    Expand-Archive -LiteralPath $archivePath -DestinationPath $WorkDirectory
    Remove-Item -LiteralPath $archivePath -Force

    $doxygenDirectory = Join-Path $WorkDirectory "doxygen"
    & (Join-Path $PSScriptRoot "build-doxygen.ps1") `
        -LibrariesPath (Join-Path $WorkDirectory "src/Libraries") `
        -OutputDirectory $doxygenDirectory `
        -WarningReportPath (Join-Path $doxygenDirectory "doxygen-warnings-report.md") `
        -DoxygenExecutable $DoxygenExecutable `
        -Clean | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Doxygen failed for git tag $Tag"
    }

    return Join-Path $doxygenDirectory "html"
}

function Write-VersionManifest {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object[]]$Releases,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$RelativePrefix
    )

    $versions = @(
        [ordered]@{
            label = "Latest"
            version = "latest"
            path = "$($RelativePrefix)latest/"
        }
    )

    foreach ($release in $Releases) {
        $versions += [ordered]@{
            label = $release.Label
            version = $release.Label
            path = "$($RelativePrefix)$($release.Slug)/"
        }
    }

    $manifest = [ordered]@{
        current = $Releases[0].Label
        versions = $versions
    }

    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Path -Encoding utf8
}

function Write-LatestRedirect {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$LatestDirectory,
        [Parameter(Mandatory = $true)][object]$Release
    )

    # One small page per documentation page keeps deep links and #anchors under latest/ working.
    $sourceRoot = (Resolve-Path -LiteralPath $SourceDirectory).ProviderPath
    foreach ($page in Get-ChildItem -LiteralPath $sourceRoot -Filter "*.html" -File -Recurse) {
        $relativePath = [System.IO.Path]::GetRelativePath($sourceRoot, $page.FullName) -replace "\\", "/"
        $target = ("../" * $relativePath.Split("/").Count) + "$($Release.Slug)/$relativePath"
        $htmlTarget = [System.Net.WebUtility]::HtmlEncode($target)
        $scriptTarget = ConvertTo-Json -InputObject $target -EscapeHandling EscapeHtml
        $redirectPage = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>iLLD_TC4x $($Release.Label) Documentation</title>
<link rel="canonical" href="$htmlTarget">
<script>window.location.replace($scriptTarget + window.location.search + window.location.hash);</script>
<noscript><meta http-equiv="refresh" content="0; url=$htmlTarget"></noscript>
</head>
<body><p><a href="$htmlTarget">Open the iLLD_TC4x $($Release.Label) documentation.</a></p></body>
</html>
"@

        $redirectPath = Join-Path $LatestDirectory $relativePath
        [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($redirectPath)) | Out-Null
        [System.IO.File]::WriteAllText($redirectPath, $redirectPage)
    }
}

if (-not $DoxygenHtmlDirectory) {
    $DoxygenHtmlDirectory = Join-Path $repoRoot "build/doxygen/html"
}

if (-not $OutputDirectory) {
    $OutputDirectory = Join-Path $repoRoot "build/pages"
}

if (-not $WarningReportPath) {
    $WarningReportPath = Join-Path $repoRoot "doc/doxygen-warnings-report.md"
}

if (-not $ReleaseBuildDirectory) {
    $ReleaseBuildDirectory = Join-Path ([System.IO.Path]::GetTempPath()) "illd_tc4x_doxygen_releases"
}

# .NET file APIs and "git -C" do not resolve relative paths against the PowerShell location.
$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$ReleaseBuildDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReleaseBuildDirectory)

if (-not (Test-Path -LiteralPath (Join-Path $DoxygenHtmlDirectory "index.html"))) {
    throw "Doxygen HTML index not found under $DoxygenHtmlDirectory"
}

if (Test-Path -LiteralPath $OutputDirectory) {
    Remove-Item -LiteralPath $OutputDirectory -Recurse -Force
}

$currentVersion = Get-LldVersion (Join-Path $repoRoot "src/Libraries")
$candidates = @([pscustomobject]@{ Tag = $null; Version = $currentVersion })

if (-not $SkipReleaseTags) {
    $releaseTags = @(Get-ReleaseTag)
    if (-not ($releaseTags | Where-Object Version -eq $currentVersion)) {
        Write-PublishWarning "iLLD V$currentVersion has no release tag yet. Tag it as v$currentVersion, otherwise its documentation is dropped when the next release is published."
    }

    $candidates += @($releaseTags | Where-Object { $_.Version -ge $MinimumVersion -and $_.Version -ne $currentVersion })
}

$siteSizeLimit = [long]$MaximumSiteSizeMB * 1MB
$siteSize = [long]0
$releases = @()
foreach ($candidate in ($candidates | Sort-Object Version -Descending)) {
    $label = "V$($candidate.Version)"
    if ($candidate.Tag) {
        Write-Host "Rebuilding the $label documentation from git tag $($candidate.Tag)"
        $htmlDirectory = Build-ReleaseTagDocumentation -Tag $candidate.Tag -WorkDirectory (Join-Path $ReleaseBuildDirectory "v$($candidate.Version)")
    }
    else {
        $htmlDirectory = $DoxygenHtmlDirectory
    }

    $size = [long](Get-ChildItem -LiteralPath $htmlDirectory -File -Recurse | Measure-Object -Property Length -Sum).Sum
    if ($releases.Count -gt 0 -and $siteSize + $size -gt $siteSizeLimit) {
        Write-PublishWarning "Not publishing $label and older releases: the site would exceed $MaximumSiteSizeMB MB (GitHub Pages sites are limited to 1 GB)."
        break
    }

    $siteSize += $size
    $releases += [pscustomobject]@{
        Label         = $label
        Slug          = "v$($candidate.Version)"
        HtmlDirectory = $htmlDirectory
        SizeMB        = [math]::Round($size / 1MB)
    }
}

foreach ($release in $releases) {
    $versionDirectory = Join-Path $OutputDirectory $release.Slug
    Copy-DirectoryContent -SourceDirectory $release.HtmlDirectory -DestinationDirectory $versionDirectory
    Write-VersionManifest -Path (Join-Path $versionDirectory "versions.json") -Releases $releases -RelativePrefix "../"
}

$latestDirectory = Join-Path $OutputDirectory "latest"
Write-LatestRedirect -SourceDirectory $releases[0].HtmlDirectory -LatestDirectory $latestDirectory -Release $releases[0]
Write-VersionManifest -Path (Join-Path $latestDirectory "versions.json") -Releases $releases -RelativePrefix "../"
Write-VersionManifest -Path (Join-Path $OutputDirectory "versions.json") -Releases $releases -RelativePrefix ""

if (Test-Path -LiteralPath $WarningReportPath) {
    Copy-Item -LiteralPath $WarningReportPath -Destination (Join-Path $OutputDirectory "doxygen-warnings-report.md") -Force
}

$indexHtml = @"
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="refresh" content="0; url=latest/">
  <title>iLLD_TC4x Documentation</title>
  <link rel="canonical" href="latest/">
</head>
<body>
  <p><a href="latest/">Open the latest iLLD_TC4x documentation.</a></p>
</body>
</html>
"@

Set-Content -LiteralPath (Join-Path $OutputDirectory "index.html") -Value $indexHtml -Encoding utf8
New-Item -ItemType File -Force -Path (Join-Path $OutputDirectory ".nojekyll") | Out-Null

Write-Host "Prepared GitHub Pages artifact at $OutputDirectory ($([math]::Round($siteSize / 1MB)) MB)"
foreach ($release in $releases) {
    Write-Host "  $($release.Slug)/ ($($release.SizeMB) MB)"
}
Write-Host "  latest/ redirects to $($releases[0].Slug)/"
