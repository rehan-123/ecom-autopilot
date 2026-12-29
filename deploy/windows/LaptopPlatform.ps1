#Requires -Version 5.1
<#
.SYNOPSIS
    One-click setup, start and stop for the refurbished laptop platform. No admin rights needed.

.DESCRIPTION
    -Mode Setup (default) does everything, in order, and is safe to run again:
      1. Checks the device and warns on a company-managed laptop.
      2. Finds Python 3.12+ and Node 20.19+, or installs them for this user only
         (installers are verified: Python by its publisher signature, Node by SHA-256).
      3. Unpacks the code zip into InstallDir\app (an existing database, pricing policy
         and import records are carried over; the old code is kept as a backup).
      4. Creates a private Python environment and installs the app.
      5. Creates the login-signing secret (once) and asks for your pricing numbers (once).
      6. Creates the database and your owner login (once).
      7. Imports the price and supplier CSVs (each file only once).
      8. Builds nothing on the internet: starts the backend and the screens on this
         computer only (127.0.0.1) and opens the browser.
    -Mode Start   starts the platform again after a restart.
    -Mode Stop    stops it.

    Everything lives under InstallDir. Nothing is written elsewhere except Python's
    per-user install folder (only if Python had to be installed).

.EXAMPLE
    Double-click Setup-LaptopPlatform.cmd, or:
    powershell -ExecutionPolicy Bypass -File .\LaptopPlatform.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('Setup', 'Start', 'Stop')]
    [string]$Mode = 'Setup',
    [string]$InstallDir,
    [string]$ZipPath,
    [string]$PricesCsv,
    [string]$LeadsCsv,
    [string]$OwnerUsername,
    # Pre-filled policy YAML (skips the questions). For scripted runs.
    [string]$PolicyFile,
    [switch]$AllowManagedDevice,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is far slower with the progress bar
$onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows

# Paths that external programs see must use this OS's separator.
function PathOf { return [IO.Path]::Combine([string[]]$args) }

# Office networks: allow TLS 1.2 and let the company proxy see your Windows login.
if ($onWindows) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        if ([Net.WebRequest]::DefaultWebProxy) { [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials }
    } catch { Write-Verbose "Proxy setup skipped: $_" }
}

$PythonVersion = '3.12.8'
$NodeVersion = '22.12.0'
$ApiPort = 8000
$UiPort = 5173

if (-not $InstallDir) { $InstallDir = Join-Path $HOME 'LaptopBusiness' }
$AppDir = Join-Path $InstallDir 'app'
$ToolsDir = Join-Path $InstallDir 'tools'
$LogDir = Join-Path $InstallDir 'logs'
$RunDir = Join-Path $InstallDir 'run'
$SecretFile = PathOf $InstallDir 'secrets' 'laptop_auth_secret.txt'
$Downloads = Join-Path $HOME 'Downloads'
# Installers are downloaded here, not to %TEMP%: on some machines %TEMP% is an 8.3 short
# path (C:\Users\FIRST~1.LAS\...) that Windows PowerShell's Remove-Item cannot resolve.
$DownloadDir = Join-Path $InstallDir 'downloads'

function Step([string]$Text) { Write-Host ''; Write-Host "==> $Text" -ForegroundColor Cyan }
function Info([string]$Text) { Write-Host "    $Text" }
function Fail([string]$Text) { throw $Text }

function Get-VenvPython {
    if ($onWindows) { return (PathOf $InstallDir 'venv' 'Scripts' 'python.exe') }
    return (PathOf $InstallDir 'venv' 'bin' 'python')
}

# ---------------------------------------------------------------- device check

function Test-ManagedDevice {
    if (-not $onWindows) { return $null }
    $reasons = @()
    try {
        $ds = (& dsregcmd.exe /status) -join "`n"
        if ($ds -match 'AzureAdJoined\s*:\s*YES') { $reasons += 'joined to an organisation (Entra ID)' }
        if ($ds -match 'DomainJoined\s*:\s*YES') { $reasons += 'joined to a company domain' }
    } catch { }
    try {
        $mdm = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction Stop | Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).ProviderID })
        if ($mdm.Count -gt 0) { $reasons += 'enrolled in company device management (MDM)' }
    } catch { }
    return $reasons
}

