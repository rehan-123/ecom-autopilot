#Requires -Version 5.1
<#
    LaptopCheck module - laptop intake, diagnostics, grading and certificates.

    Design rules
    - Collection (Get-LcRawData) only READS from the laptop. It never changes settings
      and never touches the previous owner's files.
    - Everything after collection is pure: raw data in, records and reports out. That
      makes the logic testable without a laptop and lets reports be rebuilt later.
    - Nothing here wipes a drive. Sanitization is performed from boot media and only
      RECORDED here, after an explicit technician authorization.
    - Compatible with Windows PowerShell 5.1 and PowerShell 7 (no 7-only syntax).
#>

$script:LcToolName    = 'LaptopCheck'
$script:LcToolVersion = '0.1.0'
$script:LcSchemaVersion = '1.0'

# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

function Get-LcToolInfo {
    [ordered]@{ name = $script:LcToolName; version = $script:LcToolVersion; schemaVersion = $script:LcSchemaVersion }
}

function Get-LcProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function ConvertTo-LcArray {
    param($Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function ConvertTo-LcGB {
    param($Bytes, [int]$Decimals = 0)
    if ($null -eq $Bytes -or "$Bytes" -eq '') { return $null }
    return [math]::Round(([double]$Bytes) / 1GB, $Decimals)
}

function ConvertTo-LcMarketingDiskGB {
    # Drive makers count 1 GB = 1,000,000,000 bytes; listings use that convention.
    param($Bytes)
    if ($null -eq $Bytes -or "$Bytes" -eq '') { return $null }
    $gb = ([double]$Bytes) / 1e9
    $standard = @(64, 120, 128, 240, 250, 256, 480, 500, 512, 960, 1000, 1024, 2000, 2048, 4000)
    # Pick the CLOSEST standard size; the first one within tolerance can be wrong
    # (a 256 GB drive is also within 8% of 240 GB).
    $best = $null; $bestGap = [double]::MaxValue
    foreach ($s in $standard) {
        $gap = [math]::Abs($gb - $s) / $s
        if ($gap -le 0.08 -and $gap -lt $bestGap) { $best = $s; $bestGap = $gap }
    }
    if ($null -ne $best) { return $best }
    return [math]::Round($gb)
}

function ConvertTo-LcHtmlText {
    param($Value)
    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Write-LcUtf8File {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Get-LcIsoNow { (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz') }

function Test-LcIsWindows {
    if ($PSVersionTable.PSVersion.Major -lt 6) { return $true }
    return [bool]$IsWindows
}

function Test-LcIsAdmin {
    if (-not (Test-LcIsWindows)) { return $false }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-LcConfig {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Config file not found: $Path" }
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

function New-LcInventoryId {
    param([string]$Serial, [datetime]$Date = (Get-Date))
    $clean = ($Serial -replace '[^A-Za-z0-9]', '').ToUpperInvariant()
    if (-not $clean) { $clean = 'NOSERIAL' + (Get-Random -Minimum 1000 -Maximum 9999) }
    return ('LC-{0}-{1}' -f $Date.ToString('yyyyMMdd'), $clean)
}

# ---------------------------------------------------------------------------
# Pure parsers
# ---------------------------------------------------------------------------

function Get-LcCpuGeneration {
    <# Best-effort generation from the CPU name. Returns vendor, family, generation, label. #>
    param([string]$Name)
    $result = [ordered]@{ vendor = $null; family = $null; generation = $null; label = 'Unknown' }
    if (-not $Name) { return $result }
    $n = $Name -replace '\(R\)|\(TM\)|\(tm\)|\(r\)', '' -replace '\s+', ' '

    if ($n -match 'Intel') {
        $result.vendor = 'Intel'
        if ($n -match 'Core\s*(?:\w+\s+)?Ultra\s*(\d)\s*(\d)(\d{2})') {
            $result.family = 'Core Ultra'
            $result.generation = $null
            $result.label = "Core Ultra Series $($Matches[2])"
            return $result
        }
        if ($n -match '\bi([3579])-(\d{3,5})') {
            $result.family = "Core i$($Matches[1])"
            $digits = $Matches[2]
            $gen = $null
            if ($digits.Length -eq 5) { $gen = [int]$digits.Substring(0, 2) }
            elseif ($digits.Length -eq 4) {
                if ($digits.StartsWith('1') -and ([int][string]$digits[1]) -le 4) { $gen = [int]$digits.Substring(0, 2) }
                else { $gen = [int][string]$digits[0] }
            }
            elseif ($digits.Length -eq 3) { $gen = 1 }
            $result.generation = $gen
            if ($gen) {
                $suffix = 'th'
                if ($gen -eq 1) { $suffix = 'st' } elseif ($gen -eq 2) { $suffix = 'nd' } elseif ($gen -eq 3) { $suffix = 'rd' }
                $result.label = "$gen$suffix Gen Intel $($result.family)"
            }
            return $result
        }
        if ($n -match 'Pentium|Celeron') { $result.family = $Matches[0]; $result.label = "Intel $($Matches[0])" }
        return $result
    }
    if ($n -match 'AMD') {
        $result.vendor = 'AMD'
        if ($n -match 'Ryzen\s*(\d)\s*(?:PRO\s*)?(\d)(\d{3})') {
            $result.family = "Ryzen $($Matches[1])"
            $result.generation = [int]$Matches[2]
            $result.label = "AMD Ryzen $($Matches[1]) $($Matches[2])000 series"
        }
        return $result
    }
    if ($n -match 'Apple') { $result.vendor = 'Apple'; $result.label = $n }
    return $result
}

function ConvertFrom-LcDsregStatus {
    <# Parses `dsregcmd /status` text into a hashtable of KEY -> value. #>
    param([string]$Text)
    $map = @{}
    if (-not $Text) { return $map }
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^\s*([A-Za-z][A-Za-z0-9 ]*?)\s*:\s*(.*?)\s*$') {
            $key = $Matches[1].Trim()
            if (-not $map.ContainsKey($key)) { $map[$key] = $Matches[2] }
        }
    }
    return $map
}

function ConvertFrom-LcBatteryReportXml {
    <# Parses `powercfg /batteryreport /xml` output. Returns one object per battery. #>
    param([string]$XmlText)
    $list = @()
    if (-not $XmlText) { return $list }
    [xml]$doc = $XmlText
    $batteries = ConvertTo-LcArray (Get-LcProp (Get-LcProp $doc.BatteryReport 'Batteries') 'Battery')
    foreach ($b in $batteries) {
        $design = [double](Get-LcProp $b 'DesignCapacity' 0)
        $full   = [double](Get-LcProp $b 'FullChargeCapacity' 0)
        $cycles = Get-LcProp $b 'CycleCount' $null
        if ($null -ne $cycles -and "$cycles" -ne '') { $cycles = [int]$cycles; if ($cycles -le 0) { $cycles = $null } } else { $cycles = $null }
        $list += [pscustomobject][ordered]@{
            id                 = [string](Get-LcProp $b 'Id' '')
            manufacturer       = [string](Get-LcProp $b 'Manufacturer' '')
            chemistry          = [string](Get-LcProp $b 'Chemistry' '')
            designCapacity_mWh = $design
            fullCharge_mWh     = $full
            cycleCount         = $cycles
        }
    }
    return $list
}

function Get-LcBatterySummary {
    <# Combines batteries (ThinkPads can have two). Health = full charge / design capacity. #>
    param($Batteries, $Wmi)
    $bats = ConvertTo-LcArray $Batteries
    $source = 'powercfg battery report'
    if ($bats.Count -eq 0 -and $Wmi) {
        $d = [double](Get-LcProp $Wmi 'DesignedCapacity' 0)
        $f = [double](Get-LcProp $Wmi 'FullChargedCapacity' 0)
        $c = Get-LcProp $Wmi 'CycleCount' $null
        if ($d -gt 0) {
            $bats = @([pscustomobject]@{ id = ''; manufacturer = ''; chemistry = ''; designCapacity_mWh = $d; fullCharge_mWh = $f; cycleCount = $c })
            $source = 'WMI (root\wmi)'
        }
    }
    $present = ($bats.Count -gt 0)
    $design = 0.0; $full = 0.0; $maxCycles = $null
    foreach ($b in $bats) {
        $design += [double]$b.designCapacity_mWh
        $full   += [double]$b.fullCharge_mWh
        if ($null -ne $b.cycleCount -and ($null -eq $maxCycles -or [int]$b.cycleCount -gt $maxCycles)) { $maxCycles = [int]$b.cycleCount }
    }
    $health = $null; $wear = $null
    if ($design -gt 0) {
        $health = [math]::Round(($full / $design) * 100, 1)
        $wear = [math]::Round([math]::Max(0, 100 - $health), 1)
    }
    return [pscustomobject][ordered]@{
        present            = $present
        count              = $bats.Count
        designCapacity_mWh = $design
        fullCharge_mWh     = $full
        healthPct          = $health
        wearPct            = $wear
        cycleCount         = $maxCycles
        source             = $(if ($present) { $source } else { 'none detected' })
        batteries          = $bats
    }
}

function Get-LcDisplayDiagonalInches {
    param($WidthCm, $HeightCm)
    if (-not $WidthCm -or -not $HeightCm) { return $null }
    $w = [double]$WidthCm; $h = [double]$HeightCm
    if ($w -le 0 -or $h -le 0) { return $null }
    return [math]::Round([math]::Sqrt($w * $w + $h * $h) / 2.54, 1)
}

# ---------------------------------------------------------------------------
# Collection (Windows only, read-only)
# ---------------------------------------------------------------------------

function Get-LcRawData {
    <#
        Reads hardware, battery, storage, security and health data from THIS laptop.
        Read-only. Admin rights give TPM, Secure Boot, disk reliability and BitLocker data;
        without them those fields are recorded as not collected.
    #>
    param([int]$EventLookbackDays = 30)
    if (-not (Test-LcIsWindows)) { throw 'Live collection needs Windows. Use -RawDataFile to replay saved data.' }

    $raw = [ordered]@{
        rawFormat        = 'LaptopCheck.raw/1'
        simulated        = $false
        collectedAt      = Get-LcIsoNow
        isAdmin          = (Test-LcIsAdmin)
        collectionErrors = @()
    }
    $errors = New-Object System.Collections.ArrayList

    $step = {
        param([string]$Name, [scriptblock]$Block)
        try { & $Block } catch { [void]$errors.Add("$($Name): $($_.Exception.Message)"); $null }
    }

    $raw.computerSystem = & $step 'ComputerSystem' { Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model, SystemFamily, TotalPhysicalMemory, PartOfDomain, Domain }
    $raw.csProduct      = & $step 'ComputerSystemProduct' { Get-CimInstance Win32_ComputerSystemProduct | Select-Object Name, Version, IdentifyingNumber, Vendor }
    $raw.bios           = & $step 'BIOS' { Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SerialNumber, SMBIOSBIOSVersion, @{n='ReleaseDate';e={ if ($_.ReleaseDate) { $_.ReleaseDate.ToString('yyyy-MM-dd') } }} }
    $raw.processors     = & $step 'Processor' { @(Get-CimInstance Win32_Processor | Select-Object Name, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed) }
    $raw.memoryModules  = & $step 'PhysicalMemory' { @(Get-CimInstance Win32_PhysicalMemory | Select-Object Capacity, Speed, ConfiguredClockSpeed, Manufacturer, PartNumber, DeviceLocator) }
    $raw.memorySlots    = & $step 'PhysicalMemoryArray' { (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object -Property MemoryDevices -Sum).Sum }
    $raw.os             = & $step 'OperatingSystem' { Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber, OSArchitecture }
    $raw.video          = & $step 'VideoController' { @(Get-CimInstance Win32_VideoController | Select-Object Name, AdapterRAM, DriverVersion, CurrentHorizontalResolution, CurrentVerticalResolution) }
    $raw.monitors       = & $step 'MonitorParams' { @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams | Select-Object Active, MaxHorizontalImageSize, MaxVerticalImageSize) }

    $raw.physicalDisks  = & $step 'PhysicalDisk' { @(Get-PhysicalDisk | Select-Object DeviceId, FriendlyName, Model, SerialNumber, MediaType, BusType, Size, HealthStatus, OperationalStatus) }
    $raw.diskReliability = & $step 'StorageReliabilityCounter' {
        @(Get-PhysicalDisk | ForEach-Object {
            $d = $_
            $r = $d | Get-StorageReliabilityCounter -ErrorAction Stop
            [pscustomobject]@{ DeviceId = $d.DeviceId; Wear = $r.Wear; Temperature = $r.Temperature; TemperatureMax = $r.TemperatureMax; ReadErrorsTotal = $r.ReadErrorsTotal; WriteErrorsTotal = $r.WriteErrorsTotal; ReadErrorsUncorrected = $r.ReadErrorsUncorrected; WriteErrorsUncorrected = $r.WriteErrorsUncorrected; PowerOnHours = $r.PowerOnHours }
        })
    }

    $raw.batteryReportXml = & $step 'BatteryReport' {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("lc-battery-{0}.xml" -f ([guid]::NewGuid().ToString('N')))
        try {
            & powercfg.exe /batteryreport /xml /output "$tmp" | Out-Null
            if (Test-Path -LiteralPath $tmp) { Get-Content -LiteralPath $tmp -Raw } else { $null }
        } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
    }
    $raw.batteryWmi = & $step 'BatteryWmi' {
        $s = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop | Select-Object -First 1
        $f = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop | Select-Object -First 1
        $c = Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction SilentlyContinue | Select-Object -First 1
        [pscustomobject]@{ DesignedCapacity = $s.DesignedCapacity; FullChargedCapacity = $f.FullChargedCapacity; CycleCount = $(if ($c) { $c.CycleCount } else { $null }) }
    }
    $raw.batteryStatus = & $step 'Win32_Battery' { @(Get-CimInstance Win32_Battery | Select-Object BatteryStatus, EstimatedChargeRemaining) }

    $raw.tpm = & $step 'TPM' {
        $t = Get-Tpm -ErrorAction Stop
        $spec = $null
        $w = Get-CimInstance -Namespace root\cimv2\Security\MicrosoftTpm -ClassName Win32_Tpm -ErrorAction SilentlyContinue
        if ($w) { $spec = $w.SpecVersion }
        [pscustomobject]@{ TpmPresent = $t.TpmPresent; TpmReady = $t.TpmReady; SpecVersion = $spec; ManufacturerVersion = $t.ManufacturerVersion }
    }
    $raw.secureBoot = & $step 'SecureBoot' {
        try { if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'On' } else { 'Off' } }
        catch [System.PlatformNotSupportedException] { 'Unsupported' }
    }
    $raw.firmwareType = & $step 'FirmwareType' { $env:firmware_type }
    $raw.bitlocker = & $step 'BitLocker' { @(Get-BitLockerVolume -ErrorAction Stop | Select-Object MountPoint, @{n='ProtectionStatus';e={[string]$_.ProtectionStatus}}, @{n='VolumeStatus';e={[string]$_.VolumeStatus}}) }

    $raw.dsregStatus = & $step 'dsregcmd' { (& dsregcmd.exe /status) -join "`n" }
    $raw.mdmEnrollments = & $step 'MdmEnrollments' {
        @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction Stop | ForEach-Object {
            $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            $provider = Get-LcProp $p 'ProviderID'
            if ($provider) { [pscustomobject]@{ ProviderID = $provider; UPN = (Get-LcProp $p 'UPN'); EnrollmentType = (Get-LcProp $p 'EnrollmentType') } }
        })
    }
    $raw.autopilot = & $step 'AutopilotProfileCache' {
        $key = 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot'
        if (Test-Path $key) {
            $p = Get-ItemProperty -LiteralPath $key
            [pscustomobject]@{ CloudAssignedTenantDomain = (Get-LcProp $p 'CloudAssignedTenantDomain'); CloudAssignedTenantId = (Get-LcProp $p 'CloudAssignedTenantId') }
        } else { [pscustomobject]@{ CloudAssignedTenantDomain = $null; CloudAssignedTenantId = $null } }
    }

    $raw.license = & $step 'License' {
        $prod = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationId='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction Stop | Select-Object -First 1
        $svc = Get-CimInstance SoftwareLicensingService -ErrorAction SilentlyContinue
        # The firmware product key itself is never stored, only its description.
        [pscustomobject]@{
            LicenseStatus      = $(if ($prod) { [int]$prod.LicenseStatus } else { $null })
            Description        = $(if ($prod) { $prod.Description } else { $null })
            OemKeyInFirmware   = [bool]($svc -and $svc.OA3xOriginalProductKey)
            OemKeyDescription  = $(if ($svc) { $svc.OA3xOriginalProductKeyDescription } else { $null })
        }
    }

    $raw.devices = & $step 'PnpDevices' {
        $pick = { param($cls) @(Get-PnpDevice -Class $cls -PresentOnly -ErrorAction SilentlyContinue | Select-Object FriendlyName, Status) }
        [pscustomobject]@{
            camera    = @((& $pick 'Camera') + (& $pick 'Image'))
            bluetooth = & $pick 'Bluetooth'
            audio     = @(Get-CimInstance Win32_SoundDevice | Select-Object @{n='FriendlyName';e={$_.Name}}, Status)
            wifi      = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.PhysicalMediaType -match '802\.11' -or $_.Name -match 'Wi-?Fi|Wireless' } | Select-Object @{n='FriendlyName';e={$_.InterfaceDescription}}, Status)
        }
    }

    $since = (Get-Date).AddDays(-1 * $EventLookbackDays)
    $count = { param($filter) @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue).Count }
    $raw.events = & $step 'EventLog' {
        $mem = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -MaxEvents 1 -ErrorAction SilentlyContinue
        [pscustomobject]@{
            lookbackDays          = $EventLookbackDays
            diskErrors            = & $count @{ LogName = 'System'; ProviderName = 'disk'; Id = 7, 51, 153; StartTime = $since }
            wheaErrors            = & $count @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = $since }
            unexpectedShutdowns   = & $count @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since }
            memoryDiagnosticId    = $(if ($mem) { $mem.Id } else { $null })
            memoryDiagnosticAt    = $(if ($mem) { $mem.TimeCreated.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
        }
    }

    $raw.collectionErrors = @($errors)
    return $raw
}

