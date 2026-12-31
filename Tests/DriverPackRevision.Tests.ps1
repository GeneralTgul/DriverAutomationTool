<#
    Tests for the custom driver revision of a driver pack build (A07.01): a driver pack keeps the
    OEM's version when only Settings\DriverOverrides.json or a custom driver folder changes, so the
    package version gets a revision that counts those changes. Checked: splitting and comparing
    versions with a revision, the decision itself, the file that remembers the last build
    (Settings\DriverPackRevisions.json), and the real Invoke-DATOEMDownloadModule from the download
    to the version it hands to the packaging step and returns. The test that matters most: without
    custom drivers the version is the OEM's and no file is written.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\DriverPackRevision.Tests.ps1
    With -BaselineModule <path to another DriverAutomationToolCore.psm1>, for example upstream's,
    the builds without custom drivers are also run with that module and the versions are compared.
    Nothing is downloaded and no real driver is used: the download is a made-up file, the INF files
    are a few made-up lines, and the packaging step is a stand-in that records what it was given.
#>
param ([string]$BaselineModule)
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Invoke-DATOEMDownloadModule', 'Test-DATCatalogVersionOlder', 'Resolve-DATDriverBuildType', 'Test-DATReferenceCatalogSource',
    'ConvertTo-DATSafePathSegment', 'Get-DATSettingsDirectory', 'Get-DATDriverOverridesPath', 'Get-DATDriverOverrides', 'Select-DATCustomDriverEntry',
    'Resolve-DATCustomDriverFolder', 'Get-DATInfHardwareId', 'Get-DATFolderInfHardwareId', 'Get-DATCustomDriverHash', 'Get-DATModelCustomDriver',
    'Get-DATModelCustomDriverHash', 'Get-DATDriverPackRevisionPath', 'Get-DATDriverPackRevisionKey', 'Get-DATDriverPackRevisionState',
    'Split-DATDriverPackRevision', 'Resolve-DATDriverPackRevision', 'Get-DATDriverPackVersion', 'Get-DATDriverPackRevisionMessage',
    'Save-DATDriverPackRevision', 'Test-DATDriverPackBuild',
    'Get-DATDriverExcludeRule', 'Get-DATInfProvider', 'Test-DATDriverExcludeMatch', 'Get-DATModelExcludeRule')
function Get-ModuleFunctions([string]$Path) {
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Path), [ref]$null, [ref]$null)
    $found = @{}
    foreach ($f in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $found[$f.Name] = $f.Extent.Text }
    $found
}
$moduleFunctions = Get-ModuleFunctions $psm1
foreach ($name in $real) { . ([scriptblock]::Create($moduleFunctions[$name])) }

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function Get-Thrown([scriptblock]$Action) { try { $null = & $Action; '' } catch { "$($_.Exception.Message)" } }

# Stand-ins for the tool around the download and the packaging step
$script:Log = [System.Collections.Generic.List[string]]::new()
$script:BuildType = ''
$script:Packaged = [System.Collections.Generic.List[object]]::new()
$script:PackagingFails = $false
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $script:Log.Add("$Severity $Value") }
function Set-DATRegistryValue { param($Name, $Value, $Type) }
function Get-ItemProperty { param($Path, $Name, $ErrorAction) [pscustomobject]@{ HPDriverPackSource = $script:BuildType } }
function Get-DATWebRequestProxy { @{} }
function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction, $Method) [pscustomobject]@{ Content = '<OEM />'; Headers = @{} } }
function Invoke-DATContentDownload {
    param($DownloadURL, $DownloadDestination)
    $target = Join-Path $DownloadDestination ((("$DownloadURL" -split '\?')[0] -split '/')[-1])
    [IO.File]::WriteAllBytes($target, (New-Object byte[] (1MB + 16)))
}
function Test-DATFileSignature { param($FilePath, $Context) $true }
function Invoke-DATDriverFilePackaging {
    param($FilePath, $OEM, $Model, $OS, $Destination, $Platform, $SupplementalFilePaths, $CustomDriverPath, $DownloadOnlyExtractDestination, $PackageVersion, $Components)
    if ($script:PackagingFails) { throw 'packaging failed (test)' }
    $script:Packaged.Add([pscustomobject]@{ Model = $Model; Platform = $Platform; PackageVersion = $PackageVersion })
}