function Confirm-Device {
    $reasons = Test-ManagedDevice
    if (-not $reasons -or $reasons.Count -eq 0) { return }
    Write-Host ''
    Write-Host 'This computer looks company-managed:' -ForegroundColor Yellow
    foreach ($r in $reasons) { Write-Host "  - $r" -ForegroundColor Yellow }
    Write-Host 'Installing software and keeping your business data here may break company policy,' -ForegroundColor Yellow
    Write-Host 'and the company can usually see or wipe it. A personal computer is the safe place.' -ForegroundColor Yellow
    if ($AllowManagedDevice) { Info 'Continuing because -AllowManagedDevice was given.'; return }
    $answer = Read-Host 'Type CONTINUE to install here anyway, or press Enter to stop'
    if ($answer -ne 'CONTINUE') { Fail 'Stopped. Nothing was installed.' }
}

# ---------------------------------------------------------------- Python and Node

function Remove-Quietly([string]$Path) {
    if ($Path) { Remove-Item -LiteralPath $Path -Force -Recurse -ErrorAction SilentlyContinue }
}

# A blocked download often "succeeds" with a web page from the company filter. Check the
# first bytes (MZ for .exe, PK for .zip) and say plainly what came back.
function Assert-FileKind([string]$Path, [byte[]]$Magic, [string]$What, [string]$Url, [switch]$Keep) {
    $item = Get-Item -LiteralPath $Path
    $head = New-Object byte[] 200
    $fs = [IO.File]::OpenRead($item.FullName)
    try { $n = $fs.Read($head, 0, $head.Length) } finally { $fs.Dispose() }
    $ok = $n -ge $Magic.Length
    for ($i = 0; $ok -and $i -lt $Magic.Length; $i++) { if ($head[$i] -ne $Magic[$i]) { $ok = $false } }
    if ($ok) { return }
    $preview = ([Text.Encoding]::ASCII.GetString($head, 0, $n) -replace '[^\x20-\x7E]', ' ').Trim()
    Info "Got $($item.Length) bytes instead, starting with: $preview"
    if (-not $Keep) { Remove-Quietly $item.FullName }
    Fail "The network sent back something other than the $What (the office web filter may be blocking it). Open $Url in Edge; if it downloads, leave it in Downloads and run setup again."
}

# Windows PowerShell 5.1 turns a native program's redirected stderr into errors, which
# 'Stop' would make fatal. Run such calls with 'Continue' and judge them by exit code.
function Invoke-Native([scriptblock]$Block) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Block } finally { $ErrorActionPreference = $saved }
}

function Get-VersionOf([string]$Exe, [string[]]$VersionArgs) {
    try {
        $out = Invoke-Native { & $Exe @VersionArgs 2>$null }
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($out | Where-Object { $_ -is [string] } | Select-Object -First 1)
    } catch { return $null }
}

function Find-Python {
    $candidates = @()
    $own = PathOf $ToolsDir 'python312' 'python.exe'
    if (Test-Path $own) { $candidates += $own }
    foreach ($name in @('python3', 'python')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        # The Microsoft Store stub under WindowsApps only opens the Store; skip it.
        if ($cmd -and $cmd.Source -notmatch 'WindowsApps') { $candidates += $cmd.Source }
    }
    if ($onWindows -and (Get-Command py -ErrorAction SilentlyContinue)) {
        foreach ($v in @('-3.13', '-3.12')) {
            $exe = Get-VersionOf 'py' @($v, '-c', 'import sys; print(sys.executable)')
            if ($exe -and (Test-Path $exe)) { $candidates += $exe }
        }
    }
    foreach ($exe in $candidates) {
        # No double quotes here: Windows PowerShell 5.1 strips them from native arguments.
        $ver = Get-VersionOf $exe @('-c', "import sys; print('%d.%d' % sys.version_info[:2])")
        if ($ver -and [version]$ver -ge [version]'3.12') { return $exe }
    }
    return $null
}

