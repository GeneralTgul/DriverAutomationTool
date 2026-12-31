<#
    Tests for Exclude Drivers before the download of an HP SoftPaqs build: the SoftPaqs a rule is
    certain to match are taken out of the list before they are fetched, they still count as built,
    and what was left out is kept in HPSoftPaqManifest.json for the next build.
    The HP build is one long part of Invoke-DATOEMDownloadModule that begins with HP's own module
    (HPCMSL) and cannot run here. So the lines added to it are taken out of the module as they
    stand and run with a made-up SoftPaq list, between them the real packaging step
    (Invoke-DATDriverFilePackaging) on a made-up folder of extracted SoftPaqs, and the real
    functions that read and save HPSoftPaqManifest.json. Checked: which SoftPaqs are left to
    download, the log, DATDriverManifest.json and the manifest entry, over four builds in a row.
    No HP build has run with this: nothing here downloads a SoftPaq or runs HPCMSL.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\ExcludeDriversHP.Tests.ps1
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Invoke-DATDriverFilePackaging', 'New-DATDriverManifest', 'ConvertTo-DATSafePathSegment', 'Sort-DATCanonicalObjects', 'Get-DATSettingsDirectory',
    'Get-DATDriverOverridesPath', 'Get-DATDriverOverrides', 'Select-DATCustomDriverEntry', 'Resolve-DATCustomDriverFolder', 'Get-DATInfHardwareId',
    'Get-DATFolderInfHardwareId', 'Get-DATSourceComponentPath', 'Get-DATCustomDriverOverlap', 'Get-DATCustomDriverHash', 'Test-DATCustomDriverHashChanged',
    'Get-DATModelCustomDriver', 'Get-DATModelCustomDriverHash', 'Invoke-DATCustomDriverInjection',
    'Get-DATDriverExcludeRule', 'Get-DATInfProvider', 'Test-DATDriverExcludeMatch', 'Get-DATModelExcludeRule', 'Invoke-DATDriverExclusion',
    'Get-DATLatestStagingName', 'Select-DATExcludedDownload', 'Get-DATExcludedDownload',
    'Get-DATSoftPaqFingerprint', 'Get-DATHPSoftPaqManifestPath', 'Get-DATHPSoftPaqManifestKey', 'Get-DATHPSoftPaqManifest', 'Save-DATHPSoftPaqManifest')
$tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$moduleFunctions = @{}
foreach ($f in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $moduleFunctions[$f.Name] = $f.Extent.Text }
foreach ($name in $real) { . ([scriptblock]::Create($moduleFunctions[$name])) }

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}

# Stand-ins for the tool around the packaging step
$script:Log = [System.Collections.Generic.List[string]]::new()
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $script:Log.Add("$Severity $Value") }
function Set-DATRegistryValue { param($Name, $Value, $Type) }
function Wait-DATBuildPause { param($Checkpoint) $false }
function Invoke-DATDownloadDefenderScan { param($Paths, $ScanOnlyPaths, $OEM, $Model, $OS, $Kind, $CleanupPaths, [switch]$Append) }
function Invoke-DATSecurityScanStep { param($Path, $OEM, $Model, $OS, $Kind, $DownloadPaths, $WorkDirectory) }
function Send-DATDriverManifest { param($OEM, $Model, $OS, $Platform) }
function Test-DATLongPathsEnabled { $true }
function Get-DATEffectiveWimEngine { 'wimlib' }
function Get-DATDriverPackProblem { param($DriverFolder, $FilePath, $OEM, $Model, $ExtractionFailure) $null }
function Get-DATFileCountExtended { param($Path) @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue).Count }

