<#
.SYNOPSIS
Offline test of the short-URL stub against a local server that emulates GitHub Pages.

.DESCRIPTION
The mock reproduces what GitHub Pages does for dexadminicloud.github.io/1epstoolkit:
  http://host/1epstoolkit  -301->  https://host/1epstoolkit  -301->  https://host/1epstoolkit/  -> index.html (text/html; charset=utf-8)
"http" and "https" are two local ports. Extensionless files are served as application/octet-stream, like Pages.
The stub's raw.githubusercontent.com URL is rewritten to a mock bootstrap so nothing real runs.
Runs every check in Windows PowerShell 5.1, and in PowerShell 7 if installed. Use -Live to also check the
published site with the exact user command (download and parse only, nothing is executed).
#>
[CmdletBinding()]
param([int]$Port = 18780, [switch]$Live)

$ErrorActionPreference = 'Stop'
$repo = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { Split-Path -Parent (Get-Location).Path }
$stubPath = Join-Path $repo '1epstoolkit\index.html'
Set-Location -LiteralPath $repo   # child processes cannot start from some working directories (e.g. \\?\ paths)
$script:fail = 0
function Check([bool]$Ok, [string]$Name) {
    if ($Ok) { Write-Host "PASS  $Name" -ForegroundColor Green } else { Write-Host "FAIL  $Name" -ForegroundColor Red; $script:fail++ }
}

# ---------------------------------------------------------------- static checks on the real stub
$bytes = [IO.File]::ReadAllBytes($stubPath)
Check (-not ($bytes | Where-Object { $_ -gt 127 })) 'stub is pure ASCII (so no BOM)'
$stub = [Text.Encoding]::ASCII.GetString($bytes)
$err = $null; [void][Management.Automation.Language.Parser]::ParseInput($stub, [ref]$null, [ref]$err)
Check ($err.Count -eq 0) 'stub parses as PowerShell'
$rawUrls = [regex]::Matches($stub, 'https://raw\.githubusercontent\.com/[^''"\s]+')
Check ($rawUrls.Count -eq 1) 'stub has exactly one raw URL (single place to bump)'
Check ($rawUrls.Count -ge 1 -and $rawUrls[0].Value -match '/v\d+\.\d+\.\d+/bootstrap\.ps1$') "stub pins a version tag: $($rawUrls | Select-Object -First 1)"