function Install-Python {
    if (-not $onWindows) { Fail 'Python 3.12+ not found. Install it with your package manager and run again.' }
    $url = "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-amd64.exe"
    # An installer you saved to Downloads yourself is used first (still signature-checked).
    $manual = Get-ChildItem -LiteralPath $Downloads -Filter 'python-3.1*-amd64*.exe' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^python-3\.1[2-9]\.\d+-amd64( \(\d+\))?\.exe$' } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($manual) {
        $file = $manual.FullName; $own = $false
        Info "Using $($manual.Name) from Downloads."
    } else {
        New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
        $file = Join-Path $DownloadDir "python-$PythonVersion-amd64.exe"; $own = $true
        Info "Downloading Python $PythonVersion (for this user only)..."
        Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
    }
    Assert-FileKind $file ([byte[]](0x4D, 0x5A)) 'Python installer' $url -Keep:(-not $own)
    $sig = Get-AuthenticodeSignature -LiteralPath $file
    $signer = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { 'none' }
    Info "Installer signature: $($sig.Status); signer: $signer"
    if ($sig.Status -ne 'Valid' -or $signer -notmatch 'Python Software Foundation') {
        if ($own) { Remove-Quietly $file }
        Fail "The Python installer's signature did not verify ($($sig.Status): $($sig.StatusMessage)). Not installing."
    }
    $target = Join-Path $ToolsDir 'python312'
    $installArgs = @('/quiet', 'InstallAllUsers=0', 'PrependPath=0', 'Include_launcher=0', 'Include_test=0', 'Shortcuts=0', "TargetDir=`"$target`"")
    $p = Start-Process -FilePath $file -ArgumentList $installArgs -Wait -PassThru
    if ($own) { Remove-Quietly $file }
    if ($p.ExitCode -ne 0) { Fail "Python installer exited with code $($p.ExitCode)." }
    if (-not (Test-Path (Join-Path $target 'python.exe'))) { Fail "Python installer finished but $target\python.exe is missing (a company policy may have blocked it)." }
    return (Join-Path $target 'python.exe')
}

function Find-Node {
    $own = Get-ChildItem -Path $ToolsDir -Directory -Filter 'node-v*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    $candidates = @()
    if ($own) { $candidates += (Join-Path $own.FullName 'node.exe') }
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    foreach ($exe in $candidates) {
        if (-not (Test-Path $exe)) { continue }
        $ver = Get-VersionOf $exe @('-v')
        if ($ver -and [version]($ver.TrimStart('v')) -ge [version]'20.19') { return $exe }
    }
    return $null
}

function Install-Node {
    if (-not $onWindows) { Fail 'Node 20.19+ not found. Install it with your package manager and run again.' }
    # A Node zip you saved to Downloads yourself is used first (still SHA-256 checked).
    $manual = Get-ChildItem -LiteralPath $Downloads -Filter 'node-v*-win-x64*.zip' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^node-v(2[2-9]|[3-9]\d)\.\d+\.\d+-win-x64( \(\d+\))?\.zip$' } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($manual) {
        $name = $manual.BaseName -replace ' \(\d+\)$', ''; $zip = $manual.FullName; $own = $false
        Info "Using $($manual.Name) from Downloads."
    } else {
        $name = "node-v$NodeVersion-win-x64"; $own = $true
        New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
        $zip = Join-Path $DownloadDir "$name.zip"
    }
    $base = 'https://nodejs.org/dist/' + ($name -replace '-win-x64$', '' -replace '^node-', '')
    if ($own) {
        Info "Downloading Node $NodeVersion (portable, no install)..."
        Invoke-WebRequest -Uri "$base/$name.zip" -OutFile $zip -UseBasicParsing
    }
    Assert-FileKind $zip ([byte[]](0x50, 0x4B)) 'Node zip' "$base/$name.zip" -Keep:(-not $own)
    $sums = $null
    try { $sums = (Invoke-WebRequest -Uri "$base/SHASUMS256.txt" -UseBasicParsing).Content } catch { Info "Could not fetch $base/SHASUMS256.txt: $($_.Exception.Message)" }
    if ($sums -is [byte[]]) { $sums = [Text.Encoding]::UTF8.GetString($sums) }
    $savedSums = Join-Path $Downloads 'SHASUMS256.txt'
    if (-not $sums -and (Test-Path -LiteralPath $savedSums)) { $sums = Get-Content -LiteralPath $savedSums -Raw }
    if (-not $sums) { Fail "Could not get Node's checksum list. Open $base/SHASUMS256.txt in Edge, save it to Downloads, and run setup again." }
    $expected = ($sums -split "`n" | Where-Object { $_ -match " $([regex]::Escape("$name.zip"))\s*$" } | ForEach-Object { ($_ -split '\s+')[0] }) | Select-Object -First 1
    $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if (-not $expected -or $actual -ne $expected.ToLowerInvariant()) {
        if ($own) { Remove-Quietly $zip }
        Fail 'Node download failed its SHA-256 check. Not installing.'
    }
    Expand-Archive -LiteralPath $zip -DestinationPath $ToolsDir -Force
    if ($own) { Remove-Quietly $zip }
    return (Join-Path (Join-Path $ToolsDir $name) 'node.exe')
}