function New-TestInf {
    param([string]$Path, [string[]]$Ids, [string]$Version = '1.0.0.1', [string]$Class = 'Display', [string]$Provider = 'Contoso')
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    $lines = @('[Version]', 'Signature="$Windows NT$"', "Class=$Class", "Provider=$Provider", "DriverVer=01/02/2026,$Version", '',
        '[Manufacturer]', "$Provider=Models,NTamd64.10.0...16299", '', '[Models.NTamd64.10.0...16299]')
    $n = 0
    foreach ($id in $Ids) { $n++; $lines += "Device$n = Install$n, $id" }
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
    Set-Content -LiteralPath ([IO.Path]::ChangeExtension($Path, '.cat')) -Value 'catalog' -Encoding ASCII
}
function Get-RelativeFiles([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return @() }
    $full = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/')
    @(Get-ChildItem -LiteralPath $Folder -Recurse -File | ForEach-Object { $_.FullName.Substring($full.Length).TrimStart('\', '/') -replace '\\', '/' } | Sort-Object)
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-excludehp-" + [guid]::NewGuid())
$global:TempDirectory = Join-Path $root 'Temp'
$global:SettingsDirectory = Join-Path $root 'Settings'
$global:DATDriverPackExplorerRun = $false
$global:ScriptRelease = 'test'
New-Item -Path $global:TempDirectory, $global:SettingsDirectory -ItemType Directory -Force | Out-Null
$overridesFile = Join-Path $global:SettingsDirectory 'DriverOverrides.json'
function Set-Overrides([object[]]$Rules) {
    if ($null -eq $Rules) { Remove-Item -LiteralPath $overridesFile -Force -ErrorAction SilentlyContinue; return }
    Set-Content -LiteralPath $overridesFile -Value ([ordered]@{ ExcludeDrivers = @($Rules) } | ConvertTo-Json -Depth 5) -Encoding UTF8
}

Write-Host 'The downloads left out, for a download that is staged under a number and named by a title'
$nameRule = [pscustomobject]@{ Name = 'NVIDIA by name'; Class = ''; Provider = ''; HardwareId = ''; NamePattern = 'NVIDIA*'; Reason = 'NoHardware'; BrokenVersion = '' }
$spFiles = @('SP143321.exe', 'SP150001.exe', 'SP150002.exe')
$stagingNames = @{ 'SP143321.exe' = '143321'; 'SP150001.exe' = '150001'; 'SP150002.exe' = '150002' }
$titles = @{ 'SP143321.exe' = 'NVIDIA Graphics Driver'; 'SP150001.exe' = 'Synaptics Fingerprint Driver'; 'SP150002.exe' = 'Intel Graphics Driver' }
$skips = @(Select-DATExcludedDownload -Rules @($nameRule) -FileNames $spFiles -StagingNames $stagingNames -DisplayNames $titles)
Assert-That ($skips.Count -eq 1 -and $skips[0].FileName -eq 'SP143321.exe') 'a rule on the name alone matches the title of the download: that one is left out'
Assert-That ($skips[0].Item['component'] -eq '143321' -and $skips[0].Item['downloaded'] -eq $false -and @($skips[0].Item['infs']).Count -eq 0) 'its entry names the folder it would have been staged in, the number'
Assert-That (@(Select-DATExcludedDownload -Rules @($nameRule) -FileNames $spFiles -StagingNames $stagingNames).Count -eq 0) 'without a title there is nothing in the name to match: everything is downloaded'
Assert-That (@(Select-DATExcludedDownload -Rules @($nameRule) -FileNames $spFiles -DisplayNames $titles)[0].Item['component'] -eq (Get-DATLatestStagingName -FileName 'SP143321.exe')) 'without a staging name the folder is made from the file name, as for a Dell download'
$numberRule = [pscustomobject]@{ Name = 'One SoftPaq'; Class = ''; Provider = ''; HardwareId = ''; NamePattern = '150001*'; Reason = 'NoHardware'; BrokenVersion = '' }
Assert-That (@(Select-DATExcludedDownload -Rules @($numberRule) -FileNames $spFiles -StagingNames $stagingNames -DisplayNames $titles)[0].FileName -eq 'SP150001.exe') 'a name pattern still matches the staging folder: here the number'
foreach ($uncertain in @(
        @{ What = 'a name pattern that does not end in *'; Rule = @{ NamePattern = '*Graphics Driver' } }
        @{ What = 'a name pattern with a class beside it'; Rule = @{ NamePattern = 'NVIDIA*'; Class = 'Display' } }
        @{ What = 'a rule on a hardware ID'; Rule = @{ HardwareId = 'PCI\VEN_10DE' } }
    )) {
    $rule = [pscustomobject]@{ Name = 'r'; Class = "$($uncertain.Rule.Class)"; Provider = ''; HardwareId = "$($uncertain.Rule.HardwareId)"; NamePattern = "$($uncertain.Rule.NamePattern)"; Reason = 'NoHardware'; BrokenVersion = '' }
    Assert-That (@(Select-DATExcludedDownload -Rules @($rule) -FileNames $spFiles -StagingNames $stagingNames -DisplayNames $titles).Count -eq 0) "$($uncertain.What) cannot be decided before the extraction"
}
$lastBuild = '[ { "rule": "Fingerprint", "reason": "Broken", "brokenVersion": "6.0.1.1", "component": "150001", "infs": [ { "inf": "synawudf.inf", "class": "Biometric", "version": "6.0.9.9", "date": "01/02/2026" } ], "newerVersion": "6.0.9.9", "downloaded": true } ]' | ConvertFrom-Json
$idRule = [pscustomobject]@{ Name = 'Fingerprint'; Class = ''; Provider = ''; HardwareId = 'USB\VID_06CB'; NamePattern = ''; Reason = 'Broken'; BrokenVersion = '6.0.1.1' }
$skips = @(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems @($lastBuild) -FileNames $spFiles -StagingNames $stagingNames -DisplayNames $titles)
Assert-That ($skips.Count -eq 1 -and $skips[0].FileName -eq 'SP150001.exe' -and @($skips[0].Item['infs'])[0]['inf'] -eq 'synawudf.inf' -and $skips[0].Item['newerVersion'] -eq '6.0.9.9') 'a SoftPaq the last build removed is left out by its number, with what that build found'
Assert-That (@(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems @($lastBuild) -FileNames @('SP150009.exe') -StagingNames @{ 'SP150009.exe' = '150009' } -DisplayNames @{ 'SP150009.exe' = 'Synaptics Fingerprint Driver' }).Count -eq 0) 'a new SoftPaq of the same driver has another number: downloaded and matched again'

# The lines added to the HP build, as they stand in the module
$hpBuild = "$(@($moduleFunctions.GetEnumerator() | Where-Object { $_.Value.Contains('Save-DATHPSoftPaqManifest -Manifest $spManifestSave') } | ForEach-Object { $_.Value })[0])"
$filterAt = $hpBuild.IndexOf('$hpDiscoveredSoftPaqIDs = @($SoftPaqIDs)')
$filterEnd = $hpBuild.IndexOf('$totalSoftPaqs = $SoftPaqIDs.Count')
$saveAt = $hpBuild.IndexOf('$SoftPaqIDs = @($hpDiscoveredSoftPaqIDs)')
$saveEnd = $hpBuild.IndexOf('# HP SoftPaqs mode handles its own multi-file download')
$fingerprintAt = $hpBuild.IndexOf('$spFingerprint = Get-DATSoftPaqFingerprint -SoftPaqIds $SoftPaqIDs')
$unchangedAt = $hpBuild.IndexOf('-- skipping rebuild')
$downloadAt = $hpBuild.IndexOf('Step 2: Download SoftPaqs')
$packagingAt = $hpBuild.IndexOf('-PackageVersion $spBuildVersion -Components $hpComponents.ToArray() `')

Write-Host 'Where the lines stand in the HP build'
Assert-That ($filterAt -gt 0 -and $filterEnd -gt $filterAt -and $saveAt -gt $filterEnd -and $saveEnd -gt $saveAt) 'the HP build has the lines that leave SoftPaqs out and the lines that save them'
Assert-That ($fingerprintAt -gt 0 -and $fingerprintAt -lt $filterAt -and $unchangedAt -gt $fingerprintAt -and $unchangedAt -lt $filterAt) 'the fingerprint and the check for an unchanged list come first, on the whole list'
Assert-That ($downloadAt -gt $filterEnd -and $hpBuild.IndexOf('$totalSoftPaqs = $SoftPaqIDs.Count') -eq $filterEnd -and $hpBuild.IndexOf('$totalSoftPaqs = ', $filterEnd + 1) -lt 0) 'the SoftPaqs are counted right after it, once, and downloaded after that'
Assert-That ($packagingAt -gt $downloadAt -and $hpBuild.IndexOf('-ExcludedDownloads @($hpExcludedDownloads | ForEach-Object { $_.Item })', $packagingAt) -lt ($packagingAt + 140)) 'they are handed to the packaging step for the manifest'
Assert-That ($saveAt -gt $packagingAt -and $hpBuild.IndexOf('softPaqIds           = @($SoftPaqIDs | Sort-Object { [long]$_ })', $saveAt) -gt $saveAt) 'the whole list is back before the manifest entry is written'
$filterLines = [scriptblock]::Create($hpBuild.Substring($filterAt, $filterEnd - $filterAt))
$saveLines = [scriptblock]::Create($hpBuild.Substring($saveAt, $saveEnd - $saveAt))

# One HP build: the lines that leave SoftPaqs out, the packaging step on the SoftPaqs that were
# "downloaded", and the lines that save the manifest entry. Listed is id -> title, in HP's order.
$OEM = 'HP'; $Model = 'EliteBook 840 G10'; $WindowsVersion = 'Windows 11'; $WindowsBuild = '24H2'; $Architecture = 'x64'
$DiscoveryPlatformID = '8B41'
function New-HPStaging([string]$Path, [string[]]$Ids) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
    New-Item -Path $Path -ItemType Directory -Force | Out-Null
    foreach ($id in $Ids) {
        switch ($id) {
            '143321' { New-TestInf -Path (Join-Path $Path '143321\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6') -Version '32.0.15.9999' -Provider 'NVIDIA' }
            '150001' { New-TestInf -Path (Join-Path $Path '150001\synawudf.inf') -Ids @('USB\VID_06CB&PID_00F9') -Version '6.0.9.9' -Class 'Biometric' -Provider 'Synaptics' }
            '150009' { New-TestInf -Path (Join-Path $Path '150009\synawudf.inf') -Ids @('USB\VID_06CB&PID_00F9') -Version '6.1.0.0' -Class 'Biometric' -Provider 'Synaptics' }
            '150002' { New-TestInf -Path (Join-Path $Path '150002\Graphics\igdlh.inf') -Ids @('PCI\VEN_8086&DEV_A7A0') -Version '32.0.101.1' -Provider 'Intel' }
        }
    }
}
function Invoke-HPBuild {
    param([System.Collections.Specialized.OrderedDictionary]$Listed, [switch]$Explorer)
    $script:Log.Clear()
    $global:DATDriverPackExplorerRun = [bool]$Explorer
    $SoftPaqIDs = @($Listed.Keys)
    $spNameMap = @{}
    foreach ($id in $Listed.Keys) { if ($Listed[$id]) { $spNameMap[$id] = $Listed[$id] } }
    # As the HP build has them when it reaches the lines
    $spManifestKey = Get-DATHPSoftPaqManifestKey -Model $Model -OSVersion $WindowsVersion -Build $WindowsBuild -Architecture $Architecture
    $spEntry = (Get-DATHPSoftPaqManifest)[$spManifestKey]
    $customDriverHash = Get-DATModelCustomDriverHash -OEM $OEM -Model $Model
    $spFingerprint = Get-DATSoftPaqFingerprint -SoftPaqIds $SoftPaqIDs
    $spBuildVersion = '30122026'
    $thrown = ''
    try { . $filterLines } catch { $thrown = "$($_.Exception.Message)" }
    $toDownload = @($SoftPaqIDs)
    $files = @(); $manifest = $null
    if (-not $thrown -and -not $Explorer) {
        $staging = Join-Path $root 'Staging'
        New-HPStaging $staging $toDownload
        $out = Join-Path $root 'Out'
        if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
        New-Item -Path $out -ItemType Directory -Force | Out-Null
        $hpComponents = @($toDownload | ForEach-Object { [ordered]@{ id = "SP$_"; name = "$($Listed[$_])"; version = '1'; category = 'Driver'; releaseDate = '2026-11-01'; type = 'SoftPaq' } })
        try {
            $null = Invoke-DATDriverFilePackaging -FilePath $staging -OEM $OEM -Model $Model -OS "$WindowsVersion $WindowsBuild" -Destination $out -Platform 'Download Only' `
                -DownloadOnlyExtractDestination $out -PackageVersion $spBuildVersion -Components $hpComponents `
                -ExcludedDownloads @($hpExcludedDownloads | ForEach-Object { $_.Item })
        } catch { $thrown = "$($_.Exception.Message)" }
        $extracted = Join-Path $out 'Extracted'
        $files = @(Get-RelativeFiles $extracted)
        $manifestPath = Join-Path $extracted 'DATDriverManifest.json'
        if (Test-Path -LiteralPath $manifestPath) { $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json }
        if (-not $thrown) { . $saveLines }
    }
    $global:DATDriverPackExplorerRun = $false
    [pscustomobject]@{ ToDownload = $toDownload; Files = $files; Manifest = $manifest; Error = $thrown; Log = @($script:Log)
        Entry = (Get-DATHPSoftPaqManifest)[$spManifestKey]; Fingerprint = $spFingerprint }
}
$listed = [ordered]@{ '143321' = 'NVIDIA Graphics Driver'; '150001' = 'Synaptics Fingerprint Driver'; '150002' = 'Intel Graphics Driver' }

Write-Host 'Without rules the HP build is what it was'
Set-Overrides $null
$plain = Invoke-HPBuild -Listed $listed
Assert-That ($plain.Error -eq '' -and ($plain.ToDownload -join ',') -eq '143321,150001,150002') 'every SoftPaq is downloaded'
Assert-That (@($plain.Log | Where-Object { $_ -like '*xclude rule*' }).Count -eq 0 -and -not ($plain.Manifest.PSObject.Properties.Name -contains 'excludedDrivers')) 'the log and the package manifest say nothing about rules'
Assert-That (($plain.Entry.softPaqIds -join ',') -eq '143321,150001,150002' -and $plain.Entry.fingerprint -eq $plain.Fingerprint -and (@($plain.Entry.PSObject.Properties.Name) -join ',') -eq 'platformId,softPaqIds,fingerprint,version,lastBuilt,lastChecked,lastVerified,intuneAppId,configMgrPackageId') 'the manifest entry has the fields it had, and no others'
Remove-Item -LiteralPath (Get-DATHPSoftPaqManifestPath) -Force

Write-Host 'First build with a rule on the name and a rule on a hardware ID'
$rules = @(
    @{ Name = 'NVIDIA graphics'; OEM = @('HP'); Models = @('EliteBook 840 G10'); NamePattern = 'NVIDIA*'; Reason = 'NoHardware' }
    @{ Name = 'Fingerprint'; OEM = @('HP'); Models = @('*'); HardwareId = 'USB\VID_06CB'; Reason = 'Broken'; BrokenVersion = '6.0.1.1' }
)
Set-Overrides $rules
$first = Invoke-HPBuild -Listed $listed
Assert-That ($first.Error -eq '' -and ($first.ToDownload -join ',') -eq '150001,150002') 'the SoftPaq the name rule matches by its title is not downloaded; the one the hardware ID rule will match is, as nothing says what is in it'
Assert-That (@($first.Log | Where-Object { $_ -like "1 *Exclude rule 'NVIDIA graphics' (NoHardware) matches its name -- not downloading SP143321.exe (NVIDIA Graphics Driver)" }).Count -eq 1) 'the log names the SoftPaq left out, with its title'
Assert-That (($first.Files | Where-Object { $_ -ne 'DATDriverManifest.json' }) -join '|' -eq '150002/Graphics/igdlh.cat|150002/Graphics/igdlh.inf') 'the package has neither: the fingerprint SoftPaq was removed after extraction'
$byRule = @{}; foreach ($x in @($first.Manifest.excludedDrivers)) { $byRule[$x.rule] = $x }
Assert-That (@($first.Manifest.excludedDrivers).Count -eq 2 -and $byRule['NVIDIA graphics'].component -eq '143321' -and $byRule['NVIDIA graphics'].downloaded -eq $false -and $byRule['Fingerprint'].component -eq '150001' -and $byRule['Fingerprint'].downloaded -eq $true -and @($byRule['Fingerprint'].infs)[0].inf -eq 'synawudf.inf') 'the package manifest lists both, one as not downloaded and one with its INF file'
Assert-That ($byRule['Fingerprint'].newerVersion -eq '6.0.9.9' -and @($first.Log | Where-Object { $_ -like "2 *Exclude rule 'Fingerprint' keeps 150001 out because version 6.0.1.1 is broken, and the sources now have version 6.0.9.9*" }).Count -eq 1) 'and the notice of a newer version than the broken one'
Assert-That (($first.Entry.softPaqIds -join ',') -eq '143321,150001,150002' -and $first.Entry.fingerprint -eq $plain.Fingerprint) 'the SoftPaqs left out count as built: the manifest entry has the whole list and its fingerprint, so the next build sees an unchanged list'
Assert-That (@($first.Entry.excludedDrivers).Count -eq 2 -and $first.Entry.customDriverHash -match '^[0-9a-f]{64}$' -and $first.Entry.customDriverHash -eq $first.Manifest.customDriverHash) 'and what was left out and removed, with the hash of the rules'
Assert-That (@($first.Log | Where-Object { $_ -like '1 *SoftPaq manifest updated for EliteBook 840 G10 (v30122026, 3 SoftPaqs)' }).Count -eq 1) 'the log line of the manifest counts what HP listed'

Write-Host 'The same build again (a forced rebuild, or a package that is gone)'
$second = Invoke-HPBuild -Listed $listed
Assert-That ($second.Error -eq '' -and ($second.ToDownload -join ',') -eq '150002') 'the SoftPaq the last build removed is not downloaded either'
Assert-That (@($second.Log | Where-Object { $_ -like "1 *Exclude rule 'Fingerprint' (Broken) removed it from the last build, and nothing has changed since -- not downloading SP150001.exe (Synaptics Fingerprint Driver)" }).Count -eq 1 -and @($second.Log | Where-Object { $_ -like "*'NVIDIA graphics' (NoHardware) matches its name -- not downloading SP143321.exe*" }).Count -eq 1) 'the log says why for each'
$byRule = @{}; foreach ($x in @($second.Manifest.excludedDrivers)) { $byRule[$x.rule] = $x }
Assert-That (@($second.Manifest.excludedDrivers).Count -eq 2 -and $byRule['Fingerprint'].downloaded -eq $false -and @($byRule['Fingerprint'].infs)[0].version -eq '6.0.9.9' -and $byRule['Fingerprint'].newerVersion -eq '6.0.9.9') 'the package manifest has the INF file and the notice the last build found'
Assert-That (@($second.Log | Where-Object { $_ -like "2 *Exclude rule 'Fingerprint' keeps 150001 out because version 6.0.1.1 is broken*" }).Count -eq 1 -and @($second.Log | Where-Object { $_ -like '*nothing removed*' }).Count -eq 0) 'the notice is repeated, and no rule is said to match nothing'
Assert-That (($second.Files -join '|') -eq ($first.Files -join '|') -and $second.Manifest.customDriverHash -eq $first.Manifest.customDriverHash -and @($second.Entry.excludedDrivers).Count -eq 2 -and ($second.Entry.softPaqIds -join ',') -eq '143321,150001,150002') 'the package, the hash and the manifest entry are the same'

Write-Host 'HP lists a new SoftPaq of the excluded driver'
$newList = [ordered]@{ '143321' = 'NVIDIA Graphics Driver'; '150009' = 'Synaptics Fingerprint Driver'; '150002' = 'Intel Graphics Driver' }
$third = Invoke-HPBuild -Listed $newList
Assert-That ($third.Error -eq '' -and ($third.ToDownload -join ',') -eq '150009,150002') 'it is another file: downloaded, extracted and matched again'
$byRule = @{}; foreach ($x in @($third.Manifest.excludedDrivers)) { $byRule[$x.rule] = $x }
Assert-That ($byRule['Fingerprint'].component -eq '150009' -and $byRule['Fingerprint'].downloaded -eq $true -and $byRule['Fingerprint'].newerVersion -eq '6.1.0.0' -and @($third.Files | Where-Object { $_ -like '150009/*' }).Count -eq 0) 'and removed from the package, with the notice of its version'
Assert-That (($third.Entry.softPaqIds -join ',') -eq '143321,150002,150009' -and @($third.Entry.excludedDrivers | Where-Object { $_.component -eq '150009' }).Count -eq 1) 'the manifest entry follows'

Write-Host 'A changed rule: what the last build removed is not trusted'
$rules[1]['HardwareId'] = 'USB\VID_06CB&PID_00F9'
Set-Overrides $rules
$fourth = Invoke-HPBuild -Listed $newList
Assert-That ($fourth.Error -eq '' -and ($fourth.ToDownload -join ',') -eq '150009,150002' -and $fourth.Manifest.customDriverHash -ne $third.Manifest.customDriverHash) 'the SoftPaq is downloaded and matched again under the new rule'

Write-Host 'A rule for another OEM or model, a Driver Pack Explorer read, and rules that leave nothing'
Set-Overrides @(@{ Name = 'NVIDIA graphics'; OEM = @('Dell'); Models = @('*'); NamePattern = 'NVIDIA*'; Reason = 'NoHardware' }, @{ Name = 'Other model'; OEM = @('HP'); Models = @('ZBook Fury 16 G10'); NamePattern = 'NVIDIA*'; Reason = 'NoHardware' })
Remove-Item -LiteralPath (Get-DATHPSoftPaqManifestPath) -Force
$other = Invoke-HPBuild -Listed $listed
Assert-That ($other.Error -eq '' -and ($other.ToDownload -join ',') -eq '143321,150001,150002' -and -not ($other.Entry.PSObject.Properties.Name -contains 'excludedDrivers') -and -not ($other.Entry.PSObject.Properties.Name -contains 'customDriverHash')) 'rules that do not name the model leave the build and the manifest entry as they were'
Set-Overrides @(@{ Name = 'NVIDIA graphics'; OEM = @('HP'); Models = @('*'); NamePattern = 'NVIDIA*'; Reason = 'NoHardware' })
$explorer = Invoke-HPBuild -Listed $listed -Explorer
Assert-That ($explorer.Error -eq '' -and ($explorer.ToDownload -join ',') -eq '143321,150001,150002') 'a Driver Pack Explorer read shows every SoftPaq, as it does for Dell and Lenovo'
Set-Overrides @(@{ Name = 'Everything by name'; OEM = @('HP'); Models = @('*'); NamePattern = '1*'; Reason = 'NoHardware' })
$none = Invoke-HPBuild -Listed $listed
Assert-That ($none.Error -like 'Every SoftPaq for EliteBook 840 G10 is kept out by an exclude rule*') 'rules that leave no SoftPaq stop the model with an error that says so'

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
