#Requires -Version 5.1
<#
    LaptopCheck test suite. Self-contained (no Pester needed):
        pwsh -NoProfile -File laptopcheck/tests/Run-Tests.ps1
    Exits 1 if any test fails. Runs on Windows PowerShell 5.1 and PowerShell 7
    (Linux and macOS too: everything after collection is pure).
#>
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
Import-Module (Join-Path (Join-Path $root 'src') 'LaptopCheck.psm1') -Force
$config = Get-LcConfig -Path (Join-Path (Join-Path $root 'config') 'laptopcheck.config.json')
$fx = Join-Path $here 'fixtures'
$script:passed = 0; $script:failed = 0

function Test-Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:passed++; Write-Host "  ok   $Name" }
    catch { $script:failed++; Write-Host "  FAIL $Name :: $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert-Equal($Expected, $Actual, [string]$What = 'value') {
    if ($Expected -ne $Actual) { throw "$What expected [$Expected] got [$Actual]" }
}
function Assert-True($Condition, [string]$What) { if (-not $Condition) { throw "expected true: $What" } }
function Assert-Throws([scriptblock]$Body, [string]$Like) {
    $threw = $false
    try { & $Body } catch { $threw = $true; if ($Like -and $_.Exception.Message -notlike "*$Like*") { throw "threw [$($_.Exception.Message)], expected *$Like*" } }
    if (-not $threw) { throw "expected an exception like *$Like*" }
}
function Get-Raw([string]$Name) { Get-Content -LiteralPath (Join-Path $fx $Name) -Raw | ConvertFrom-Json }
function Get-Checklist([string]$Name) { Import-LcChecklistFile -Path (Join-Path $fx $Name) -Config $config }

Write-Host 'Parsers'
Test-Case 'CPU generation from names' {
    $cases = @{ 'Intel(R) Core(TM) i5-8350U CPU @ 1.70GHz' = 8; 'Intel(R) Core(TM) i5-1145G7' = 11; 'Intel(R) Core(TM) i7-10610U' = 10; '12th Gen Intel(R) Core(TM) i5-1235U' = 12; 'Intel(R) Core(TM) i5-6300U' = 6; 'Intel(R) Core(TM) i7-1065G7' = 10; 'Intel(R) Core(TM) i3-370M' = 1 }
    foreach ($k in $cases.Keys) { Assert-Equal $cases[$k] (Get-LcCpuGeneration $k).generation $k }
    Assert-Equal 'Core Ultra Series 1' (Get-LcCpuGeneration 'Intel(R) Core(TM) Ultra 7 155H').label 'core ultra'
    Assert-Equal 4 (Get-LcCpuGeneration 'AMD Ryzen 5 PRO 4650U with Radeon Graphics').generation 'ryzen'
}
Test-Case 'Battery report with two packs' {
    $b = ConvertFrom-LcBatteryReportXml (Get-Raw 'raw-thinkpad-t480.json').batteryReportXml
    Assert-Equal 2 @($b).Count 'packs'
    $s = Get-LcBatterySummary -Batteries $b
    Assert-Equal 87.5 $s.healthPct 'health'
    Assert-Equal 140 $s.cycleCount 'cycles (0 means unsupported)'
}
Test-Case 'Battery falls back to WMI when the report is empty' {
    $s = Get-LcBatterySummary -Batteries @() -Wmi ([pscustomobject]@{ DesignedCapacity = 50000; FullChargedCapacity = 40000; CycleCount = 300 })
    Assert-Equal 80 $s.healthPct 'health'; Assert-Equal 'WMI (root\wmi)' $s.source 'source'
}
Test-Case 'No battery is reported as absent, not as 0%' {
    $s = Get-LcBatterySummary -Batteries @()
    Assert-True (-not $s.present) 'absent'; Assert-Equal $null $s.healthPct 'health'
}
Test-Case 'dsregcmd output' {
    $d = ConvertFrom-LcDsregStatus "             AzureAdJoined : YES`n              DomainJoined : NO`n                TenantName : Contoso Ltd"
    Assert-Equal 'YES' $d['AzureAdJoined'] 'joined'; Assert-Equal 'Contoso Ltd' $d['TenantName'] 'tenant'
}

Write-Host 'Device record'
$t480 = ConvertTo-LcDeviceRecord -Raw (Get-Raw 'raw-thinkpad-t480.json') -Config $config
Test-Case 'Identity and specs' {
    Assert-Equal 'ThinkPad T480' $t480.device.model 'Lenovo friendly model'
    Assert-Equal 'PF1SIM01' $t480.device.serialNumber 'serial'
    Assert-Equal 8 $t480.cpu.generation 'gen'
    Assert-Equal 16 $t480.memory.totalGB 'ram'
    Assert-Equal 13.9 $t480.display.diagonalInches 'display'
    Assert-Equal 'Likely supported' $t480.compatibility.windows11 'win11'
}
Test-Case 'USB stick is not counted as an internal drive' {
    Assert-Equal 1 @($t480.storage).Count 'drives'
    Assert-Equal 'NVMe SSD' $t480.storage[0].type 'type'; Assert-Equal 256 $t480.storage[0].sizeGB 'size'
}
Test-Case 'Product key is never stored' {
    $json = $t480 | ConvertTo-Json -Depth 10
    Assert-True ($json -notmatch 'OA3xOriginalProductKey"') 'no key field'
    Assert-True $t480.license.oemKeyInFirmware 'firmware key flagged'
}