# ---------------------------------------------------------------------------
# Normalisation (pure)
# ---------------------------------------------------------------------------

function ConvertTo-LcDeviceRecord {
    <# Turns raw collected data into the normalised device record. Pure function. #>
    param([Parameter(Mandatory)]$Raw, [Parameter(Mandatory)]$Config)

    $cs   = Get-LcProp $Raw 'computerSystem'
    $csp  = Get-LcProp $Raw 'csProduct'
    $bios = Get-LcProp $Raw 'bios'
    $isAdmin = [bool](Get-LcProp $Raw 'isAdmin' $false)

    # --- identity
    $manufacturer = [string](Get-LcProp $cs 'Manufacturer' '')
    $model = [string](Get-LcProp $cs 'Model' '')
    $friendly = [string](Get-LcProp $csp 'Version' '')
    if ($manufacturer -match 'LENOVO' -and $friendly -and $friendly -notmatch '^\s*$') { $displayModel = $friendly }
    elseif ($model) { $displayModel = $model } else { $displayModel = $friendly }
    $serial = [string](Get-LcProp $bios 'SerialNumber' '')
    if (-not $serial) { $serial = [string](Get-LcProp $csp 'IdentifyingNumber' '') }

    # --- CPU
    $cpus = ConvertTo-LcArray (Get-LcProp $Raw 'processors')
    $cpu0 = $null; if ($cpus.Count -gt 0) { $cpu0 = $cpus[0] }
    $cpuName = ([string](Get-LcProp $cpu0 'Name' '')).Trim()
    $gen = Get-LcCpuGeneration -Name $cpuName

    # --- memory
    $mods = ConvertTo-LcArray (Get-LcProp $Raw 'memoryModules')
    $ramBytes = 0.0
    foreach ($m in $mods) { $ramBytes += [double](Get-LcProp $m 'Capacity' 0) }
    if ($ramBytes -le 0) { $ramBytes = [double](Get-LcProp $cs 'TotalPhysicalMemory' 0) }
    $ramGB = [int][math]::Round($ramBytes / 1GB)
    $modulesOut = @()
    foreach ($m in $mods) {
        $modulesOut += [pscustomobject][ordered]@{
            slot = [string](Get-LcProp $m 'DeviceLocator' '')
            sizeGB = ConvertTo-LcGB (Get-LcProp $m 'Capacity') 0
            speedMTs = (Get-LcProp $m 'ConfiguredClockSpeed' (Get-LcProp $m 'Speed'))
            manufacturer = ([string](Get-LcProp $m 'Manufacturer' '')).Trim()
            partNumber = ([string](Get-LcProp $m 'PartNumber' '')).Trim()
        }
    }

    # --- storage
    $rel = ConvertTo-LcArray (Get-LcProp $Raw 'diskReliability')
    $storage = @()
    foreach ($d in (ConvertTo-LcArray (Get-LcProp $Raw 'physicalDisks'))) {
        $devId = [string](Get-LcProp $d 'DeviceId' '')
        $r = $null
        foreach ($x in $rel) { if ([string](Get-LcProp $x 'DeviceId' '') -eq $devId) { $r = $x } }
        $media = [string](Get-LcProp $d 'MediaType' 'Unspecified')
        $bus = [string](Get-LcProp $d 'BusType' '')
        $type = $media
        if ($bus -eq 'NVMe') { $type = 'NVMe SSD' } elseif ($media -eq 'SSD') { $type = 'SATA SSD' } elseif ($media -eq 'HDD') { $type = 'HDD' }
        if ($bus -eq 'USB') { continue }   # ignore the technician's USB stick
        $storage += [pscustomobject][ordered]@{
            deviceId     = $devId
            model        = ([string](Get-LcProp $d 'FriendlyName' (Get-LcProp $d 'Model' ''))).Trim()
            serialNumber = ([string](Get-LcProp $d 'SerialNumber' '')).Trim()
            type         = $type
            busType      = $bus
            sizeGB       = ConvertTo-LcMarketingDiskGB (Get-LcProp $d 'Size')
            healthStatus = [string](Get-LcProp $d 'HealthStatus' 'Unknown')
            operationalStatus = [string](Get-LcProp $d 'OperationalStatus' '')
            wearPct      = Get-LcProp $r 'Wear'
            temperatureC = Get-LcProp $r 'Temperature'
            readErrorsUncorrected  = Get-LcProp $r 'ReadErrorsUncorrected'
            writeErrorsUncorrected = Get-LcProp $r 'WriteErrorsUncorrected'
            powerOnHours = Get-LcProp $r 'PowerOnHours'
            reliabilityCollected = [bool]($null -ne $r)
        }
    }

    # --- display and GPU
    $mon = $null
    foreach ($m in (ConvertTo-LcArray (Get-LcProp $Raw 'monitors'))) { if ($null -eq $mon) { $mon = $m } }
    $videos = ConvertTo-LcArray (Get-LcProp $Raw 'video')
    $res = $null
    foreach ($v in $videos) {
        $h = Get-LcProp $v 'CurrentHorizontalResolution'; $vv = Get-LcProp $v 'CurrentVerticalResolution'
        if ($h -and $vv -and -not $res) { $res = "$h x $vv" }
    }
    $gpus = @()
    foreach ($v in $videos) { $gpus += [pscustomobject][ordered]@{ name = [string](Get-LcProp $v 'Name' ''); driverVersion = [string](Get-LcProp $v 'DriverVersion' '') } }

    # --- battery
    $batList = ConvertFrom-LcBatteryReportXml -XmlText (Get-LcProp $Raw 'batteryReportXml')
    $battery = Get-LcBatterySummary -Batteries $batList -Wmi (Get-LcProp $Raw 'batteryWmi')
    $bs = ConvertTo-LcArray (Get-LcProp $Raw 'batteryStatus')
    $charge = $null; if ($bs.Count -gt 0) { $charge = Get-LcProp $bs[0] 'EstimatedChargeRemaining' }
    $battery | Add-Member -NotePropertyName chargePct -NotePropertyValue $charge -Force

    # --- security and management locks
    $tpm = Get-LcProp $Raw 'tpm'
    $tpmSpec = [string](Get-LcProp $tpm 'SpecVersion' '')
    $tpmVersion = $null
    if ($tpmSpec) { $tpmVersion = ($tpmSpec -split ',')[0].Trim() }
    $dsreg = ConvertFrom-LcDsregStatus -Text (Get-LcProp $Raw 'dsregStatus')
    $azureJoined = ($dsreg['AzureAdJoined'] -eq 'YES')
    $domainJoined = ($dsreg['DomainJoined'] -eq 'YES') -or [bool](Get-LcProp $cs 'PartOfDomain' $false)
    $mdm = ConvertTo-LcArray (Get-LcProp $Raw 'mdmEnrollments')
    $ap = Get-LcProp $Raw 'autopilot'
    $apDomain = Get-LcProp $ap 'CloudAssignedTenantDomain'
    $apTenant = Get-LcProp $ap 'CloudAssignedTenantId'

    $secureBoot = Get-LcProp $Raw 'secureBoot'
    if (-not $secureBoot) { $secureBoot = $(if ($isAdmin) { 'Unknown' } else { 'NotCollected (requires admin)' }) }
    $tpmPresentValue = Get-LcProp $tpm 'TpmPresent'
    $tpmText = 'NotCollected (requires admin)'
    if ($null -ne $tpm) { if ($tpmPresentValue) { $tpmText = 'Present' } else { $tpmText = 'Not present' } }

    $bl = ConvertTo-LcArray (Get-LcProp $Raw 'bitlocker')
    $blC = $null
    foreach ($v in $bl) { if ((Get-LcProp $v 'MountPoint') -eq 'C:') { $blC = $v } }

    $lic = Get-LcProp $Raw 'license'
    $os = Get-LcProp $Raw 'os'

    # --- health signals
    $ev = Get-LcProp $Raw 'events'
    $memDiagId = Get-LcProp $ev 'memoryDiagnosticId'
    $memDiag = 'Not run'
    if ($memDiagId -eq 1201) { $memDiag = 'Passed' } elseif ($memDiagId -eq 1202) { $memDiag = 'Errors found' } elseif ($memDiagId) { $memDiag = "Event $memDiagId" }

    # --- peripherals detected (presence only; function is checked by the technician)
    $dev = Get-LcProp $Raw 'devices'
    $detect = {
        param($items)
        $arr = ConvertTo-LcArray $items
        if ($arr.Count -eq 0) { return 'Not detected' }
        $ok = @($arr | Where-Object { (Get-LcProp $_ 'Status') -eq 'OK' })
        if ($ok.Count -gt 0) { return 'Detected, driver OK' }
        return 'Detected, driver problem'
    }

    # --- Windows 11 indication (not a guarantee)
    $w11 = 'Unknown'
    $minGen = [int]$Config.grading.minIntelGenerationForWindows11
    if ($gen.vendor -eq 'Intel' -and $gen.generation) {
        if ($gen.generation -ge $minGen -and $tpmVersion -ne '1.2') { $w11 = 'Likely supported' } else { $w11 = 'Likely unsupported' }
    } elseif ($gen.family -eq 'Core Ultra') { $w11 = 'Likely supported' }
    elseif ($gen.vendor -eq 'AMD' -and $gen.generation) { if ($gen.generation -ge 3) { $w11 = 'Likely supported' } else { $w11 = 'Check Microsoft CPU list' } }

    $diag = $null
    if ($mon) { $diag = Get-LcDisplayDiagonalInches -WidthCm (Get-LcProp $mon 'MaxHorizontalImageSize') -HeightCm (Get-LcProp $mon 'MaxVerticalImageSize') }

    return [pscustomobject][ordered]@{
        device = [pscustomobject][ordered]@{
            manufacturer = $manufacturer.Trim()
            model        = $displayModel.Trim()
            machineType  = $model.Trim()
            serialNumber = $serial.Trim()
            biosVersion  = [string](Get-LcProp $bios 'SMBIOSBIOSVersion' '')
            biosDate     = [string](Get-LcProp $bios 'ReleaseDate' '')
        }
        cpu = [pscustomobject][ordered]@{
            name = $cpuName; vendor = $gen.vendor; family = $gen.family; generation = $gen.generation; generationLabel = $gen.label
            cores = Get-LcProp $cpu0 'NumberOfCores'; threads = Get-LcProp $cpu0 'NumberOfLogicalProcessors'; maxClockMHz = Get-LcProp $cpu0 'MaxClockSpeed'
        }
        memory = [pscustomobject][ordered]@{ totalGB = $ramGB; slots = Get-LcProp $Raw 'memorySlots'; modules = $modulesOut }
        storage = $storage
        display = [pscustomobject][ordered]@{ diagonalInches = $diag; currentResolution = $res }
        gpu = $gpus
        battery = $battery
        security = [pscustomobject][ordered]@{
            firmwareType   = [string](Get-LcProp $Raw 'firmwareType' '')
            secureBoot     = $secureBoot
            tpm            = $tpmText
            tpmVersion     = $tpmVersion
            bitlockerC     = $(if ($blC) { [string](Get-LcProp $blC 'ProtectionStatus') } else { $null })
            azureAdJoined  = $azureJoined
            domainJoined   = $domainJoined
            tenantName     = $dsreg['TenantName']
            mdmEnrollments = @($mdm | ForEach-Object { [pscustomobject]@{ provider = (Get-LcProp $_ 'ProviderID'); upn = (Get-LcProp $_ 'UPN') } })
            autopilotTenantDomain = $apDomain
            autopilotTenantId     = $apTenant
        }
        license = [pscustomobject][ordered]@{
            windowsActivated  = ((Get-LcProp $lic 'LicenseStatus') -eq 1)
            licenseDescription = Get-LcProp $lic 'Description'
            oemKeyInFirmware  = [bool](Get-LcProp $lic 'OemKeyInFirmware' $false)
            oemKeyDescription = Get-LcProp $lic 'OemKeyDescription'
        }
        os = [pscustomobject][ordered]@{ caption = Get-LcProp $os 'Caption'; version = Get-LcProp $os 'Version'; build = Get-LcProp $os 'BuildNumber'; architecture = Get-LcProp $os 'OSArchitecture' }
        health = [pscustomobject][ordered]@{
            lookbackDays = Get-LcProp $ev 'lookbackDays'
            diskErrors = Get-LcProp $ev 'diskErrors'
            wheaErrors = Get-LcProp $ev 'wheaErrors'
            unexpectedShutdowns = Get-LcProp $ev 'unexpectedShutdowns'
            memoryDiagnostic = $memDiag
            memoryDiagnosticAt = Get-LcProp $ev 'memoryDiagnosticAt'
        }
        peripherals = [pscustomobject][ordered]@{
            camera = & $detect (Get-LcProp $dev 'camera')
            bluetooth = & $detect (Get-LcProp $dev 'bluetooth')
            audio = & $detect (Get-LcProp $dev 'audio')
            wifi = & $detect (Get-LcProp $dev 'wifi')
        }
        compatibility = [pscustomobject][ordered]@{ windows11 = $w11; note = 'Indicative only. Confirm with Microsoft PC Health Check.' }
        collection = [pscustomobject][ordered]@{
            collectedAt = Get-LcProp $Raw 'collectedAt'
            isAdmin = $isAdmin
            simulated = [bool](Get-LcProp $Raw 'simulated' $false)
            errors = @(ConvertTo-LcArray (Get-LcProp $Raw 'collectionErrors'))
        }
    }
}