function Get-NpmFor([string]$NodeExe) {
    $dir = Split-Path -Parent $NodeExe
    foreach ($n in @('npm.cmd', 'npm')) { $p = Join-Path $dir $n; if (Test-Path $p) { return $p } }
    $cmd = Get-Command npm -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    Fail 'npm not found next to Node.'
}

# ---------------------------------------------------------------- app files

function Find-Zip {
    if ($ZipPath) { if (Test-Path $ZipPath) { return (Resolve-Path $ZipPath).Path }; Fail "Zip not found: $ZipPath" }
    $hit = Get-ChildItem -Path $Downloads -Filter 'ecom-autopilot-laptop-platform*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    if (Test-Path (Join-Path $AppDir 'pyproject.toml')) { return $null }   # already unpacked, nothing new
    Fail "No ecom-autopilot-laptop-platform zip in $Downloads. Pass -ZipPath."
}

function Expand-App([string]$Zip) {
    $marker = Join-Path $InstallDir 'app.zip.sha256'
    $hash = (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash
    if ((Test-Path $marker) -and ((Get-Content $marker -Raw).Trim() -eq $hash) -and (Test-Path $AppDir)) {
        Info 'Code is already up to date.'
        return
    }
    $staging = Join-Path $InstallDir ('staging-' + (Get-Date -Format 'yyyyMMddHHmmss'))
    Expand-Archive -LiteralPath $Zip -DestinationPath $staging -Force
    $newApp = Join-Path $staging 'ecom-autopilot'
    if (-not (Test-Path (Join-Path $newApp 'pyproject.toml'))) { Fail 'The zip does not contain the ecom-autopilot project.' }
    if (Test-Path $AppDir) {
        Stop-Platform -Quiet
        $backup = Join-Path $InstallDir ('app-backup-' + (Get-Date -Format 'yyyyMMddHHmmss'))
        Move-Item -Path $AppDir -Destination $backup
        Info "Previous code kept at $backup"
        # Carry over everything that is yours, not the code's.
        $keep = @(@('data', 'ecom_autopilot.db'), @('data', 'ecom_autopilot.db-wal'), @('data', 'ecom_autopilot.db-shm'), @('data', 'laptops', 'pricing_policy.yaml'), @('data', '.imports'))
        foreach ($rel in $keep) {
            $src = [IO.Path]::Combine([string[]](@($backup) + $rel))
            if (Test-Path $src) {
                $dst = [IO.Path]::Combine([string[]](@($newApp) + $rel))
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
                Copy-Item -Path $src -Destination $dst -Recurse -Force
            }
        }
    }
    Move-Item -Path $newApp -Destination $AppDir
    Remove-Quietly $staging
    Set-Content -Path $marker -Value $hash
    Info "Code unpacked to $AppDir"
}

# ---------------------------------------------------------------- secret and policy

function Get-OrCreateSecret {
    if (Test-Path $SecretFile) { return (Get-Content $SecretFile -Raw).Trim() }
    $bytes = New-Object byte[] 48
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $secret = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $SecretFile) | Out-Null
    Set-Content -Path $SecretFile -Value $secret -NoNewline
    if ($onWindows) {
        # Only this Windows user can read the secret.
        & icacls.exe $SecretFile /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
    } else {
        & chmod 600 $SecretFile
    }
    Info 'Login-signing secret created.'
    return $secret
}