Write-Host 'Assessment'
Test-Case 'Clean laptop without a sanitization record is on hold' {
    $a = Get-LcAssessment -Record $t480 -Checklist (Get-Checklist 'checklist-pass.json') -SanitizationRecords @() -Config $config
    Assert-Equal 'On hold' $a.status 'status'
    Assert-True (@($a.blockers | Where-Object { $_ -like '*sanitization*' }).Count -eq 1) 'sanitization blocker'
}
$authRec = New-LcSanitizationAuthorization -InventoryId 'LC-T' -DeviceSerialFromBios 'PF1SIM01' -DeviceSerialFromLabel 'pf1 sim01' -OwnershipRef 'INV-881' -Technician 'Test Tech' -ConfirmationText 'AUTHORIZE PF1SIM01'
$evidence = Join-Path ([System.IO.Path]::GetTempPath()) ("lc-evidence-{0}.txt" -f ([guid]::NewGuid().ToString('N')))
Set-Content -LiteralPath $evidence -Value 'Sanitize complete. Verification read: zeroes.'
$sanRec = New-LcSanitizationRecord -Authorization $authRec -Config $config -Method 'NVMe-Sanitize-Crypto' -DriveSerial 'S41GNX0M123456' -Tool 'vendor-tool' -ToolVersion '2.1' -VerificationMethod 'tool report + sample read' -Result 'Verified' -EvidenceFiles @($evidence) -Technician 'Test Tech'
Test-Case 'Sanitized, checked, healthy laptop is ready for QC with the worst grade' {
    $a = Get-LcAssessment -Record $t480 -Checklist (Get-Checklist 'checklist-pass.json') -SanitizationRecords @($sanRec) -Config $config
    Assert-Equal 'Ready for final QC' $a.status 'status'
    Assert-Equal 'B' $a.overallGrade 'overall = worst of cosmetic B, battery A'
    Assert-Equal 0 @($a.blockers).Count 'blockers'
}
Test-Case 'Locked, worn laptop collects every blocker' {
    $rec = ConvertTo-LcDeviceRecord -Raw (Get-Raw 'raw-locked-latitude.json') -Config $config
    $a = Get-LcAssessment -Record $rec -Checklist (Get-Checklist 'checklist-pass.json') -SanitizationRecords @() -Config $config
    Assert-Equal 'On hold' $a.status 'status'
    foreach ($needle in @('Autopilot', 'Entra ID', 'domain', 'MDM', "health 'Warning'")) {
        Assert-True (@($a.blockers | Where-Object { $_ -like "*$needle*" }).Count -ge 1) "blocker $needle"
    }
    Assert-True (@($a.repairs | Where-Object { $_ -like '*Battery health 50*' }).Count -eq 1) 'battery repair'
    Assert-True (@($a.repairs | Where-Object { $_ -like '*uncorrected*' }).Count -eq 1) 'drive errors'
    Assert-Equal 'C' $a.batteryGrade 'battery grade'
    Assert-Equal 'Likely unsupported' $rec.compatibility.windows11 'gen 6 and TPM 1.2'
    Assert-True (@($a.advisories | Where-Object { $_ -like '*4 GB RAM*' }).Count -eq 1) 'ram advisory'
}
Test-Case 'Checklist faults: missing item, critical failure, security failure, grade C' {
    $a = Get-LcAssessment -Record $t480 -Checklist (Get-Checklist 'checklist-faults.json') -SanitizationRecords @($sanRec) -Config $config
    Assert-True (@($a.blockers | Where-Object { $_ -like '*not checked*' }).Count -eq 1) 'unchecked item'
    Assert-True (@($a.blockers | Where-Object { $_ -like '*Absolute*' }).Count -eq 1) 'security blocker'
    Assert-True (@($a.repairs | Where-Object { $_ -like 'Critical fault*Keyboard*' }).Count -eq 1) 'keyboard'
    Assert-Equal 'C' $a.cosmeticGrade 'cosmetic'
}
Test-Case 'Invalid checklist answer is refused' {
    $bad = [pscustomobject]@{ technician = 'x'; items = [pscustomobject]@{ display = [pscustomobject]@{ result = 'Maybe' } } }
    Assert-Throws { ConvertTo-LcChecklistResult -Data $bad -Config $config } 'invalid result'
}
Test-Case 'No checklist at all is a blocker' {
    $a = Get-LcAssessment -Record $t480 -Checklist $null -SanitizationRecords @($sanRec) -Config $config
    Assert-True (@($a.blockers | Where-Object { $_ -like '*checklist not completed*' }).Count -eq 1) 'blocker'
}