# ---------------------------------------------------------------------------
# Technician checklist
# ---------------------------------------------------------------------------

function Get-LcAllowedAnswers {
    param([string]$Category)
    if ($Category -eq 'cosmetic') { return @('A', 'B', 'C') }
    return @('Pass', 'Fail', 'NA')
}

function Import-LcChecklistFile {
    <# Loads technician answers from JSON: { "technician": "...", "items": { "display": {"result":"Pass","note":""}, ... } } #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Config)
    $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    return (ConvertTo-LcChecklistResult -Data $data -Config $Config)
}

function ConvertTo-LcChecklistResult {
    param([Parameter(Mandatory)]$Data, [Parameter(Mandatory)]$Config)
    $items = @()
    $answers = Get-LcProp $Data 'items'
    foreach ($def in $Config.checklist) {
        $a = Get-LcProp $answers $def.id
        $result = [string](Get-LcProp $a 'result' 'NotChecked')
        $allowed = Get-LcAllowedAnswers -Category $def.category
        if ($result -ne 'NotChecked' -and ($allowed -notcontains $result)) {
            throw "Checklist item '$($def.id)' has invalid result '$result'. Allowed: $($allowed -join ', ')"
        }
        $items += [pscustomobject][ordered]@{
            id = $def.id; short = [string](Get-LcProp $def 'short' $def.id); label = $def.label; category = $def.category; critical = [bool]$def.critical
            result = $result; note = [string](Get-LcProp $a 'note' ''); verifiedBy = 'technician'
        }
    }
    return [pscustomobject][ordered]@{
        technician = [string](Get-LcProp $Data 'technician' '')
        completedAt = [string](Get-LcProp $Data 'completedAt' (Get-LcIsoNow))
        items = $items
    }
}