function Read-Number([string]$Question, [string]$Suggested) {
    while ($true) {
        $answer = Read-Host "$Question [suggested: $Suggested, press Enter to accept]"
        if (-not $answer) { $answer = $Suggested }
        $answer = $answer.Replace(',', '').Replace('Rs', '').Replace('%', '').Trim()
        $n = 0.0
        if ([double]::TryParse($answer, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -ge 0) { return $answer }
        Write-Host '    Please type a number.'
    }
}

function Set-PricingPolicy([string]$Python) {
    $policy = PathOf $AppDir 'data' 'laptops' 'pricing_policy.yaml'
    if ($PolicyFile) { Copy-Item -Path $PolicyFile -Destination $policy -Force }
    Push-Location $AppDir
    try {
        & $Python -m laptops check-policy --policy $policy | Out-Null
        if ($LASTEXITCODE -eq 0) { Info 'Pricing policy is already complete.'; return }
        Write-Host ''
        Write-Host '    Your pricing numbers. The suggestions are only starting points: change any of them.'
        $v = [ordered]@{}
        $v.target_contribution = Read-Number 'Minimum profit you want per laptop (Rs)' '3000'
        $v.refurbishment_cost = Read-Number 'Typical refurbishing spend per laptop (Rs)' '800'
        $v.logistics_cost = Read-Number 'Pickup and delivery cost per laptop (Rs)' '300'
        $v.packaging_cost = Read-Number 'Packaging per laptop (Rs)' '150'
        $v.min_cash_reserve = Read-Number 'Cash you never want to drop below (Rs)' '10000'
        $v.max_observation_age_days = Read-Number 'Ignore prices older than (days)' '45'
        $v.selling_fee_pct = Read-Number 'Marketplace / listing fee (% of price, 0 if you sell direct)' '0'
        $v.payment_fee_pct = Read-Number 'Payment fee (% of price)' '2'
        $v.warranty_reserve_pct = Read-Number 'Warranty reserve (% of price)' '3'
        $v.return_reserve = Read-Number 'Returns reserve per laptop (Rs)' '250'
        $v.listing_to_sale_ratio = Read-Number 'Buyers pay this share of the asking price (0.90 = 90%)' '0.90'
        $v.negotiation_margin_pct = Read-Number 'Open negotiations this % below the maximum' '8'
        $v.rounding_step = Read-Number 'Round buy prices down to the nearest (Rs)' '100'
        $lines = @("# Written by LaptopPlatform.ps1 on $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Edit any value, then change version.", "version: v1-$(Get-Date -Format 'yyyyMMdd')")
        foreach ($k in $v.Keys) { $lines += "${k}: $($v[$k])" }
        Set-Content -Path $policy -Value ($lines -join "`n") -Encoding UTF8
        & $Python -m laptops check-policy --policy $policy
        if ($LASTEXITCODE -ne 0) { Fail 'The pricing policy is still incomplete.' }
    } finally { Pop-Location }
}

# ---------------------------------------------------------------- run

function Test-Url([string]$Url) {
    try { $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3; return ($r.StatusCode -eq 200) } catch { return $false }
}

function Wait-Url([string]$Url, [int]$Seconds, [string]$What) {
    for ($i = 0; $i -lt $Seconds; $i++) { if (Test-Url $Url) { return }; Start-Sleep -Seconds 1 }
    Fail "$What did not start within $Seconds seconds. See the logs in $LogDir."
}

function Start-Background([string]$Name, [string]$Exe, [string[]]$ArgList, [string]$WorkDir) {
    New-Item -ItemType Directory -Force -Path $LogDir, $RunDir | Out-Null
    $params = @{
        FilePath = $Exe; ArgumentList = $ArgList; WorkingDirectory = $WorkDir; PassThru = $true
        RedirectStandardOutput = (Join-Path $LogDir "$Name.log"); RedirectStandardError = (Join-Path $LogDir "$Name.err.log")
    }
    if ($onWindows) { $params.WindowStyle = 'Hidden' }
    $p = Start-Process @params
    Set-Content -Path (Join-Path $RunDir "$Name.pid") -Value $p.Id
}

function Start-Platform {
    $python = Get-VenvPython
    if (-not (Test-Path $python)) { Fail 'Not set up yet. Run with -Mode Setup first.' }
    $env:LAPTOP_AUTH_SECRET = Get-OrCreateSecret
    $env:LAPTOP_PRICING_POLICY = PathOf $AppDir 'data' 'laptops' 'pricing_policy.yaml'
    if (Test-Url "http://127.0.0.1:$ApiPort/api/health") { Info "Backend already running on port $ApiPort." }
    else {
        Start-Background 'api' $python @('-m', 'uvicorn', 'api.app:app', '--host', '127.0.0.1', '--port', "$ApiPort") $AppDir
        Wait-Url "http://127.0.0.1:$ApiPort/api/health" 60 'The backend'
        Info "Backend running on http://127.0.0.1:$ApiPort"
    }
    if (Test-Url "http://127.0.0.1:$UiPort/") { Info "Screens already running on port $UiPort." }
    else {
        $node = Find-Node
        if (-not $node) { Fail 'Node not found. Run with -Mode Setup.' }
        $env:PATH = (Split-Path -Parent $node) + [IO.Path]::PathSeparator + $env:PATH
        $npm = Get-NpmFor $node
        Start-Background 'ui' $npm @('run', 'dev', '--', '--host', '127.0.0.1', '--port', "$UiPort", '--strictPort') (Join-Path $AppDir 'frontend')
        Wait-Url "http://127.0.0.1:$UiPort/" 90 'The screens'
        Info "Screens running on http://127.0.0.1:$UiPort"
    }
    if (-not $NoBrowser) { Start-Process "http://127.0.0.1:$UiPort/laptops" }
}

function Stop-Tree([int]$ProcessId) {
    # macOS and Linux: stop children first (npm -> sh -> node), then the parent.
    $children = @(& pgrep -P $ProcessId 2>$null)
    foreach ($child in $children) { if ($child) { Stop-Tree ([int]$child) } }
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
}

function Stop-Platform([switch]$Quiet) {
    foreach ($name in @('ui', 'api')) {
        $pidFile = Join-Path $RunDir "$name.pid"
        if (-not (Test-Path $pidFile)) { continue }
        $procId = [int](Get-Content $pidFile -Raw)
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($proc) {
            # Kill the whole tree: npm starts vite as a child process.
            if ($onWindows) { & taskkill.exe /PID $procId /T /F | Out-Null }
            else { Stop-Tree $procId }
            if (-not $Quiet) { Info "Stopped $name (process $procId)." }
        }
        Remove-Quietly $pidFile
    }
}

# ---------------------------------------------------------------- main

New-Item -ItemType Directory -Force -Path $InstallDir, $LogDir | Out-Null
$transcript = Join-Path $LogDir ("$Mode-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
Start-Transcript -Path $transcript | Out-Null
try {
    switch ($Mode) {
        'Stop' { Stop-Platform; break }
        'Start' { Start-Platform; break }
        'Setup' {
            Step '1/8 Checking this computer'
            Confirm-Device
            Step '2/8 Python and Node'
            $python = Find-Python
            if (-not $python) { $python = Install-Python }
            Info "Python: $python"
            $node = Find-Node
            if (-not $node) { $node = Install-Node }
            Info "Node: $node"

            Step '3/8 Code'
            $zip = Find-Zip
            if ($zip) { Expand-App $zip }

            Step '4/8 Python environment'
            $venvPython = Get-VenvPython
            if (-not (Test-Path $venvPython)) { & $python -m venv (Join-Path $InstallDir 'venv'); if ($LASTEXITCODE -ne 0) { Fail 'Could not create the Python environment.' } }
            & $venvPython -m pip install --disable-pip-version-check --quiet -e "$AppDir[api]"
            if ($LASTEXITCODE -ne 0) { Fail 'Installing the app failed. A company proxy may be blocking pypi.org.' }
            Info 'App installed.'

            Step '5/8 Secret and pricing policy'
            $env:LAPTOP_AUTH_SECRET = Get-OrCreateSecret
            Set-PricingPolicy $venvPython

            Step '6/8 Database and your login'
            Push-Location $AppDir
            try {
                & $venvPython main.py init-db | Out-Null
                if ($LASTEXITCODE -ne 0) { Fail 'Database setup failed.' }
                if (-not $OwnerUsername) { $OwnerUsername = Read-Host 'Owner username [rehan]'; if (-not $OwnerUsername) { $OwnerUsername = 'rehan' } }
                $userMarker = Join-Path $InstallDir "user-$($OwnerUsername.ToLowerInvariant()).done"
                if (Test-Path $userMarker) { Info "Login '$OwnerUsername' already exists." }
                else {
                    if ($env:LAPTOP_SETUP_PASSWORD) { $plain = $env:LAPTOP_SETUP_PASSWORD }
                    else {
                        while ($true) {
                            $p1 = Read-Host 'Choose a password (10+ characters)' -AsSecureString
                            $p2 = Read-Host 'Type it again' -AsSecureString
                            $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1))
                            $again = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2))
                            if ($plain -ne $again) { Write-Host '    They do not match.'; continue }
                            if ($plain.Length -lt 10) { Write-Host '    Too short.'; continue }
                            break
                        }
                    }
                    $env:LAPTOP_NEW_USER_PASSWORD = $plain
                    try { $out = Invoke-Native { & $venvPython -m laptops create-user --username $OwnerUsername --role OWNER 2>&1 } }
                    finally { Remove-Item Env:LAPTOP_NEW_USER_PASSWORD -ErrorAction SilentlyContinue; $plain = $null }
                    if ($LASTEXITCODE -ne 0 -and "$out" -notmatch 'already exists') { Fail "Creating the login failed: $out" }
                    Set-Content -Path $userMarker -Value (Get-Date -Format o)
                    Info "Login '$OwnerUsername' ready."
                }

                Step '7/8 Importing prices and suppliers'
                if (-not $PricesCsv) { $PricesCsv = Get-ChildItem -Path $Downloads -Filter 'price-observations-*.csv' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName }
                if (-not $LeadsCsv) { $LeadsCsv = Get-ChildItem -Path $Downloads -Filter 'supplier-leads-*.csv' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName }
                if ($PricesCsv) { & $venvPython -m laptops import-prices --file $PricesCsv --as $OwnerUsername } else { Info 'No price CSV found; skipped.' }
                if ($LeadsCsv) { & $venvPython -m laptops import-leads --file $LeadsCsv --kind SUPPLIER --as $OwnerUsername } else { Info 'No supplier CSV found; skipped.' }
            } finally { Pop-Location }

            Step '8/8 Starting'
            $env:PATH = (Split-Path -Parent $node) + [IO.Path]::PathSeparator + $env:PATH
            $npm = Get-NpmFor $node
            $front = Join-Path $AppDir 'frontend'
            if (-not (Test-Path (Join-Path $front 'node_modules'))) {
                Push-Location $front
                try { & $npm ci --no-audit --no-fund --loglevel=error; if ($LASTEXITCODE -ne 0) { Fail 'Installing the screens failed. A company proxy may be blocking registry.npmjs.org.' } }
                finally { Pop-Location }
            }
            Start-Platform

            # One-click shortcuts for next time.
            $self = Join-Path $InstallDir 'LaptopPlatform.ps1'
            if ($PSCommandPath -and ((Resolve-Path $PSCommandPath).Path -ne $self)) { Copy-Item -Path $PSCommandPath -Destination $self -Force }
            if ($onWindows) {
                Set-Content -Path (Join-Path $InstallDir 'Start Laptop Platform.cmd') -Value "@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0LaptopPlatform.ps1`" -Mode Start"
                Set-Content -Path (Join-Path $InstallDir 'Stop Laptop Platform.cmd') -Value "@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0LaptopPlatform.ps1`" -Mode Stop"
            }
            Write-Host ''
            Write-Host "Done. Open http://127.0.0.1:$UiPort/laptops and log in as $OwnerUsername." -ForegroundColor Green
            Write-Host "Next time: double-click 'Start Laptop Platform.cmd' in $InstallDir."
        }
    }
}
catch {
    $failed = $true
    Write-Host ''
    Write-Host "$Mode stopped: $($_.Exception.Message)" -ForegroundColor Red
    $where = @($_.ScriptStackTrace -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^at Fail[,<]' }) | Select-Object -First 2
    foreach ($w in $where) { Write-Host "    $w" }
    Write-Host "    Fix the cause and double-click setup again; steps already done are skipped."
    Write-Host "    Log: $transcript"
}
finally {
    Stop-Transcript | Out-Null
}
if ($failed) { exit 1 }