Write-Host 'Sanitization records'
Test-Case 'Serial mismatch stops authorization' {
    Assert-Throws { New-LcSanitizationAuthorization -InventoryId 'X' -DeviceSerialFromBios 'AAA111' -DeviceSerialFromLabel 'BBB222' -OwnershipRef 'INV-1' -Technician 'T' -ConfirmationText 'AUTHORIZE AAA111' } 'Serial mismatch'
}
Test-Case 'Wrong confirmation text stops authorization' {
    Assert-Throws { New-LcSanitizationAuthorization -InventoryId 'X' -DeviceSerialFromBios 'AAA111' -DeviceSerialFromLabel 'AAA111' -OwnershipRef 'INV-1' -Technician 'T' -ConfirmationText 'yes' } 'AUTHORIZE AAA111'
}
Test-Case 'Formatting is not accepted as sanitization' {
    Assert-Throws { New-LcSanitizationRecord -Authorization $authRec -Config $config -Method 'Format' -DriveSerial 'S1' -Tool 'diskpart' -Result 'Verified' -VerificationMethod 'x' -EvidenceFiles @($evidence) -Technician 'T' } 'NOT sanitization'
}
Test-Case 'Verified needs evidence' {
    Assert-Throws { New-LcSanitizationRecord -Authorization $authRec -Config $config -Method 'ATA-Sanitize' -DriveSerial 'S1' -Tool 't' -VerificationMethod 'x' -Result 'Verified' -Technician 'T' } 'evidence'
}
Test-Case 'Evidence is hashed and the NIST category recorded' {
    Assert-Equal 'Purge' $sanRec.nistCategory 'category'
    Assert-Equal (Get-FileHash -LiteralPath $evidence -Algorithm SHA256).Hash $sanRec.evidence[0].sha256 'hash'
}

Write-Host 'Documents'
$doc = New-LcResultDocument -InventoryId 'LC-T' -Record $t480 -Checklist (Get-Checklist 'checklist-faults.json') -Assessment (Get-LcAssessment -Record $t480 -Checklist (Get-Checklist 'checklist-faults.json') -SanitizationRecords @() -Config $config) -SanitizationRecords @()
Test-Case 'Simulated data is labelled in the report and certificate' {
    Assert-True ((New-LcTechnicianReportHtml -Doc $doc) -like '*SIMULATED DATA*') 'report banner'
    $cert = New-LcCertificateHtml -Doc $doc -Config $config
    Assert-True ($cert -like '*NOT A VALID CERTIFICATE*') 'certificate banner'
    Assert-True ($cert -like '*DRAFT*') 'draft banner while blocked'
}
Test-Case 'Technician notes are HTML-escaped' {
    $doc.checklist.items[0].note = '<script>alert(1)</script>'
    $html = New-LcTechnicianReportHtml -Doc $doc
    Assert-True ($html -notlike '*<script>alert*') 'escaped'
}
Test-Case 'Repair list is a checklist' {
    Assert-True ((New-LcRepairChecklistMarkdown -Doc $doc) -like '*- `[ `] *') 'tick boxes'
}

Write-Host 'End to end (LaptopCheck.ps1 replaying saved data)'
$out = Join-Path ([System.IO.Path]::GetTempPath()) ("lc-out-{0}" -f ([guid]::NewGuid().ToString('N')))
Test-Case 'Script writes JSON, report, certificate, repair list and register row' {
    & (Join-Path $root 'LaptopCheck.ps1') -Mode Rebuild -RawDataFile (Join-Path $fx 'raw-thinkpad-t480.json') -ChecklistFile (Join-Path $fx 'checklist-pass.json') -OutputRoot $out -NoTranscript -InventoryId 'LC-E2E' -SupplierRef 'LEAD-1' | Out-Null
    foreach ($suffix in @('_laptopcheck.json', '_report.html', '_certificate.html', '_repairs.md')) {
        Assert-True (Test-Path -LiteralPath (Join-Path (Join-Path $out 'LC-E2E') "LC-E2E$suffix")) $suffix
    }
    $j = Get-Content -LiteralPath (Join-Path (Join-Path $out 'LC-E2E') 'LC-E2E_laptopcheck.json') -Raw | ConvertFrom-Json
    Assert-Equal 'LaptopCheck' $j.tool.name 'tool'; Assert-Equal '1.0' $j.tool.schemaVersion 'schema'
    Assert-Equal 'PF1SIM01' $j.device.device.serialNumber 'serial'
    Assert-True $j.simulated 'simulated flag carried'
    $reg = Import-Csv -LiteralPath (Join-Path $out 'inventory-register.csv')
    Assert-Equal 'LC-E2E' $reg[0].InventoryId 'register'
}
Test-Case 'Dry run writes nothing' {
    $dry = "$out-dry"
    & (Join-Path $root 'LaptopCheck.ps1') -Mode Rebuild -RawDataFile (Join-Path $fx 'raw-thinkpad-t480.json') -ChecklistFile (Join-Path $fx 'checklist-pass.json') -OutputRoot $dry -DryRun -InventoryId 'LC-DRY' | Out-Null
    Assert-True (-not (Test-Path -LiteralPath $dry)) 'no output folder'
}

Remove-Item -LiteralPath $evidence -Force -ErrorAction SilentlyContinue
Write-Host ''
Write-Host "LaptopCheck tests: $script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
