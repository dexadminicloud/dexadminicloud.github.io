<#
.SYNOPSIS
Publishes the GitHub Pages user site that serves the short launcher URL, then smoke-tests it.

.DESCRIPTION
Run from this folder on a machine with git and gh, where you are logged in to github.com (gh auth login):
    powershell -NoProfile -ExecutionPolicy Bypass -File .\publish-pages.ps1

Steps: check prerequisites (stub is ASCII, parses, and its pinned raw bootstrap URL is live) -> git init/commit ->
create the public repo <owner>/<owner>.github.io (or reuse an existing one) and push main -> enable Pages from
main / (root), or fix the source if it differs -> wait for the build -> run the exact user command
"irm <owner>.github.io/1epstoolkit" in Windows PowerShell 5.1 (and PowerShell 7 if installed) and compare the result
with the committed stub -> print the one-liner. Nothing is executed with iex. Safe to re-run.

.PARAMETER WaitMinutes
How long to wait for the live site to serve the new stub. GitHub Pages caches pages for up to 10 minutes,
so after an update the old stub can be served for a while.
#>
[CmdletBinding()]
param(
    [string]$Owner = 'dexadminicloud',
    [string]$Repo,
    [string]$Path = '1epstoolkit',
    [int]$WaitMinutes = 15,
    [switch]$SkipSmokeTest,
    # Testing only: site base URL used by the smoke test instead of "<owner>.github.io".
    [string]$SiteBase
)