# ---------------------------------------------------------------- build the mock site
$work = Join-Path ([IO.Path]::GetTempPath()) ("pages-mock-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$site = Join-Path $work 'site'
Copy-Item -LiteralPath $repo -Destination $site -Recurse
$mockStub = $stub.Replace($rawUrls[0].Value, "http://localhost:$($Port + 1)/raw/bootstrap.ps1")
[IO.File]::WriteAllText((Join-Path $site '1epstoolkit\index.html'), $mockStub, (New-Object Text.UTF8Encoding($false)))
New-Item -ItemType Directory (Join-Path $site 'raw') -Force | Out-Null
$mockBoot = "function Start-MockLauncher { `"MOCK-BOOTSTRAP-RAN tls12=`$(([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) -ne 0)`" }`nStart-MockLauncher`n"
[IO.File]::WriteAllText((Join-Path $site 'raw\bootstrap.ps1'), $mockBoot, (New-Object Text.UTF8Encoding($false)))
# Extensionless copy, to show how the rejected alternative layout behaves.
[IO.File]::WriteAllText((Join-Path $site 'stub-extensionless'), $mockStub, (New-Object Text.UTF8Encoding($false)))

$server = Start-Job -ArgumentList $Port, $site -ScriptBlock {
    param($Port, $Site)
    $http = $Port; $https = $Port + 1
    $l = New-Object Net.HttpListener
    $l.Prefixes.Add("http://localhost:$http/"); $l.Prefixes.Add("http://localhost:$https/"); $l.Start()
    while ($l.IsListening) {
        $c = $l.GetContext(); $req = $c.Request; $res = $c.Response
        $path = $req.Url.AbsolutePath
        if ($path -eq '/__stop') { $res.Close(); $l.Stop(); break }
        $res.Headers.Add('Server', 'GitHub.com')
        if ($req.Url.Port -eq $http) {                      # emulate http -> https upgrade
            $res.StatusCode = 301; $res.ContentType = 'text/html'
            $res.RedirectLocation = "http://localhost:$https$path"; $res.Close(); continue
        }
        $local = Join-Path $Site ($path.TrimStart('/') -replace '/', '\')
        if ((Test-Path -LiteralPath $local -PathType Container) -and -not $path.EndsWith('/')) {
            $res.StatusCode = 301; $res.ContentType = 'text/html'
            $res.RedirectLocation = "http://localhost:$https$path/"; $res.Close(); continue
        }
        if (Test-Path -LiteralPath $local -PathType Container) { $local = Join-Path $local 'index.html' }
        if (Test-Path -LiteralPath $local -PathType Leaf) {
            $ext = [IO.Path]::GetExtension($local)
            $res.ContentType = switch ($ext) {
                '.html' { 'text/html; charset=utf-8' }
                '.ps1'  { 'text/plain; charset=utf-8' }      # what raw.githubusercontent.com sends
                '.json' { 'application/json; charset=utf-8' }
                default { 'application/octet-stream' }
            }
            $b = [IO.File]::ReadAllBytes($local); $res.OutputStream.Write($b, 0, $b.Length)
        } else { $res.StatusCode = 404; $res.ContentType = 'text/html; charset=utf-8' }
        $res.Close()
    }
}

try {
    $deadline = (Get-Date).AddSeconds(15)
    do { Start-Sleep -Milliseconds 300; try { $null = Invoke-WebRequest "http://localhost:$($Port + 1)/index.html" -UseBasicParsing -TimeoutSec 2; $up = $true } catch { $up = $false } } until ($up -or (Get-Date) -gt $deadline)
    Check $up 'mock Pages server started'

    $engines = @(@{ Name = 'PS5.1'; Exe = 'powershell.exe' })
    if (Get-Command pwsh -ErrorAction SilentlyContinue) { $engines += @{ Name = 'PS7'; Exe = 'pwsh' } }
    # Commands go through a driver file: endpoint protection may block "irm | iex" on a process command line.
    $script:drv = 0
    function Invoke-Engine([string]$Exe, [string]$Code) {
        $script:drv++; $f = Join-Path $work "driver$script:drv.ps1"
        [IO.File]::WriteAllText($f, $Code, (New-Object Text.UTF8Encoding($true)))
        (& $Exe -NoProfile -ExecutionPolicy Bypass -File $f 2>&1 | Out-String).Trim()
    }
    foreach ($e in $engines) {
        $n = $e.Name
        # Restrict TLS to 1.0 first, so the stub's TLS 1.2 line is proven to work.
        $out = Invoke-Engine $e.Exe "[Net.ServicePointManager]::SecurityProtocol = 'Tls'; irm http://localhost:$Port/1epstoolkit | iex"
        Check ($out -match 'MOCK-BOOTSTRAP-RAN tls12=True') "${n}: irm <http>/1epstoolkit | iex follows both 301s and runs the bootstrap (TLS 1.2 enabled)"
        if ($out -notmatch 'MOCK-BOOTSTRAP-RAN') { Write-Host $out }

        $out = Invoke-Engine $e.Exe "irm http://localhost:$Port/1epstoolkit/ | iex"
        Check ($out -match 'MOCK-BOOTSTRAP-RAN') "${n}: trailing-slash form also works"

        $out = Invoke-Engine $e.Exe "`$r = irm http://localhost:$Port/1epstoolkit; `$r.GetType().FullName"
        Check ($out -eq 'System.String') "${n}: irm returns System.String for text/html (got $out)"

        $out = Invoke-Engine $e.Exe "try { `$r = irm http://localhost:$Port/stub-extensionless; `$r.GetType().FullName } catch { 'ERR ' + `$_.Exception.Message }"
        Write-Host "INFO  ${n}: extensionless file (application/octet-stream) returns: $out"
    }

    if ($Live) {
        $liveFile = Join-Path $work 'pages-live.txt'
        foreach ($e in $engines) {
            Remove-Item $liveFile -ErrorAction SilentlyContinue
            $out = Invoke-Engine $e.Exe "`$r = irm dexadminicloud.github.io/1epstoolkit; [IO.File]::WriteAllText('$liveFile', `$r); `$r.GetType().FullName"
            $got = Get-Content $liveFile -Raw -ErrorAction SilentlyContinue
            Check ($out -eq 'System.String' -and $got -eq $stub) "$($e.Name): LIVE irm dexadminicloud.github.io/1epstoolkit returns the committed stub"
        }
        $boot = Invoke-RestMethod $rawUrls[0].Value
        $err = $null; [void][Management.Automation.Language.Parser]::ParseInput($boot, [ref]$null, [ref]$err)
        Check ($boot -match 'Start-PS1ELauncher' -and $err.Count -eq 0) 'LIVE pinned raw bootstrap.ps1 downloads and parses (not executed)'
    }
} finally {
    try { $null = Invoke-WebRequest "http://localhost:$Port/__stop" -UseBasicParsing -TimeoutSec 3 } catch { }
    Wait-Job $server -Timeout 5 | Out-Null; Remove-Job $server -Force
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:fail) { Write-Host "`n$script:fail check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll checks passed." -ForegroundColor Green
exit 0