# A made-up INF file with x64 hardware IDs
function New-TestInf {
    param([string]$Path, [string[]]$Ids, [string]$Version = '1.0.0.1')
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    $lines = @('[Version]', 'Signature="$Windows NT$"', 'Class=Display', 'Provider=Contoso', "DriverVer=01/02/2026,$Version", '',
        '[Manufacturer]', 'Contoso=Models,NTamd64.10.0...16299', '', '[Models.NTamd64.10.0...16299]')
    $n = 0
    foreach ($id in $Ids) { $n++; $lines += "Device$n = Install$n, $id" }
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
    Set-Content -LiteralPath ([IO.Path]::ChangeExtension($Path, '.cat')) -Value 'catalog' -Encoding ASCII
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-packrev-" + [guid]::NewGuid())
$global:TempDirectory = Join-Path $root 'Temp'
$global:SettingsDirectory = Join-Path $root 'Settings'
$global:DATDriverPackExplorerRun = $false
$global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationToolTest'
New-Item -Path $global:TempDirectory -ItemType Directory -Force | Out-Null
New-Item -Path $global:SettingsDirectory -ItemType Directory -Force | Out-Null
$overrides = Join-Path $global:SettingsDirectory 'DriverOverrides.json'
$stateFile = Join-Path $global:SettingsDirectory 'DriverPackRevisions.json'
$customFolder = Join-Path (Join-Path $global:SettingsDirectory 'CustomDrivers') 'Graphics-old'
function Set-Overrides([string]$Json) { Set-Content -LiteralPath $overrides -Value $Json -Encoding UTF8 }
$entryFor5440 = '{ "CustomDrivers": [ { "Name": "Graphics-old", "OEM": ["Dell"], "Models": ["Latitude 5440"], "ReplaceSources": true } ] }'

Write-Host 'Splitting a version into the OEM version and the revision'
$split = { param($v) $p = Split-DATDriverPackRevision -Version $v; "$($p.Base)|$($p.Revision)" }
Assert-That ((& $split 'A07') -eq 'A07|0') 'A07 has no revision'
Assert-That ((& $split 'A07.01') -eq 'A07|1') 'A07.01 is A07 and revision 1'
Assert-That ((& $split 'A07.12') -eq 'A07|12') 'A07.12 is A07 and revision 12'
Assert-That ((& $split '4.00 A 1') -eq '4.00 A 1|0') 'an HP version is not split at the dot of its pack version'
Assert-That ((& $split '4.00 A 1.2') -eq '4.00 A 1|2') 'an HP version with a revision'
Assert-That ((& $split '2026-10-20.3') -eq '2026-10-20|3') 'a catalog date with a revision'
Assert-That ((& $split '26.091.15004.0') -eq '26.091.15004.0|0') 'a dotted version is returned whole'
Assert-That ((& $split 'V1.00') -eq 'V1.00|0') 'a dotted version with a leading V is returned whole'
Assert-That ((& $split '') -eq '|0') 'an empty version'
$withBase = { param($v, $b) (Split-DATDriverPackRevision -Version $v -BaseVersion $b).Revision }
Assert-That ((& $withBase 'A07' 'A07') -eq 0 -and (& $withBase 'a07.02' 'A07') -eq 2) 'with the OEM version known: the base is 0, <base>.2 is 2'
Assert-That ((& $withBase '26.091.15004.0.3' '26.091.15004.0') -eq 3 -and (& $withBase '26.091.15004.0' '26.091.15004') -eq 0) 'with the OEM version known a dotted version is split too'
Assert-That ((& $withBase 'A08' 'A07') -eq -1 -and (& $withBase 'A07.x' 'A07') -eq -1 -and (& $withBase 'A071' 'A07') -eq -1 -and (& $withBase 'A07' '') -eq -1) 'another version is -1'

Write-Host 'Comparing versions with a revision'
$older = { param($c, $e) Test-DATCatalogVersionOlder -CatalogVersion $c -ExistingVersion $e }
Assert-That (-not (& $older 'A07.01' 'A07')) 'A07.01 is not older than A07'
Assert-That (& $older 'A07' 'A07.01') 'A07 is older than A07.01'
Assert-That ((& $older 'A07.01' 'A07.02') -and -not (& $older 'A07.02' 'A07.01') -and -not (& $older 'A07.02' 'A07.02')) 'revisions of one OEM version are ordered by number'
Assert-That ((& $older 'A07.09' 'A07.10') -and -not (& $older 'A07.10' 'A07.09')) 'revision 10 is after revision 9'
Assert-That ((& $older 'A07.05' 'A08') -and -not (& $older 'A08' 'A07.05')) 'a new OEM version is after every revision of the one before'
Assert-That (-not (& $older 'A07.1' 'A07.01') -and -not (& $older 'A07.01' 'A07.1') -and (& $older 'A07.1' 'A07.02') -and (& $older 'A07.9' 'A07.10') -and (& $older 'A07.99' 'A07.100')) 'a revision is compared as a number: A07.1 is A07.01, and A07.100 is after A07.99'
Assert-That ((& $older 'A07.05' 'A08.01') -and -not (& $older 'A08.01' 'A07.05')) 'the OEM version decides before the revision'
Assert-That ((& $older '4.00 A 1' '4.00 A 1.1') -and -not (& $older '4.00 A 1.1' '4.00 A 1') -and (& $older '4.00 A 1.3' '4.00 B 1')) 'HP versions with a revision'
Assert-That ((& $older '2026-10-20' '2026-10-20.1') -and (& $older '2026-10-20.4' '2026-11-01')) 'catalog dates with a revision'
Assert-That ((& $older '26.091.15004.0' '26.091.15004.0.1') -and -not (& $older '26.091.15004.0.1' '26.091.15004.0')) 'dotted versions with a revision'
Assert-That (-not (& $older 'A07.01' '4.00 A 1') -and -not (& $older 'A07.01' 'unknown')) 'two schemes are still not comparable'
# Versions without a revision compare as they always did
$plain = @('A03', 'A04', 'A112', '4.00 A 1', '4.00 A 2', '4.10 B 1', '26.091.15004.0', '26.091.15005.0', 'V1.00', '1.0', '2026-10-20', '2026-11-01',
    '20102026', '21102026', '', 'unknown', 'A07a')
$plainExpected = @{}
foreach ($c in $plain) { foreach ($e in $plain) { $plainExpected["$c>$e"] = (& $older $c $e) } }
Assert-That ($plainExpected['A03>A04'] -and -not $plainExpected['A04>A03'] -and $plainExpected['4.00 A 1>4.10 B 1'] -and $plainExpected['26.091.15004.0>26.091.15005.0'] -and
    $plainExpected['2026-10-20>2026-11-01'] -and $plainExpected['20102026>21102026'] -and -not $plainExpected['A03>2026-10-20'] -and -not $plainExpected['unknown>A03']) 'versions without a revision are ordered as before'

Write-Host 'The decision'
$decide = { param($entry, $base, $hash, $existing = @()) $r = Resolve-DATDriverPackRevision -Entry $entry -BaseVersion $base -CurrentHash $hash -ExistingVersions $existing; "$($r.Version)|$($r.Reason)" }
$record = { param($base, $revision, $hash) [pscustomobject]@{ baseVersion = $base; revision = $revision; customDriverHash = $hash } }
Assert-That ((& $decide $null 'A07' '') -eq 'A07|None') 'no custom drivers and no record: the OEM version'
Assert-That ((& $decide $null 'A07' 'h1') -eq 'A07.01|First') 'the first build with custom drivers is A07.01'
Assert-That ((& $decide (& $record 'A07' 1 'h1') 'A07' 'h1') -eq 'A07.01|Unchanged') 'the same custom drivers again: still A07.01'
Assert-That ((& $decide (& $record 'A07' 1 'h1') 'A07' 'h2') -eq 'A07.02|Changed') 'changed custom drivers: A07.02'
Assert-That ((& $decide (& $record 'A07' 2 'h2') 'A07' '') -eq 'A07.03|Removed') 'the last entry removed: A07.03, not A07'
Assert-That ((& $decide (& $record 'A07' 3 '') 'A07' '') -eq 'A07.03|Unchanged') 'no custom drivers after that: still A07.03'
Assert-That ((& $decide (& $record 'A07' 3 '') 'A07' 'h1') -eq 'A07.04|Changed') 'custom drivers back: A07.04'
Assert-That ((& $decide (& $record 'A07' 2 'h2') 'A08' 'h2') -eq 'A08.01|First') 'a new OEM version with custom drivers starts again at .1'
Assert-That ((& $decide (& $record 'A07' 2 'h2') 'A08' '') -eq 'A08|None') 'a new OEM version without custom drivers is the OEM version'
Assert-That ((& $decide (& $record 'a07' '2' 'h2') 'A07' 'h2') -eq 'A07.02|Unchanged') 'the record is matched without regard to case, and a revision read as text counts'
Assert-That ((& $decide $null '' 'h1') -eq '|None') 'without an OEM version there is no revision'
Assert-That ((& $decide $null 'A07' 'h1' @('A07', 'A07.02')) -eq 'A07.03|Unknown') 'no record but A07.02 is published: the next number, not A07.01'
Assert-That ((& $decide $null 'A07' '' @('A07.02')) -eq 'A07.03|Unknown') 'no record, no custom drivers, A07.02 published: A07.03'
Assert-That ((& $decide (& $record 'A07' 1 'h1') 'A07' 'h1' @('A07.04')) -eq 'A07.05|Unknown') 'a published revision above the record: the next number after it'
Assert-That ((& $decide (& $record 'A07' 2 'h2') 'A07' 'h2' @('A07', 'A07.01', 'A07.02', 'A06.09', '21102026')) -eq 'A07.02|Unchanged') 'published revisions up to the record change nothing'
Assert-That ((& $decide $null 'A08' 'h1' @('A07.06')) -eq 'A08.01|First') 'revisions of another OEM version do not count'
Assert-That ((& $decide $null 'A07' '' @('A07', 'A06')) -eq 'A07|None') 'published OEM versions without a revision change nothing'

Assert-That ((& $decide (& $record 'A07' 8 'h1') 'A07' 'h2') -eq 'A07.09|Changed' -and (& $decide (& $record 'A07' 9 'h1') 'A07' 'h2') -eq 'A07.10|Changed') 'the revision has two digits: A07.09, then A07.10'
Assert-That ((& $decide (& $record 'A07' 99 'h1') 'A07' 'h2') -eq 'A07.100|Changed') 'revision 100 is written as it is'
Assert-That ((& $decide $null '4.00 A 1' 'h1') -eq '4.00 A 1.01|First' -and (& $decide $null '2026-10-20' 'h1') -eq '2026-10-20.01|First' -and (& $decide $null '26.091.15004.0' 'h1') -eq '26.091.15004.0.01|First') 'the same form for every scheme of OEM version'
Assert-That ((& $decide (& $record 'A07' 1 'h1') 'A07' 'h1' @('A07', 'A07.1')) -eq 'A07.1|Unchanged') 'a package published as A07.1 before the two digits is revision 1 and stays current under its own name'
Assert-That ((& $decide (& $record 'A07' 1 'h1') 'A07' 'h2' @('A07', 'A07.1')) -eq 'A07.02|Changed') 'and the next build after it is A07.02'
Assert-That ((& $decide $null 'A07' 'h1' @('A07.1', 'A07.2')) -eq 'A07.03|Unknown') 'published one-digit revisions without a record: the next number, with two digits'

Write-Host 'The record of the last build (Settings\DriverPackRevisions.json)'
$get = { param($base, $existing = @()) Get-DATDriverPackVersion -OEM 'Dell' -Model 'Latitude 5440' -OSVersion 'Windows 11' -Build '26H2' -Architecture 'x64' -BaseVersion $base -ExistingVersions $existing }
$none = & $get 'A07'
Assert-That ($none.Version -eq 'A07' -and $none.Revision -eq 0 -and $none.Key -eq 'Dell|Latitude 5440|Windows 11|26H2|x64') 'without DriverOverrides.json the version is the OEM version'
Assert-That ((Save-DATDriverPackRevision -Resolution $none) -and -not (Test-Path -LiteralPath $stateFile)) 'and saving that build writes no file'
Assert-That ((Get-DATDriverPackRevisionMessage -Resolution $none) -eq '') 'and there is nothing to log'
New-TestInf -Path (Join-Path $customFolder 'gfx.inf') -Ids @('PCI\VEN_8086&DEV_4626')
Set-Overrides '{ "CustomDrivers": [ { "Name": "Graphics-old", "OEM": ["Dell"], "Models": ["Latitude 7450"] } ] }'
$other = & $get 'A07'
Assert-That ($other.Version -eq 'A07' -and (Save-DATDriverPackRevision -Resolution $other) -and -not (Test-Path -LiteralPath $stateFile)) 'an entry for another model changes nothing and writes no file'
Set-Overrides $entryFor5440
$first = & $get 'A07'
Assert-That ($first.Version -eq 'A07.01' -and $first.CustomDriverHash -match '^[0-9a-f]{64}$') 'with a custom driver folder the version is A07.01'
Assert-That ((Get-DATDriverPackRevisionMessage -Resolution $first) -eq "Driver pack vA07 for Dell Latitude 5440 has custom drivers or exclude rules, so it is not the OEM's package -- package version A07.01") 'and the log line says why'
Assert-That ((& $get 'A07').Version -eq 'A07.01' -and -not (Test-Path -LiteralPath $stateFile)) 'asking does not write: a build that is not packaged leaves no record'
Assert-That ((Save-DATDriverPackRevision -Resolution $first) -and (Test-Path -LiteralPath $stateFile)) 'a packaged build is recorded'
$saved = (Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).'Dell|Latitude 5440|Windows 11|26H2|x64'
Assert-That ($saved.baseVersion -eq 'A07' -and $saved.revision -eq 1 -and $saved.version -eq 'A07.01' -and $saved.customDriverHash -eq $first.CustomDriverHash -and $saved.lastBuilt) 'with the OEM version, the revision and the hash'
$again = & $get 'A07'
Assert-That ($again.Version -eq 'A07.01' -and $again.Reason -eq 'Unchanged') 'the same folder again: A07.01'
Add-Content -LiteralPath (Join-Path $customFolder 'gfx.inf') -Value '; changed'
$changed = & $get 'A07'
Assert-That ($changed.Version -eq 'A07.02' -and $changed.Reason -eq 'Changed') 'a changed file in the folder: A07.02'
Assert-That ((& $get 'A07').Version -eq 'A07.02') 'and A07.02 again until that build is recorded'
$null = Save-DATDriverPackRevision -Resolution $changed
Assert-That ((& $get 'A07').Reason -eq 'Unchanged' -and (& $get 'A07').Version -eq 'A07.02') 'recorded: A07.02 is current'
$otherOs = Get-DATDriverPackVersion -OEM 'Dell' -Model 'Latitude 5440' -OSVersion 'Windows 10' -Build '22H2' -Architecture 'x64' -BaseVersion 'A07'
Assert-That ($otherOs.Version -eq 'A07.01') 'another Windows version of the model has its own count'
Assert-That ((& $get 'A07' @('A07.06')).Version -eq 'A07.07') 'a published revision above the record gives the next number'
$script:Log.Clear()
Assert-That ((& $get 'A07' @('A07.99')).Version -eq 'A07.100' -and @($script:Log | Where-Object { $_ -match '^2 .*revision 100 of driver pack vA07 has three digits' }).Count -eq 1) 'revision 100 gives a warning in the log'
$script:Log.Clear()
Assert-That ((& $get 'A07').Version -eq 'A07.02' -and @($script:Log | Where-Object { $_ -match 'three digits' }).Count -eq 0) 'and no warning below 100'
$global:DATDriverPackExplorerRun = $true
Assert-That ((& $get 'A07').Version -eq 'A07' -and (Save-DATDriverPackRevision -Resolution $first)) 'a Driver Pack Explorer read gets the OEM version'
Assert-That (((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).'Dell|Latitude 5440|Windows 11|26H2|x64').revision -eq 2) 'and records nothing'
$global:DATDriverPackExplorerRun = $false
Set-Overrides '{ "CustomDrivers": [] }'
$removed = & $get 'A07'
Assert-That ($removed.Version -eq 'A07.03' -and $removed.Reason -eq 'Removed' -and $removed.CustomDriverHash -eq '') 'the entry removed: A07.03'
$null = Save-DATDriverPackRevision -Resolution $removed
Assert-That ((& $get 'A07').Version -eq 'A07.03' -and (& $get 'A07').Reason -eq 'Unchanged') 'and A07.03 stays the version of A07'
$next = & $get 'A08'
Assert-That ($next.Version -eq 'A08') 'the OEM releases A08, no custom drivers: A08'
$null = Save-DATDriverPackRevision -Resolution $next
Assert-That (-not ((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).PSObject.Properties.Name -contains 'Dell|Latitude 5440|Windows 11|26H2|x64')) 'and the record of A07 is removed'
Set-Overrides $entryFor5440
Assert-That ((& $get 'A08').Version -eq 'A08.01') 'custom drivers on A08 start again at A08.01'
Set-Content -LiteralPath $stateFile -Value '{ not json' -Encoding UTF8
$script:Log.Clear()
Assert-That ((& $get 'A08').Version -eq 'A08.01' -and @($script:Log | Where-Object { $_ -match '^2 .*revision file unreadable' }).Count -eq 1) 'a file that cannot be read counts as empty, with a warning'
Set-Overrides '{ "CustomDrivers": [ { "Name": "Missing-folder", "OEM": ["Dell"], "Models": ["Latitude 5440"] } ] }'
Assert-That ((Get-Thrown { & $get 'A08' }) -match "Custom driver 'Missing-folder'.*does not exist") 'a custom driver folder that is missing stops the model before anything is downloaded'
Remove-Item -LiteralPath $stateFile, $overrides -Force

Write-Host 'Driver pack or Latest Drivers'
$script:BuildType = ''
Assert-That ((Test-DATDriverPackBuild -OEM 'Dell') -and (Test-DATDriverPackBuild -OEM 'HP') -and (Test-DATDriverPackBuild -OEM 'Lenovo')) 'the default build type is the driver pack'
$script:BuildType = 'SoftPaqs'
Assert-That (-not (Test-DATDriverPackBuild -OEM 'Dell') -and -not (Test-DATDriverPackBuild -OEM 'HP') -and -not (Test-DATDriverPackBuild -OEM 'Lenovo')) 'Latest Drivers is not a driver pack build for Dell, HP and Lenovo'
Assert-That ((Test-DATDriverPackBuild -OEM 'Microsoft') -and (Test-DATDriverPackBuild -OEM 'Acer')) 'the other OEMs only have driver packs'
$script:BuildType = ''
Assert-That (-not (Test-DATDriverPackBuild -OEM 'HP' -CatalogSource 'HPReference')) 'a reference row is a Latest Drivers build whatever the build type'

Write-Host 'The real Invoke-DATOEMDownloadModule, from the download to the version of the package'
$download = Join-Path $root 'Download'
function Invoke-TestBuild {
    param([string]$Version = 'A07', [string]$RunningMode = 'Configuration Manager', [string[]]$Existing = @(), [switch]$Baseline, [string]$Model = 'Latitude 5440')
    $script:Packaged.Clear(); $script:Log.Clear()
    $params = @{ OEM = 'Dell'; Model = $Model; SystemSKU = '0C0A'; WindowsBuild = '26H2'; WindowsVersion = 'Windows 11'; Architecture = 'x64'
        DownloadDestination = (Join-Path $download $Model); PackageDestination = (Join-Path $root 'Package'); TempDirectory = $global:TempDirectory
        RunningMode = $RunningMode; CatalogDownloadURL = 'https://downloads.example.invalid/pack/Latitude-5440-A07.exe'; CatalogVersion = $Version }
    if (-not $Baseline) { $params['ExistingPackageVersions'] = $Existing }
    $returned = Invoke-DATOEMDownloadModule @params
    [pscustomobject]@{ Returned = "$returned"; Packaged = @($script:Packaged.ToArray()); Log = @($script:Log.ToArray()) }
}
$script:BuildType = ''
$plainBuild = Invoke-TestBuild
Assert-That ($plainBuild.Returned -eq 'A07' -and $plainBuild.Packaged.Count -eq 1 -and $plainBuild.Packaged[0].PackageVersion -eq 'A07') 'without DriverOverrides.json: the package and the returned version are A07'
Assert-That (-not (Test-Path -LiteralPath $stateFile) -and @($plainBuild.Log | Where-Object { $_ -match 'custom drivers|package version' }).Count -eq 0) 'no file is written and nothing about a revision is logged'
Set-Overrides '{ "CustomDrivers": [ { "Name": "Graphics-old", "OEM": ["Dell"], "Models": ["Latitude 7450"] } ] }'
$otherBuild = Invoke-TestBuild
Assert-That ($otherBuild.Returned -eq 'A07' -and $otherBuild.Packaged[0].PackageVersion -eq 'A07' -and -not (Test-Path -LiteralPath $stateFile)) 'an entry for another model: still A07, no file'
Assert-That ((@($otherBuild.Log) -join "`n") -eq (@($plainBuild.Log) -join "`n")) 'and the same log, line for line'
if ($BaselineModule) {
    Write-Host 'The same builds with the baseline module'
    $baselineFunctions = Get-ModuleFunctions $BaselineModule
    $mine = @{}
    foreach ($name in @('Invoke-DATOEMDownloadModule', 'Test-DATCatalogVersionOlder')) { $mine[$name] = $moduleFunctions[$name]; . ([scriptblock]::Create($baselineFunctions[$name])) }
    $baselineBuild = Invoke-TestBuild -Baseline
    Assert-That ($baselineBuild.Returned -eq $otherBuild.Returned -and $baselineBuild.Packaged[0].PackageVersion -eq $otherBuild.Packaged[0].PackageVersion) 'baseline: the same package version and returned version'
    Assert-That ((@($baselineBuild.Log) -join "`n") -eq (@($otherBuild.Log) -join "`n")) 'baseline: the same log, line for line'
    $different = @($plainExpected.Keys | Where-Object { (& $older ($_ -split '>')[0] ($_ -split '>')[1]) -ne $plainExpected[$_] })
    Assert-That ($different.Count -eq 0 -and $plainExpected.Count -eq ($plain.Count * $plain.Count)) "baseline: $($plainExpected.Count) comparisons of versions without a revision give the same answer"
    foreach ($name in $mine.Keys) { . ([scriptblock]::Create($mine[$name])) }
}
Set-Overrides $entryFor5440
$build1 = Invoke-TestBuild
Assert-That ($build1.Returned -eq 'A07.01' -and $build1.Packaged[0].PackageVersion -eq 'A07.01') 'with a custom driver folder: the package and the returned version are A07.01'
Assert-That (@($build1.Log | Where-Object { $_ -eq "1 [Dell] Driver pack vA07 for Dell Latitude 5440 has custom drivers or exclude rules, so it is not the OEM's package -- package version A07.01" }).Count -eq 1) 'the log says why'
Assert-That (((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).'Dell|Latitude 5440|Windows 11|26H2|x64').version -eq 'A07.01') 'the build is recorded after the packaging step'
$build2 = Invoke-TestBuild
Assert-That ($build2.Returned -eq 'A07.01' -and $build2.Packaged[0].PackageVersion -eq 'A07.01') 'the same folder again (a forced rebuild): A07.01 again'
Add-Content -LiteralPath (Join-Path $customFolder 'gfx.inf') -Value '; changed again'
$script:PackagingFails = $true
$failure = Get-Thrown { Invoke-TestBuild }
$script:PackagingFails = $false
Assert-That ($failure -match 'packaging failed' -and ((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).'Dell|Latitude 5440|Windows 11|26H2|x64').version -eq 'A07.01') 'a build that fails in the packaging step is not recorded'
$build3 = Invoke-TestBuild
Assert-That ($build3.Returned -eq 'A07.02' -and $build3.Packaged[0].PackageVersion -eq 'A07.02') 'a changed folder: A07.02, also after the failed attempt'
$downloadOnly = Invoke-TestBuild -RunningMode 'Download Only'
Assert-That ($downloadOnly.Returned -eq 'A07' -and $downloadOnly.Packaged[0].PackageVersion -eq 'A07') 'Download Only keeps the OEM version'
foreach ($mode in @('Intune', 'WIM Package Only', 'Configuration Manager (Offline)')) {
    $modeBuild = Invoke-TestBuild -RunningMode $mode
    Assert-That ($modeBuild.Returned -eq 'A07.02' -and $modeBuild.Packaged[0].PackageVersion -eq 'A07.02') "$($mode): the same version, A07.02"
}
$lost = Invoke-TestBuild -Existing @('A07', 'A07.01', 'A07.05')
Assert-That ($lost.Returned -eq 'A07.06') 'a published A07.05 that is not in the record: A07.06'
$build4 = Invoke-TestBuild -Version 'A08'
Assert-That ($build4.Returned -eq 'A08.01' -and $build4.Packaged[0].PackageVersion -eq 'A08.01') 'the OEM releases A08: A08.01'
Set-Overrides '{ "CustomDrivers": [] }'
$build5 = Invoke-TestBuild -Version 'A08'
Assert-That ($build5.Returned -eq 'A08.02' -and @($build5.Log | Where-Object { $_ -match 'no longer has custom drivers.*package version A08\.02' }).Count -eq 1) 'the entry removed: A08.02, and the log says why'
$build6 = Invoke-TestBuild -Version 'A09'
Assert-That ($build6.Returned -eq 'A09' -and -not ((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).PSObject.Properties.Name -contains 'Dell|Latitude 5440|Windows 11|26H2|x64')) 'the OEM releases A09, no custom drivers: A09, and the record is gone'

Write-Host 'Where the model loop asks for the version'
$text = $moduleFunctions['Start-DATModelProcessing']
$iBase = $text.IndexOf('$driverPackBaseVersion = $catalogDriverVersion')
$iReset = $text.IndexOf('$publishedDriverVersions = @()')
$iAsk = $text.IndexOf('$driverPackRevision = Get-DATDriverPackVersion -OEM $oem -Model $modelName -OSVersion $windowsVersion -Build $windowsBuild')
$iUse = $text.IndexOf('$catalogDriverVersion = $driverPackRevision.Version')
$iCM = $text.IndexOf('$existingCMVersion = $cmPkgVersionCache[$cmDriverPkgName]')
$iIntune = $text.IndexOf('$existingIntuneApp.displayVersion -eq $catalogDriverVersion')
$iDownload = $text.IndexOf('-CatalogVersion $driverPackBaseVersion `')
$iPublished = $text.IndexOf('-ExistingPackageVersions $publishedDriverVersions `')
Assert-That ($iBase -gt 0 -and $iReset -gt $iBase -and $iAsk -gt $iReset -and $iUse -gt $iAsk) 'the version is asked for once per model, after the published versions are reset'
Assert-That ($iCM -gt $iUse -and $iIntune -gt $iUse) 'before the ConfigMgr and Intune checks for a current package'
Assert-That ($iDownload -gt $iIntune -and $iPublished -gt $iDownload) 'and the download is asked for the OEM version, with the published versions'
$gate = $text.Substring($iReset, $iAsk - $iReset)
Assert-That ($gate.Contains('-not [string]::IsNullOrEmpty($catalogDriverVersion)') -and $gate.Contains("`$RunningMode -ne 'Download Only'") -and $gate.Contains('Test-DATDriverPackBuild -OEM $oem -CatalogSource $modelCatalogSource')) 'only for a driver pack build with a known OEM version, and not in Download Only'

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