function Invoke-LcHelper {
    <# Optional helpers the technician can launch during the checklist (Windows only). #>
    param([string]$Name)
    if (-not (Test-LcIsWindows)) { return }
    switch ($Name) {
        'display' {
            try {
                Add-Type -AssemblyName System.Windows.Forms, System.Drawing
                $colors = @('Black', 'White', 'Red', 'Lime', 'Blue', 'Gray')
                $form = New-Object System.Windows.Forms.Form
                $form.FormBorderStyle = 'None'; $form.WindowState = 'Maximized'; $form.TopMost = $true
                $script:lcColorIndex = 0
                $form.BackColor = [System.Drawing.Color]::FromName($colors[0])
                $advance = { $script:lcColorIndex++; if ($script:lcColorIndex -ge $colors.Count) { $form.Close() } else { $form.BackColor = [System.Drawing.Color]::FromName($colors[$script:lcColorIndex]) } }
                $form.Add_Click($advance); $form.Add_KeyDown({ if ($_.KeyCode -eq 'Escape') { $form.Close() } else { & $advance } })
                Write-Host '  Full-screen colours: look for dead pixels and lines. Click or press a key for the next colour, Esc to stop.'
                [void]$form.ShowDialog()
            } catch { Write-Warning "Display test could not start: $($_.Exception.Message)" }
        }
        'keyboard' {
            Write-Host '  Press every key once. Keys are listed as you press them. Press Esc twice to finish.'
            $seen = New-Object System.Collections.Generic.HashSet[string]
            $esc = 0
            while ($esc -lt 2) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'Escape') { $esc++ } else { $esc = 0 }
                if ($seen.Add([string]$k.Key)) { Write-Host -NoNewline "$($k.Key) " }
            }
            Write-Host ''; Write-Host "  $($seen.Count) distinct keys registered."
        }
        'speakers' {
            $wav = Join-Path $env:WINDIR 'Media\Windows Notify System Generic.wav'
            if (-not (Test-Path $wav)) { $wav = Join-Path $env:WINDIR 'Media\chimes.wav' }
            if (Test-Path $wav) { (New-Object System.Media.SoundPlayer $wav).PlaySync() } else { [Console]::Beep(800, 600) }
        }
        'camera' { Start-Process 'microsoft.windows.camera:' -ErrorAction SilentlyContinue }
        'microphone' { Start-Process 'ms-settings:sound' -ErrorAction SilentlyContinue }
    }
}

