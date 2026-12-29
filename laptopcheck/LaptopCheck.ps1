#Requires -Version 5.1
<#
.SYNOPSIS
    LaptopCheck: inspect a laptop, record data sanitization, and produce reports.

.DESCRIPTION
    Modes
      Inspect                Read hardware, battery, drive health and management locks from THIS
                             laptop, run the technician checklist, grade it, and write the JSON
                             record, technician report, certificate and repair list.
      AuthorizeSanitization  Record the technician's authorization BEFORE wiping (serial check,
                             ownership reference, typed confirmation). Wipes nothing.
      RecordSanitization     Record a wipe already done from boot media, with evidence files
                             (hashed). Wipes nothing.
      Rebuild                Regenerate reports from a saved raw-data file and checklist.

    Inspect only READS from the laptop. It never changes settings, never reads the previous
    owner's files and never wipes anything. Output goes to -OutputRoot (default: .\reports next
    to this script, so a USB stick keeps everything). A transcript log is written by default.

.EXAMPLE
    .\LaptopCheck.ps1 -Technician Rehan -SupplierRef LEAD-12 -PurchaseRef INV-881 -Pdf
.EXAMPLE
    .\LaptopCheck.ps1 -Mode AuthorizeSanitization -InventoryId LC-20261207-PF1ABCDE -LabelSerial PF1ABCDE -BiosSerial PF1ABCDE -OwnershipRef INV-881 -Technician Rehan
.EXAMPLE
    .\LaptopCheck.ps1 -Mode RecordSanitization -InventoryId LC-20261207-PF1ABCDE -Method NVMe-Sanitize-Crypto -Tool "Vendor tool" -ToolVersion 2.1 -DriveSerial S4EVNF0M123 -Result Verified -VerificationMethod "Tool report + sample read" -EvidenceFiles .\wipe-log.txt -Technician Rehan
#>
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'AuthorizeSanitization', 'RecordSanitization', 'Rebuild')]
    [string]$Mode = 'Inspect',
    [string]$InventoryId,
    [string]$OutputRoot,
    [string]$ConfigFile,
    [string]$Technician,
    [string]$SupplierRef,
    [string]$PurchaseRef,
    [string]$ChecklistFile,
    [string]$RawDataFile,
    [switch]$SaveRawData,
    [switch]$Pdf,
    [switch]$DryRun,
    [switch]$NoTranscript,
    # Sanitization
    [string]$LabelSerial,
    [string]$BiosSerial,
    [string]$OwnershipRef,
    [string]$ConfirmationText,
    [string]$Method,
    [string]$Tool,
    [string]$ToolVersion,
    [string]$DriveSerial,
    [string]$DriveModel,
    [datetime]$StartedAt,
    [datetime]$CompletedAt,
    [string]$VerificationMethod,
    [ValidateSet('Verified', 'Failed', 'Unverifiable')]
    [string]$Result,
    [string[]]$EvidenceFiles
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'src\LaptopCheck.psm1') -Force
if (-not $OutputRoot) { $OutputRoot = Join-Path $here 'reports' }
if (-not $ConfigFile) { $ConfigFile = Join-Path $here 'config\laptopcheck.config.json' }
$config = Get-LcConfig -Path $ConfigFile

$transcriptStarted = $false
if (-not $NoTranscript -and -not $DryRun) {
    $logDir = Join-Path $OutputRoot 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $log = Join-Path $logDir ("LaptopCheck_{0}_{1}.log" -f $Mode, (Get-Date).ToString('yyyyMMdd-HHmmss'))
    Start-Transcript -LiteralPath $log | Out-Null
    $transcriptStarted = $true
}