$ErrorActionPreference = 'Continue'   # git/gh write progress to stderr; $LASTEXITCODE is checked explicitly
$ProgressPreference = 'SilentlyContinue'
$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
Set-Location -LiteralPath $root
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Step([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Fail([string]$Text) { Write-Host "ERROR: $Text" -ForegroundColor Red; exit 1 }
function Invoke-Native {
    param([Parameter(Mandatory)][string]$Exe, [Parameter(ValueFromRemainingArguments)][string[]]$Rest)
    & $Exe @Rest
    if ($LASTEXITCODE -ne 0) { Fail "$Exe $($Rest -join ' ') failed (exit $LASTEXITCODE)" }
}

if (-not $Repo) { $Repo = "$Owner.github.io" }
$fullName = "$Owner/$Repo"
$siteHost = "$Owner.github.io".ToLowerInvariant()
$oneLiner = "irm $siteHost/$Path | iex"
$userUrl  = if ($SiteBase) { "$($SiteBase.TrimEnd('/'))/$Path" } else { "$siteHost/$Path" }
if ($Repo -ne "$Owner.github.io") { Write-Host "WARNING: '$Repo' is not a user/org site repo; the site will be at $siteHost/$Repo/ instead." -ForegroundColor Yellow }

# ---------------------------------------------------------------- prerequisites
Step 'Checking prerequisites'
foreach ($tool in 'git', 'gh') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool is not installed or not on PATH." }
}
& gh auth status -h github.com
if ($LASTEXITCODE -ne 0) { Fail 'Not logged in to github.com. Run: gh auth login -h github.com' }

$stubFile = Join-Path $root "$Path\index.html"
foreach ($f in $stubFile, (Join-Path $root '.nojekyll'), (Join-Path $root '.gitattributes')) {
    if (-not (Test-Path -LiteralPath $f)) { Fail "Missing $f. Run this from the Pages repo folder." }
}
$bytes = [IO.File]::ReadAllBytes($stubFile)
if ($bytes | Where-Object { $_ -gt 127 }) { Fail "$Path\index.html must be pure ASCII (no BOM, no special characters)." }
$stub = [Text.Encoding]::ASCII.GetString($bytes)
$err = $null; [void][Management.Automation.Language.Parser]::ParseInput($stub, [ref]$null, [ref]$err)
if ($err.Count) { Fail "$Path\index.html does not parse: $($err[0].Message)" }
$pins = [regex]::Matches($stub, 'https://raw\.githubusercontent\.com/[^''"\s]+')
if ($pins.Count -ne 1) { Fail "$Path\index.html must contain exactly one raw.githubusercontent.com URL (found $($pins.Count))." }
$pin = $pins[0].Value
Write-Host "Stub pins: $pin"
try {
    $boot = Invoke-RestMethod -Uri $pin -UseBasicParsing -ErrorAction Stop
    $err = $null; [void][Management.Automation.Language.Parser]::ParseInput([string]$boot, [ref]$null, [ref]$err)
    if ($err.Count -or [string]$boot -notmatch 'Start-PS1ELauncher') { Fail "The pinned bootstrap at $pin is not the launcher (or does not parse)." }
    Write-Host 'Pinned launcher bootstrap is live and parses.'
} catch { Fail "Pinned bootstrap is not reachable: $pin ($($_.Exception.Message)). Publish the launcher tag first." }

# ---------------------------------------------------------------- git commit
Step 'Preparing local git repository'
if (-not (Test-Path -LiteralPath (Join-Path $root '.git'))) { Invoke-Native git -c init.defaultBranch=main init -q }
Invoke-Native git config core.autocrlf false
Invoke-Native git config core.safecrlf false
$name = (& git config user.name); $email = (& git config user.email)
if (-not $name -or -not $email) {
    $login = (& gh api user --jq .login); $id = (& gh api user --jq .id)
    if (-not $login) { Fail 'Could not read the GitHub user from gh to set the git identity.' }
    if (-not $name)  { Invoke-Native git config user.name $login }
    if (-not $email) { Invoke-Native git config user.email "$id+$login@users.noreply.github.com" }
    Write-Host "Set the repo-local git identity to $login (GitHub noreply email)."
}
Invoke-Native git add -A
$pending = & git status --porcelain
& git rev-parse --verify --quiet HEAD *> $null
$hasCommit = ($LASTEXITCODE -eq 0)
$tagName = if ($pin -match '/([^/]+)/bootstrap\.ps1$') { $Matches[1] } else { 'unknown' }
if ($pending -or -not $hasCommit) {
    $msg = if ($hasCommit) { "Update short URL site (stub -> $tagName)" } else { "Short URL stub for ps1etoolkit launcher ($tagName)" }
    Invoke-Native git commit -m $msg -m 'Co-authored-by: Copilot App <223556219+Copilot@users.noreply.github.com>'
} else { Write-Host 'Nothing new to commit.' }
Invoke-Native git branch -M main
$head = (& git rev-parse HEAD).Trim()

# ---------------------------------------------------------------- GitHub repo + push
Step "Publishing to github.com/$fullName"
& gh repo view $fullName --json name *> $null
$repoExists = ($LASTEXITCODE -eq 0)
$remoteUrl = (& git remote get-url origin 2>$null)
if (-not $repoExists) {
    if ($remoteUrl) { Invoke-Native git remote remove origin }
    Invoke-Native gh repo create $fullName --public --description 'Short URL for the ps1etoolkit launcher (GitHub Pages)' --source . --remote origin --push
} else {
    Write-Host 'Repo already exists. Pushing to it.'
    $url = "https://github.com/$fullName.git"
    if (-not $remoteUrl) { Invoke-Native git remote add origin $url }
    elseif ($remoteUrl -notmatch [regex]::Escape($fullName)) { Fail "origin points to $remoteUrl, not $fullName. Fix it with: git remote set-url origin $url" }
    Invoke-Native git push -u origin main
}
$visibility = (& gh repo view $fullName --json visibility --jq .visibility)
if ($visibility -ne 'PUBLIC') { Fail "Repo visibility is '$visibility'. It must be PUBLIC (gh repo edit $fullName --visibility public --accept-visibility-change-consequences)." }

# ---------------------------------------------------------------- GitHub Pages
Step 'Configuring GitHub Pages (main, /)'
$pagesArgs = @('-f', 'build_type=legacy', '-f', 'source[branch]=main', '-f', 'source[path]=/')
function Get-PagesSource {
    $b = (& gh api "repos/$fullName/pages" --jq .source.branch 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    $p = (& gh api "repos/$fullName/pages" --jq .source.path 2>$null)
    return "$b $p".Trim()
}
$src = Get-PagesSource
$justEnabled = $false
if (-not $src) {
    & gh api -X POST "repos/$fullName/pages" @pagesArgs *> $null
    if ($LASTEXITCODE -ne 0) {
        Start-Sleep -Seconds 3   # user-site repos can get Pages enabled automatically on first push (409)
        $src = Get-PagesSource
        if (-not $src) { Fail "Could not enable Pages. Enable it in https://github.com/$fullName/settings/pages (Deploy from a branch: main, / (root))." }
    } else { Write-Host 'Pages enabled from main / (root).'; $justEnabled = $true }
    $src = Get-PagesSource
}
if ($src -ne 'main /') {
    Write-Host "Pages source is '$src'. Changing it to 'main /'."
    & gh api -X PUT "repos/$fullName/pages" @pagesArgs *> $null
    if ($LASTEXITCODE -ne 0) { Fail "Could not set the Pages source. Set it in https://github.com/$fullName/settings/pages (main, / (root))." }
} elseif (-not $justEnabled) { Write-Host 'Pages already serves main / (root).' }

$deadline = (Get-Date).AddMinutes($WaitMinutes)
$status = $null
while ((Get-Date) -lt $deadline) {
    $status = (& gh api "repos/$fullName/pages" --jq .status 2>$null)
    if ($status -eq 'built') { break }
    if ($status -eq 'errored') { Fail "Pages build failed. See https://github.com/$fullName/actions" }
    Write-Host "  Pages status: '$status' - waiting..."
    Start-Sleep -Seconds 15
}
Write-Host "Pages status: $status"

# ---------------------------------------------------------------- live smoke test
if (-not $SkipSmokeTest) {
    Step "Smoke test: irm $userUrl"
    $engines = @('powershell.exe')
    if (Get-Command pwsh -ErrorAction SilentlyContinue) { $engines += 'pwsh' }
    $tmp = Join-Path $root '.publish-tmp'
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $ok = $false
        while (-not $ok) {
            $ok = $true
            foreach ($exe in $engines) {
                # Driver file, not -Command: some endpoint protection blocks irm one-liners on a command line.
                $out = Join-Path $tmp "$exe.txt"; $drv = Join-Path $tmp "$exe.ps1"
                Remove-Item $out -ErrorAction SilentlyContinue
                [IO.File]::WriteAllText($drv, "try { `$r = Invoke-RestMethod '$userUrl'; [IO.File]::WriteAllText('$out', [string]`$r) } catch { }", (New-Object Text.UTF8Encoding($true)))
                & $exe -NoProfile -ExecutionPolicy Bypass -File $drv *> $null
                $got = if (Test-Path $out) { [IO.File]::ReadAllText($out) } else { '' }
                if ($got -eq $stub) { Write-Host "  OK  $exe gets the committed stub" -ForegroundColor Green }
                else { $ok = $false; Write-Host "  ..  $exe does not get the new stub yet ($($got.Length) chars)" }
            }
            if (-not $ok) {
                if ((Get-Date) -gt $deadline) { Fail "The site did not serve the committed stub within $WaitMinutes minutes. Pages caches for up to 10 minutes; re-run later to re-check." }
                Start-Sleep -Seconds 20
            }
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`nPublished $fullName ($head), stub -> $tagName." -ForegroundColor Green
Write-Host "Site: https://$siteHost/"
Write-Host "`nUser one-liner (paste in PowerShell):" -ForegroundColor Cyan
Write-Host "  $oneLiner" -ForegroundColor Yellow