function Invoke-LcTechnicianChecklist {
    <# Interactive console checklist. P/F/N for functional and security items, A/B/C for cosmetic. #>
    param([Parameter(Mandatory)]$Config, [string]$Technician)
    if (-not $Technician) { $Technician = Read-Host 'Technician name' }
    $answers = @{}
    Write-Host ''
    Write-Host 'Technician checklist. Functional/security: P = Pass, F = Fail, N = Not applicable. Cosmetic: A / B / C.'
    Write-Host 'Type H before answering to launch the helper test where one exists.'
    foreach ($def in $Config.checklist) {
        $cosmetic = ($def.category -eq 'cosmetic')
        $prompt = "[$($def.category)] $($def.label)"
        if ($def.helper) { $prompt += ' (H = helper)' }
        while ($true) {
            $in = (Read-Host $prompt).Trim().ToUpperInvariant()
            if ($in -eq 'H' -and $def.helper) { Invoke-LcHelper -Name $def.helper; continue }
            $val = $null
            if ($cosmetic) { if (@('A', 'B', 'C') -contains $in) { $val = $in } }
            else {
                if ($in -eq 'P') { $val = 'Pass' } elseif ($in -eq 'F') { $val = 'Fail' } elseif ($in -eq 'N') { $val = 'NA' }
            }
            if ($val) { break }
            Write-Host '  Invalid answer, try again.'
        }
        $note = ''
        if ($val -eq 'Fail' -or $val -eq 'C') { $note = Read-Host '  Note (what is wrong)' }
        $answers[$def.id] = [pscustomobject]@{ result = $val; note = $note }
    }
    $data = [pscustomobject]@{ technician = $Technician; completedAt = (Get-LcIsoNow); items = [pscustomobject]$answers }
    return (ConvertTo-LcChecklistResult -Data $data -Config $Config)
}

# ---------------------------------------------------------------------------
# Sanitization authorization and evidence records (no wiping happens here)
# ---------------------------------------------------------------------------

function New-LcSanitizationAuthorization {
    param(
        [Parameter(Mandatory)][string]$InventoryId,
        [Parameter(Mandatory)][string]$DeviceSerialFromBios,
        [Parameter(Mandatory)][string]$DeviceSerialFromLabel,
        [Parameter(Mandatory)][string]$OwnershipRef,
        [Parameter(Mandatory)][string]$Technician,
        [Parameter(Mandatory)][string]$ConfirmationText
    )
    $bios = ($DeviceSerialFromBios -replace '\s', '').ToUpperInvariant()
    $label = ($DeviceSerialFromLabel -replace '\s', '').ToUpperInvariant()
    if ($bios -ne $label) { throw "Serial mismatch: BIOS '$bios' vs label '$label'. Do not sanitize until resolved." }
    $expected = "AUTHORIZE $bios"
    if ($ConfirmationText.Trim().ToUpperInvariant() -ne $expected) { throw "Confirmation text must be exactly: $expected" }
    if ($OwnershipRef.Trim().Length -lt 3) { throw 'Ownership reference (invoice or handover sheet number) is required.' }
    return [pscustomobject][ordered]@{
        recordType   = 'SanitizationAuthorization'
        tool         = Get-LcToolInfo
        inventoryId  = $InventoryId
        deviceSerial = $bios
        ownershipRef = $OwnershipRef.Trim()
        technician   = $Technician.Trim()
        authorizedAt = Get-LcIsoNow
        statement    = 'Technician confirmed device serial matches ownership document and authorized data sanitization.'
    }
}