try {
    switch ($Mode) {
        'AuthorizeSanitization' {
            if (-not $BiosSerial -and (Test-LcIsWindows)) { $BiosSerial = (Get-CimInstance Win32_BIOS).SerialNumber }
            foreach ($required in @('LabelSerial', 'BiosSerial', 'OwnershipRef')) {
                if (-not (Get-Variable -Name $required -ValueOnly)) { throw "-$required is required for AuthorizeSanitization." }
            }
            if (-not $Technician) { $Technician = Read-Host 'Technician name' }
            $sn = ($BiosSerial -replace '\s', '').ToUpperInvariant()
            if (-not $InventoryId) { $InventoryId = New-LcInventoryId -Serial $sn }
            if (-not $ConfirmationText) { $ConfirmationText = Read-Host "Type exactly: AUTHORIZE $sn" }
            $auth = New-LcSanitizationAuthorization -InventoryId $InventoryId -DeviceSerialFromBios $BiosSerial -DeviceSerialFromLabel $LabelSerial -OwnershipRef $OwnershipRef -Technician $Technician -ConfirmationText $ConfirmationText
            $path = Join-Path (Join-Path $OutputRoot $InventoryId) "$($InventoryId)_sanitization-authorization.json"
            if ($DryRun) { Write-Host "DRY RUN: would write $path"; $auth | ConvertTo-Json -Depth 6 }
            else { Write-LcUtf8File -Path $path -Content ($auth | ConvertTo-Json -Depth 6); Write-Host "Authorization recorded: $path" }
            Write-Host 'Now sanitize the drive from boot media (vendor secure erase / sanitize). LaptopCheck does not wipe drives.'
        }
        'RecordSanitization' {
            if (-not $InventoryId) { throw '-InventoryId is required.' }
            $folder = Join-Path $OutputRoot $InventoryId
            $authPath = Join-Path $folder "$($InventoryId)_sanitization-authorization.json"
            if (-not (Test-Path -LiteralPath $authPath)) { throw "No authorization found at $authPath. Run -Mode AuthorizeSanitization first." }
            $auth = Get-Content -LiteralPath $authPath -Raw | ConvertFrom-Json
            if (-not $Technician) { $Technician = Read-Host 'Technician name' }
            $params = @{ Authorization = $auth; Config = $config; Method = $Method; DriveSerial = $DriveSerial; DriveModel = $DriveModel; Tool = $Tool; ToolVersion = $ToolVersion; VerificationMethod = $VerificationMethod; Result = $Result; EvidenceFiles = $EvidenceFiles; Technician = $Technician }
            if ($PSBoundParameters.ContainsKey('StartedAt')) { $params.StartedAt = $StartedAt }
            if ($PSBoundParameters.ContainsKey('CompletedAt')) { $params.CompletedAt = $CompletedAt }
            $rec = New-LcSanitizationRecord @params
            $n = @(Get-ChildItem -LiteralPath $folder -Filter '*_sanitization-record-*.json' -ErrorAction SilentlyContinue).Count + 1
            $path = Join-Path $folder ("{0}_sanitization-record-{1:D2}.json" -f $InventoryId, $n)
            if ($DryRun) { Write-Host "DRY RUN: would write $path"; $rec | ConvertTo-Json -Depth 6 }
            else {
                Write-LcUtf8File -Path $path -Content ($rec | ConvertTo-Json -Depth 6)
                $evDir = Join-Path $folder 'evidence'
                foreach ($f in @($EvidenceFiles)) { if ($f) { if (-not (Test-Path $evDir)) { New-Item -ItemType Directory -Path $evDir | Out-Null }; Copy-Item -LiteralPath $f -Destination $evDir -Force } }
                Write-Host "Sanitization recorded ($Result): $path"
            }
        }
        default {
            # Inspect and Rebuild share the same pipeline; only the data source differs.
            if ($Mode -eq 'Rebuild' -and -not $RawDataFile) { throw 'Rebuild needs -RawDataFile.' }
            if ($RawDataFile) {
                $raw = Get-Content -LiteralPath $RawDataFile -Raw | ConvertFrom-Json
                Write-Host "Using saved raw data: $RawDataFile (simulated: $($raw.simulated))"
            } else {
                if (-not (Test-LcIsAdmin)) { Write-Warning 'Not running as administrator: TPM, Secure Boot, drive wear and BitLocker will be missing.' }
                Write-Host 'Collecting hardware data (read-only)...'
                $raw = Get-LcRawData -EventLookbackDays ([int]$config.grading.events.lookbackDays)
            }
            $record = ConvertTo-LcDeviceRecord -Raw $raw -Config $config
            $serial = $record.device.serialNumber
            if (-not $InventoryId) {
                $existing = $null
                if ($serial) { $existing = Find-LcInventoryIdBySerial -OutputRoot $OutputRoot -Serial $serial }
                if ($existing) { $InventoryId = $existing } else { $InventoryId = New-LcInventoryId -Serial $serial }
            }
            Write-Host ("Device: {0} {1}, serial {2}, inventory {3}" -f $record.device.manufacturer, $record.device.model, $serial, $InventoryId)

            if ($ChecklistFile) { $checklist = Import-LcChecklistFile -Path $ChecklistFile -Config $config }
            elseif ($Mode -eq 'Inspect' -and -not $RawDataFile) { $checklist = Invoke-LcTechnicianChecklist -Config $config -Technician $Technician }
            else { $checklist = $null }

            $folder = Join-Path $OutputRoot $InventoryId
            $sanitization = Get-LcSanitizationRecordsFor -DeviceFolder $folder
            $assessment = Get-LcAssessment -Record $record -Checklist $checklist -SanitizationRecords $sanitization -Config $config
            $doc = New-LcResultDocument -InventoryId $InventoryId -Record $record -Checklist $checklist -Assessment $assessment -SanitizationRecords $sanitization -Refs @{ SupplierRef = $SupplierRef; PurchaseRef = $PurchaseRef }

            Write-Host ''
            Write-Host ("Status: {0} | Grade: {1} | Blockers: {2} | Repairs: {3}" -f $assessment.status, $assessment.overallGrade, @($assessment.blockers).Count, @($assessment.repairs).Count)
            foreach ($b in @($assessment.blockers)) { Write-Host "  BLOCKER: $b" }

            if ($DryRun) { Write-Host 'DRY RUN: no files written.'; return }
            $base = Join-Path $folder $InventoryId
            Write-LcUtf8File -Path "$($base)_laptopcheck.json" -Content ($doc | ConvertTo-Json -Depth 12)
            Write-LcUtf8File -Path "$($base)_report.html" -Content (New-LcTechnicianReportHtml -Doc $doc)
            Write-LcUtf8File -Path "$($base)_certificate.html" -Content (New-LcCertificateHtml -Doc $doc -Config $config)
            Write-LcUtf8File -Path "$($base)_repairs.md" -Content (New-LcRepairChecklistMarkdown -Doc $doc)
            if ($SaveRawData -and -not $RawDataFile) { Write-LcUtf8File -Path "$($base)_raw.json" -Content ($raw | ConvertTo-Json -Depth 8) }
            [void](Add-LcInventoryRegisterRow -Path (Join-Path $OutputRoot 'inventory-register.csv') -Doc $doc -ReportPath "$($base)_report.html")
            if ($Pdf) { [void](Convert-LcHtmlToPdf -HtmlPath "$($base)_certificate.html" -PdfPath "$($base)_certificate.pdf") }
            Write-Host "Reports written to $folder"
            Write-Host "Upload $($InventoryId)_laptopcheck.json to the platform to attach it to this laptop."
        }
    }
}
finally {
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
}