function New-LcSanitizationRecord {
    param(
        [Parameter(Mandatory)]$Authorization,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$DriveSerial,
        [string]$DriveModel,
        [string]$Tool,
        [string]$ToolVersion,
        [datetime]$StartedAt,
        [datetime]$CompletedAt,
        [string]$VerificationMethod,
        [Parameter(Mandatory)][ValidateSet('Verified', 'Failed', 'Unverifiable')][string]$Result,
        [string[]]$EvidenceFiles,
        [Parameter(Mandatory)][string]$Technician
    )
    $m = $null
    foreach ($x in $Config.sanitizationMethods) { if ($x.id -eq $Method) { $m = $x } }
    if (-not $m) {
        $ids = ($Config.sanitizationMethods | ForEach-Object { $_.id }) -join ', '
        throw "Unknown method '$Method'. Formatting, deleting partitions or reinstalling Windows is NOT sanitization. Allowed: $ids"
    }
    if ($m.id -ne 'New-Replacement-Drive') {
        if (-not $Tool) { throw 'Tool name is required for a sanitization record.' }
        if (-not $VerificationMethod -and $Result -eq 'Verified') { throw 'A verification method is required to record a Verified result.' }
        if ($StartedAt -and $CompletedAt -and $CompletedAt -lt $StartedAt) { throw 'CompletedAt is before StartedAt.' }
    }
    if ((Get-LcProp $Authorization 'recordType') -ne 'SanitizationAuthorization') { throw 'A sanitization authorization record is required first.' }

    $evidence = @()
    foreach ($f in (ConvertTo-LcArray $EvidenceFiles)) {
        if (-not (Test-Path -LiteralPath $f)) { throw "Evidence file not found: $f" }
        $h = Get-FileHash -LiteralPath $f -Algorithm SHA256
        $evidence += [pscustomobject][ordered]@{ file = (Split-Path -Leaf $f); sha256 = $h.Hash }
    }
    if ($Result -eq 'Verified' -and $m.id -ne 'New-Replacement-Drive' -and $evidence.Count -eq 0) {
        throw 'At least one evidence file (tool log, screenshot or photo) is required for a Verified result.'
    }
    return [pscustomobject][ordered]@{
        recordType   = 'SanitizationRecord'
        tool         = Get-LcToolInfo
        inventoryId  = $Authorization.inventoryId
        deviceSerial = $Authorization.deviceSerial
        authorizationRef = $Authorization.authorizedAt
        driveSerial  = ($DriveSerial -replace '\s', '').ToUpperInvariant()
        driveModel   = $DriveModel
        method       = $m.id
        methodLabel  = $m.label
        nistCategory = $m.nistCategory
        standardReference = $Config.standardReference
        sanitizationTool  = $Tool
        sanitizationToolVersion = $ToolVersion
        startedAt    = $(if ($StartedAt) { $StartedAt.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
        completedAt  = $(if ($CompletedAt) { $CompletedAt.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
        verificationMethod = $VerificationMethod
        result       = $Result
        evidence     = $evidence
        technician   = $Technician
        recordedAt   = Get-LcIsoNow
    }
}

function Get-LcSanitizationCoverage {
    <# Checks every internal drive against Verified sanitization records by serial number. #>
    param($Storage, $Records)
    $recs = @(ConvertTo-LcArray $Records | Where-Object { (Get-LcProp $_ 'result') -eq 'Verified' })
    $out = @()
    foreach ($d in (ConvertTo-LcArray $Storage)) {
        $sn = ([string]$d.serialNumber -replace '\s', '').ToUpperInvariant()
        $match = $null
        foreach ($r in $recs) { if ($sn -and $r.driveSerial -eq $sn) { $match = $r } }
        $out += [pscustomobject][ordered]@{
            driveSerial = $sn; model = $d.model; covered = [bool]$match
            method = $(if ($match) { $match.method } else { $null })
            nistCategory = $(if ($match) { $match.nistCategory } else { $null })
            completedAt = $(if ($match) { $match.completedAt } else { $null })
        }
    }
    return $out
}

# ---------------------------------------------------------------------------
# Assessment and grading (pure, deterministic)
# ---------------------------------------------------------------------------

function Get-LcWorstGrade {
    param([string[]]$Grades)
    $order = @{ 'A' = 1; 'B' = 2; 'C' = 3 }
    $worst = $null
    foreach ($g in $Grades) {
        if (-not $g -or -not $order.ContainsKey($g)) { continue }
        if ($null -eq $worst -or $order[$g] -gt $order[$worst]) { $worst = $g }
    }
    return $worst
}

function Get-LcAssessment {
    param([Parameter(Mandatory)]$Record, $Checklist, $SanitizationRecords, [Parameter(Mandatory)]$Config)
    $g = $Config.grading
    $blockers = New-Object System.Collections.ArrayList
    $repairs = New-Object System.Collections.ArrayList
    $advisories = New-Object System.Collections.ArrayList

    # Management locks (automated)
    $sec = $Record.security
    if ($sec.autopilotTenantDomain -or $sec.autopilotTenantId) { [void]$blockers.Add("Autopilot profile from tenant '$($sec.autopilotTenantDomain)' found. Ask the seller to deregister the serial before sale.") }
    if ($sec.azureAdJoined) { [void]$blockers.Add("Device is Entra ID (Azure AD) joined to '$($sec.tenantName)'. Remove and reinstall cleanly.") }
    if ($sec.domainJoined) { [void]$blockers.Add('Device is joined to an Active Directory domain. Reinstall cleanly.') }
    if ((ConvertTo-LcArray $sec.mdmEnrollments).Count -gt 0) { [void]$blockers.Add('MDM enrollment present on this Windows install. Reinstall cleanly and confirm the seller released the device.') }

    # Storage (automated)
    $storage = ConvertTo-LcArray $Record.storage
    if ($storage.Count -eq 0) { [void]$repairs.Add('No internal drive detected. Fit a drive.') }
    foreach ($d in $storage) {
        if ($d.healthStatus -and $d.healthStatus -ne 'Healthy') { [void]$blockers.Add("Drive $($d.model) reports health '$($d.healthStatus)'. Replace before sale.") }
        if ($null -ne $d.wearPct) {
            if ([double]$d.wearPct -ge [double]$g.storage.wearFailPct) { [void]$repairs.Add("Drive $($d.model) wear $($d.wearPct)%. Replace the drive.") }
            elseif ([double]$d.wearPct -ge [double]$g.storage.wearWarnPct) { [void]$advisories.Add("Drive $($d.model) wear $($d.wearPct)%. Consider replacing.") }
        }
        if ($null -ne $d.temperatureC -and [double]$d.temperatureC -gt [double]$g.storage.maxTemperatureC) { [void]$advisories.Add("Drive $($d.model) temperature $($d.temperatureC) C. Check cooling.") }
        if (([double](Get-LcProp $d 'readErrorsUncorrected' 0)) -gt 0 -or ([double](Get-LcProp $d 'writeErrorsUncorrected' 0)) -gt 0) { [void]$repairs.Add("Drive $($d.model) has uncorrected read/write errors. Replace the drive.") }
        if ($d.type -eq 'HDD') { [void]$advisories.Add('Hard disk fitted. Upgrading to an SSD will make the laptop sell faster.') }
        if (-not $d.reliabilityCollected) { [void]$advisories.Add("Wear and error counters for $($d.model) not collected (run as administrator).") }
    }

    # Event-log health signals (automated)
    $h = $Record.health
    if ($null -ne $h.diskErrors -and [int]$h.diskErrors -ge [int]$g.events.diskErrorWarnCount) { [void]$repairs.Add("$($h.diskErrors) disk error event(s) in the last $($h.lookbackDays) days. Investigate drive and cable.") }
    if ($null -ne $h.wheaErrors -and [int]$h.wheaErrors -ge [int]$g.events.wheaErrorWarnCount) { [void]$repairs.Add("$($h.wheaErrors) hardware (WHEA) error event(s). Investigate CPU, RAM or board.") }
    if ($null -ne $h.unexpectedShutdowns -and [int]$h.unexpectedShutdowns -ge [int]$g.events.unexpectedShutdownWarnCount) { [void]$advisories.Add("$($h.unexpectedShutdowns) unexpected shutdowns logged. Check battery, charger and thermals.") }
    if ($h.memoryDiagnostic -eq 'Errors found') { [void]$repairs.Add('Windows Memory Diagnostic found errors. Replace RAM.') }
    elseif ($h.memoryDiagnostic -eq 'Not run') { [void]$advisories.Add('Windows Memory Diagnostic has not been run on this install (mdsched.exe).') }

    # Battery (automated)
    $bat = $Record.battery
    $batteryGrade = $null
    if (-not $bat.present) { [void]$repairs.Add('No battery detected. Fit a battery.') }
    elseif ($null -eq $bat.healthPct) { [void]$advisories.Add('Battery capacity could not be read.') }
    else {
        $hp = [math]::Min(100, [double]$bat.healthPct)
        if ($hp -ge [double]$g.battery.goodMinHealthPct) { $batteryGrade = 'A' }
        elseif ($hp -ge [double]$g.battery.fairMinHealthPct) { $batteryGrade = 'B' }
        else { $batteryGrade = 'C'; [void]$repairs.Add("Battery health $($bat.healthPct)%. Replace the battery or disclose clearly.") }
    }

    # Memory, licence, compatibility (automated)
    if ([int]$Record.memory.totalGB -lt [int]$g.recommendedMinRamGB) { [void]$advisories.Add("Only $($Record.memory.totalGB) GB RAM. Upgrade to $($g.recommendedMinRamGB) GB or more if a slot is free.") }
    if (-not $Record.license.windowsActivated) { [void]$advisories.Add('Windows is not activated. Use the OEM licence in firmware or a legal licence before sale.') }
    if ($Record.compatibility.windows11 -eq 'Likely unsupported') { [void]$advisories.Add('Probably not Windows 11 compatible. Price and describe accordingly.') }
    if ($Record.collection.errors.Count -gt 0) { [void]$advisories.Add("$($Record.collection.errors.Count) collection step(s) failed; see report.") }

    # Technician checklist
    $cosmeticGrades = @()
    $notChecked = 0
    if ($Checklist) {
        foreach ($i in $Checklist.items) {
            if ($i.result -eq 'NotChecked') { $notChecked++; continue }
            if ($i.category -eq 'cosmetic') { $cosmeticGrades += $i.result; continue }
            if ($i.result -eq 'Fail') {
                $text = "$($i.label)"; if ($i.note) { $text += " - $($i.note)" }
                if ($i.category -eq 'security') { [void]$blockers.Add("Security check failed: $text") }
                elseif ($i.critical) { [void]$repairs.Add("Critical fault: $text") }
                else { [void]$repairs.Add("Fault: $text (fix or disclose)") }
            }
        }
        if ($notChecked -gt 0) { [void]$blockers.Add("$notChecked checklist item(s) not checked by a technician.") }
    } else {
        [void]$blockers.Add('Technician checklist not completed.')
    }
    $cosmeticGrade = Get-LcWorstGrade -Grades $cosmeticGrades

    # Sanitization
    $coverage = Get-LcSanitizationCoverage -Storage $storage -Records $SanitizationRecords
    foreach ($c in $coverage) {
        if (-not $c.covered) { [void]$blockers.Add("No verified sanitization record for drive $($c.model) (serial $($c.driveSerial)).") }
    }

    $overall = Get-LcWorstGrade -Grades @($cosmeticGrade, $batteryGrade)
    $status = 'Ready for final QC'
    if ($blockers.Count -gt 0) { $status = 'On hold' }
    elseif (@($repairs | Where-Object { $_ -like 'Critical fault*' -or $_ -like 'No *' -or $_ -like '*Replace the drive*' }).Count -gt 0) { $status = 'Repair required' }
    elseif ($repairs.Count -gt 0) { $status = 'Repair or disclose' }

    return [pscustomobject][ordered]@{
        status        = $status
        saleReady     = ($status -eq 'Ready for final QC')
        overallGrade  = $overall
        cosmeticGrade = $cosmeticGrade
        batteryGrade  = $batteryGrade
        blockers      = @($blockers)
        repairs       = @($repairs)
        advisories    = @($advisories)
        sanitization  = $coverage
        gradingRules  = 'Overall grade = worst of cosmetic grade and battery grade. Final QC is always a human decision.'
    }
}

# ---------------------------------------------------------------------------
# Output documents
# ---------------------------------------------------------------------------

function New-LcResultDocument {
    param([Parameter(Mandatory)][string]$InventoryId, [Parameter(Mandatory)]$Record, $Checklist, [Parameter(Mandatory)]$Assessment, $SanitizationRecords, [hashtable]$Refs)
    if (-not $Refs) { $Refs = @{} }
    return [pscustomobject][ordered]@{
        tool        = Get-LcToolInfo
        inventoryId = $InventoryId
        generatedAt = Get-LcIsoNow
        simulated   = [bool]$Record.collection.simulated
        references  = [pscustomobject][ordered]@{ supplierRef = $Refs['SupplierRef']; purchaseRef = $Refs['PurchaseRef'] }
        device      = $Record
        checklist   = $Checklist
        sanitizationRecords = @(ConvertTo-LcArray $SanitizationRecords)
        assessment  = $Assessment
    }
}

function Get-LcSpecLine {
    param($Doc)
    $r = $Doc.device
    $st = @(ConvertTo-LcArray $r.storage | ForEach-Object { "$($_.sizeGB) GB $($_.type)" }) -join ' + '
    $parts = @("$($r.device.manufacturer) $($r.device.model)", $r.cpu.name, "$($r.memory.totalGB) GB RAM", $st)
    if ($r.display.diagonalInches) { $parts += "$($r.display.diagonalInches)`" display" }
    return ($parts | Where-Object { $_ }) -join ' | '
}

$script:LcCss = @'
body{font-family:Segoe UI,Arial,sans-serif;color:#1d2430;margin:24px;font-size:13px}
h1{font-size:20px;margin:0 0 4px} h2{font-size:15px;margin:22px 0 8px;border-bottom:1px solid #d9dee7;padding-bottom:4px}
table{border-collapse:collapse;width:100%;margin:6px 0} th,td{text-align:left;padding:5px 8px;border-bottom:1px solid #eceff4;vertical-align:top}
th{background:#f4f6f9;font-weight:600} .muted{color:#667085} .pill{display:inline-block;padding:2px 8px;border-radius:10px;font-weight:600;font-size:12px}
.ok{background:#e5f5ea;color:#1a7f37} .warn{background:#fff4e0;color:#9a6700} .bad{background:#fde8e8;color:#b42318} .info{background:#eaf1fb;color:#1f4f99}
.banner{background:#b42318;color:#fff;padding:8px 12px;font-weight:700;margin-bottom:12px}
ul{margin:4px 0 4px 18px;padding:0}
'@

function Get-LcStatusClass {
    param([string]$Status)
    switch ($Status) { 'Ready for final QC' { 'ok' } 'On hold' { 'bad' } default { 'warn' } }
}

function New-LcTechnicianReportHtml {
    param([Parameter(Mandatory)]$Doc)
    $e = { param($v) ConvertTo-LcHtmlText $v }
    $r = $Doc.device; $a = $Doc.assessment
    $sb = New-Object System.Text.StringBuilder
    $row = { param($k, $v, $src) [void]$sb.Append("<tr><th>$(& $e $k)</th><td>$(& $e $v)</td><td class='muted'>$(& $e $src)</td></tr>") }
    $list = { param($title, $items, $cls)
        [void]$sb.Append("<h2>$(& $e $title)</h2>")
        $arr = ConvertTo-LcArray $items
        if ($arr.Count -eq 0) { [void]$sb.Append("<p class='muted'>None</p>") }
        else { [void]$sb.Append('<ul>'); foreach ($x in $arr) { [void]$sb.Append("<li><span class='pill $cls'>&#9679;</span> $(& $e $x)</li>") }; [void]$sb.Append('</ul>') }
    }

    [void]$sb.Append("<!DOCTYPE html><html><head><meta charset='utf-8'><title>LaptopCheck report $(& $e $Doc.inventoryId)</title><style>$script:LcCss</style></head><body>")
    if ($Doc.simulated) { [void]$sb.Append("<div class='banner'>SIMULATED DATA - not a real device. Do not use for sale or certification.</div>") }
    [void]$sb.Append("<h1>LaptopCheck diagnostic report</h1><div class='muted'>$(& $e $Doc.inventoryId) &middot; generated $(& $e $Doc.generatedAt) &middot; $(& $e $Doc.tool.name) $(& $e $Doc.tool.version)</div>")
    [void]$sb.Append("<p><span class='pill $(Get-LcStatusClass $a.status)'>$(& $e $a.status)</span> &nbsp; Overall grade: <b>$(& $e $(if ($a.overallGrade) { $a.overallGrade } else { 'n/a' }))</b> &nbsp; Cosmetic: $(& $e $a.cosmeticGrade) &nbsp; Battery: $(& $e $a.batteryGrade)</p>")
    [void]$sb.Append("<p>$(& $e (Get-LcSpecLine $Doc))</p>")

    & $list 'Blockers (cannot be sold until resolved)' $a.blockers 'bad'
    & $list 'Repairs' $a.repairs 'warn'
    & $list 'Advisories' $a.advisories 'info'

    [void]$sb.Append("<h2>Device</h2><table><tr><th>Item</th><th>Value</th><th>Source</th></tr>")
    & $row 'Manufacturer / model' "$($r.device.manufacturer) $($r.device.model) ($($r.device.machineType))" 'Automated'
    & $row 'Serial number' $r.device.serialNumber 'Automated'
    & $row 'BIOS' "$($r.device.biosVersion) ($($r.device.biosDate))" 'Automated'
    & $row 'CPU' "$($r.cpu.name) - $($r.cpu.generationLabel), $($r.cpu.cores) cores / $($r.cpu.threads) threads" 'Automated'
    & $row 'RAM' "$($r.memory.totalGB) GB in $(@(ConvertTo-LcArray $r.memory.modules).Count) module(s), $($r.memory.slots) slot(s)" 'Automated'
    foreach ($d in (ConvertTo-LcArray $r.storage)) {
        & $row "Drive $($d.deviceId)" "$($d.model), $($d.sizeGB) GB $($d.type), health $($d.healthStatus), wear $($d.wearPct)%, $($d.powerOnHours) power-on hours, serial $($d.serialNumber)" 'Automated'
    }
    & $row 'Display' "$($r.display.diagonalInches) in, current resolution $($r.display.currentResolution)" 'Automated'
    foreach ($gp in (ConvertTo-LcArray $r.gpu)) { & $row 'GPU' "$($gp.name) (driver $($gp.driverVersion))" 'Automated' }
    & $row 'Battery' "Health $($r.battery.healthPct)% (wear $($r.battery.wearPct)%), $($r.battery.fullCharge_mWh) / $($r.battery.designCapacity_mWh) mWh, cycles $($r.battery.cycleCount), $($r.battery.count) pack(s)" $r.battery.source
    & $row 'Windows' "$($r.os.caption) build $($r.os.build); activated: $($r.license.windowsActivated); OEM key in firmware: $($r.license.oemKeyInFirmware) $($r.license.oemKeyDescription)" 'Automated'
    & $row 'Windows 11' "$($r.compatibility.windows11). $($r.compatibility.note)" 'Indicative'
    [void]$sb.Append('</table>')

    [void]$sb.Append("<h2>Security and management locks</h2><table><tr><th>Check</th><th>Value</th><th>Source</th></tr>")
    & $row 'Firmware / Secure Boot' "$($r.security.firmwareType) / $($r.security.secureBoot)" 'Automated'
    & $row 'TPM' "$($r.security.tpm) $($r.security.tpmVersion)" 'Automated'
    & $row 'BitLocker (C:)' $r.security.bitlockerC 'Automated'
    & $row 'Entra ID joined' "$($r.security.azureAdJoined) $($r.security.tenantName)" 'Automated (dsregcmd)'
    & $row 'AD domain joined' $r.security.domainJoined 'Automated'
    & $row 'MDM enrollments' (@(ConvertTo-LcArray $r.security.mdmEnrollments | ForEach-Object { $_.provider }) -join ', ') 'Automated (registry)'
    & $row 'Autopilot profile cache' "$($r.security.autopilotTenantDomain) $($r.security.autopilotTenantId)" 'Automated (registry). Definitive check: OOBE on a clean install.'
    [void]$sb.Append('</table>')

    [void]$sb.Append("<h2>Health signals (last $(& $e $r.health.lookbackDays) days)</h2><table><tr><th>Signal</th><th>Value</th><th>Source</th></tr>")
    & $row 'Disk error events' $r.health.diskErrors 'Automated (System log)'
    & $row 'Hardware (WHEA) errors' $r.health.wheaErrors 'Automated (System log)'
    & $row 'Unexpected shutdowns' $r.health.unexpectedShutdowns 'Automated (System log)'
    & $row 'Windows Memory Diagnostic' "$($r.health.memoryDiagnostic) $($r.health.memoryDiagnosticAt)" 'Automated (System log)'
    & $row 'Camera / Bluetooth / Audio / Wi-Fi' "$($r.peripherals.camera) / $($r.peripherals.bluetooth) / $($r.peripherals.audio) / $($r.peripherals.wifi)" 'Automated (presence only)'
    [void]$sb.Append('</table>')

    [void]$sb.Append("<h2>Technician checks</h2>")
    if ($Doc.checklist) {
        [void]$sb.Append("<p class='muted'>Technician: $(& $e $Doc.checklist.technician) &middot; $(& $e $Doc.checklist.completedAt)</p><table><tr><th>Check</th><th>Category</th><th>Result</th><th>Note</th></tr>")
        foreach ($i in $Doc.checklist.items) {
            $cls = 'ok'; if ($i.result -eq 'Fail' -or $i.result -eq 'C') { $cls = 'bad' } elseif ($i.result -eq 'NotChecked' -or $i.result -eq 'B') { $cls = 'warn' } elseif ($i.result -eq 'NA') { $cls = 'info' }
            [void]$sb.Append("<tr><td>$(& $e $i.label)</td><td>$(& $e $i.category)</td><td><span class='pill $cls'>$(& $e $i.result)</span></td><td>$(& $e $i.note)</td></tr>")
        }
        [void]$sb.Append('</table>')
    } else { [void]$sb.Append("<p class='muted'>Not completed.</p>") }

    [void]$sb.Append("<h2>Data sanitization</h2><table><tr><th>Drive serial</th><th>Model</th><th>Covered</th><th>Method</th><th>NIST category</th><th>Completed</th></tr>")
    foreach ($c in (ConvertTo-LcArray $a.sanitization)) {
        $cls = 'bad'; if ($c.covered) { $cls = 'ok' }
        [void]$sb.Append("<tr><td>$(& $e $c.driveSerial)</td><td>$(& $e $c.model)</td><td><span class='pill $cls'>$(& $e $c.covered)</span></td><td>$(& $e $c.method)</td><td>$(& $e $c.nistCategory)</td><td>$(& $e $c.completedAt)</td></tr>")
    }
    [void]$sb.Append('</table>')

    if ($r.collection.errors.Count -gt 0) { & $list 'Collection errors' $r.collection.errors 'warn' }
    [void]$sb.Append("<p class='muted'>Automated = read from the device by LaptopCheck. Technician = checked by a person. $(& $e $a.gradingRules)</p></body></html>")
    return $sb.ToString()
}

function New-LcCertificateHtml {
    <# Customer-facing certificate. Only states what was measured or verified. #>
    param([Parameter(Mandatory)]$Doc, [Parameter(Mandatory)]$Config)
    $e = { param($v) ConvertTo-LcHtmlText $v }
    $r = $Doc.device; $a = $Doc.assessment
    $passed = @(); $checkedBy = ''
    if ($Doc.checklist) {
        $checkedBy = $Doc.checklist.technician
        $passed = @($Doc.checklist.items | Where-Object { $_.category -eq 'functional' -and $_.result -eq 'Pass' } | ForEach-Object { ($_.label -split ':')[0] -replace ' \(.*$', '' })
    }
    $sanCovered = @(ConvertTo-LcArray $a.sanitization)
    $allCovered = ($sanCovered.Count -gt 0) -and (@($sanCovered | Where-Object { -not $_.covered }).Count -eq 0)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<!DOCTYPE html><html><head><meta charset='utf-8'><title>Inspection certificate $(& $e $Doc.inventoryId)</title><style>$script:LcCss .cert{max-width:720px;margin:auto;border:2px solid #1d2430;padding:28px} .big{font-size:26px;font-weight:700}</style></head><body><div class='cert'>")
    if ($Doc.simulated) { [void]$sb.Append("<div class='banner'>SAMPLE - SIMULATED DATA. NOT A VALID CERTIFICATE.</div>") }
    if (-not $a.saleReady) { [void]$sb.Append("<div class='banner'>DRAFT - device status is '$(& $e $a.status)'. Not valid until all blockers are cleared.</div>") }
    [void]$sb.Append("<div class='muted'>$(& $e $Config.brandName)</div><h1>Inspection &amp; Refurbishment Certificate</h1><div class='muted'>Certificate ID $(& $e $Doc.inventoryId) &middot; issued $(& $e ($Doc.generatedAt.Substring(0,10)))</div>")
    [void]$sb.Append("<p class='big'>$(& $e "$($r.device.manufacturer) $($r.device.model)")</p>")
    [void]$sb.Append("<table><tr><th>Serial number</th><td>$(& $e $r.device.serialNumber)</td></tr><tr><th>Processor</th><td>$(& $e $r.cpu.name)</td></tr><tr><th>Memory</th><td>$(& $e $r.memory.totalGB) GB</td></tr>")
    foreach ($d in (ConvertTo-LcArray $r.storage)) { [void]$sb.Append("<tr><th>Storage</th><td>$(& $e $d.sizeGB) GB $(& $e $d.type) (health: $(& $e $d.healthStatus))</td></tr>") }
    if ($r.display.diagonalInches) { [void]$sb.Append("<tr><th>Display</th><td>$(& $e $r.display.diagonalInches)-inch</td></tr>") }
    if ($null -ne $r.battery.healthPct) { [void]$sb.Append("<tr><th>Battery health</th><td>$(& $e ([math]::Min(100,[double]$r.battery.healthPct)))% of original capacity (measured)</td></tr>") }
    [void]$sb.Append("<tr><th>Condition grade</th><td>$(& $e $a.overallGrade) (cosmetic $(& $e $a.cosmeticGrade), battery $(& $e $a.batteryGrade))</td></tr>")
    if ($r.license.windowsActivated) { [void]$sb.Append("<tr><th>Windows</th><td>$(& $e $r.os.caption), activated</td></tr>") }
    [void]$sb.Append('</table>')
    if ($passed.Count -gt 0) { [void]$sb.Append("<h2>Functional checks passed</h2><p>$(& $e ($passed -join ', '))</p>") }
    [void]$sb.Append('<h2>Data sanitization</h2>')
    if ($allCovered) {
        foreach ($c in $sanCovered) {
            if ($c.method -eq 'New-Replacement-Drive') { [void]$sb.Append("<p>Drive $(& $e $c.driveSerial): new replacement drive fitted.</p>") }
            else { [void]$sb.Append("<p>Drive $(& $e $c.driveSerial): sanitized by $(& $e $c.method) ($(& $e $Config.standardReference) $(& $e $c.nistCategory)), completed $(& $e $c.completedAt). Verification evidence on file.</p>") }
        }
    } else { [void]$sb.Append("<p class='bad pill'>Not certified: one or more drives have no verified sanitization record.</p>") }
    [void]$sb.Append("<p class='muted'>Inspected by $(& $e $checkedBy). Warranty terms are stated on your invoice. This certificate reports measurements and checks made on the date above.</p></div></body></html>")
    return $sb.ToString()
}

function New-LcRepairChecklistMarkdown {
    param([Parameter(Mandatory)]$Doc)
    $a = $Doc.assessment
    $lines = @("# Repair and defect checklist - $($Doc.inventoryId)", '', (Get-LcSpecLine $Doc), '', "Status: **$($a.status)**", '')
    $sections = @(@('Blockers (resolve before sale)', $a.blockers), @('Repairs', $a.repairs), @('Advisories', $a.advisories))
    foreach ($s in $sections) {
        $lines += "## $($s[0])"; $lines += ''
        $arr = ConvertTo-LcArray $s[1]
        if ($arr.Count -eq 0) { $lines += '- None' } else { foreach ($x in $arr) { $lines += "- [ ] $x" } }
        $lines += ''
    }
    $lines += '| Part used | Part cost (Rs) | Labour (min) | Done by | Date |'
    $lines += '| --- | --- | --- | --- | --- |'
    $lines += '|  |  |  |  |  |'
    return ($lines -join "`n")
}

function Add-LcInventoryRegisterRow {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Doc, [string]$ReportPath)
    $r = $Doc.device; $a = $Doc.assessment
    $st = ConvertTo-LcArray $r.storage
    $row = [pscustomobject][ordered]@{
        InventoryId = $Doc.inventoryId; Serial = $r.device.serialNumber; Manufacturer = $r.device.manufacturer; Model = $r.device.model
        Cpu = $r.cpu.name; CpuGeneration = $r.cpu.generationLabel; RamGB = $r.memory.totalGB
        StorageGB = (($st | ForEach-Object { $_.sizeGB }) -join '+'); StorageType = (($st | ForEach-Object { $_.type }) -join '+')
        BatteryHealthPct = $r.battery.healthPct; CosmeticGrade = $a.cosmeticGrade; OverallGrade = $a.overallGrade; Status = $a.status
        Blockers = @($a.blockers).Count; Repairs = @($a.repairs).Count; SupplierRef = $Doc.references.supplierRef; PurchaseRef = $Doc.references.purchaseRef
        Technician = $(if ($Doc.checklist) { $Doc.checklist.technician } else { '' }); InspectedAt = $Doc.generatedAt; Simulated = $Doc.simulated; ReportPath = $ReportPath
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (Test-Path -LiteralPath $Path) { $row | Export-Csv -LiteralPath $Path -NoTypeInformation -Append -Encoding UTF8 }
    else { $row | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 }
    return $row
}

function Find-LcInventoryIdBySerial {
    param([Parameter(Mandatory)][string]$OutputRoot, [Parameter(Mandatory)][string]$Serial)
    $sn = ($Serial -replace '\s', '').ToUpperInvariant()
    if (-not (Test-Path -LiteralPath $OutputRoot)) { return $null }
    foreach ($f in (Get-ChildItem -LiteralPath $OutputRoot -Recurse -Filter '*_sanitization-authorization.json' -ErrorAction SilentlyContinue)) {
        $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        if ($j.deviceSerial -eq $sn) { return $j.inventoryId }
    }
    $reg = Join-Path $OutputRoot 'inventory-register.csv'
    if (Test-Path -LiteralPath $reg) {
        $hit = Import-Csv -LiteralPath $reg | Where-Object { ($_.Serial -replace '\s', '').ToUpperInvariant() -eq $sn } | Select-Object -Last 1
        if ($hit) { return $hit.InventoryId }
    }
    return $null
}

function Get-LcSanitizationRecordsFor {
    param([Parameter(Mandatory)][string]$DeviceFolder)
    $out = @()
    if (-not (Test-Path -LiteralPath $DeviceFolder)) { return $out }
    foreach ($f in (Get-ChildItem -LiteralPath $DeviceFolder -Filter '*_sanitization-record-*.json' -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $out += (Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json)
    }
    return $out
}

function Convert-LcHtmlToPdf {
    <# Uses Microsoft Edge (installed on Windows 10/11) in headless mode to print HTML to PDF. #>
    param([Parameter(Mandatory)][string]$HtmlPath, [Parameter(Mandatory)][string]$PdfPath)
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe') }
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ($pf86) { $candidates += (Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe') }
    $edge = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $edge) { Write-Warning 'Microsoft Edge not found; PDF not created. Open the HTML certificate and print to PDF.'; return $false }
    $uri = ([System.Uri](Resolve-Path -LiteralPath $HtmlPath).Path).AbsoluteUri
    $p = Start-Process -FilePath $edge -ArgumentList @('--headless', '--disable-gpu', '--no-pdf-header-footer', "--print-to-pdf=`"$PdfPath`"", $uri) -Wait -PassThru -WindowStyle Hidden
    return (Test-Path -LiteralPath $PdfPath)
}

Export-ModuleMember -Function *-Lc*
