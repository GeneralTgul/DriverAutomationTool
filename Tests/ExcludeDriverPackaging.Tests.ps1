<#
    Tests for Exclude Drivers in the packaging step: Invoke-DATDriverFilePackaging runs on a
    made-up folder of extracted drivers, in the layout of a Latest Drivers build (one folder per
    Dell DUP, HP SoftPaq or Lenovo package) and of a driver pack, with and without exclude rules
    in Settings\DriverOverrides.json, and with a rule and a custom driver folder for the same
    driver. Checked: what is left in the folder that becomes the package, DATDriverManifest.json
    and the log. Without a rule for the model, the folder and the manifest are what they were
    before the feature.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\ExcludeDriverPackaging.Tests.ps1
    With -BaselineModule <path to another DriverAutomationToolCore.psm1>, for example upstream's,
    the same builds are also run with that module and the manifests are compared field by field.
    Nothing is downloaded and no real driver is used: the INF files are a few made-up lines. The
    build runs as Download Only with extraction, which ends after the manifest: the WIM itself is
    not created here.
#>
param ([string]$BaselineModule)
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Invoke-DATDriverFilePackaging', 'New-DATDriverManifest', 'ConvertTo-DATSafePathSegment', 'Sort-DATCanonicalObjects', 'Get-DATSettingsDirectory',
    'Get-DATDriverOverridesPath', 'Get-DATDriverOverrides', 'Select-DATCustomDriverEntry', 'Resolve-DATCustomDriverFolder', 'Get-DATInfHardwareId',
    'Get-DATFolderInfHardwareId', 'Get-DATSourceComponentPath', 'Get-DATCustomDriverOverlap', 'Get-DATCustomDriverHash', 'Test-DATCustomDriverHashChanged',
    'Get-DATModelCustomDriver', 'Get-DATModelCustomDriverHash', 'Invoke-DATCustomDriverInjection',
    'Get-DATDriverExcludeRule', 'Get-DATInfProvider', 'Test-DATDriverExcludeMatch', 'Get-DATModelExcludeRule', 'Invoke-DATDriverExclusion',
    'Get-DATLatestStagingName', 'Select-DATExcludedDownload', 'Get-DATExcludedDownload')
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

# Stand-ins for the tool around the packaging step
$script:Log = [System.Collections.Generic.List[string]]::new()
$script:ScanOnly = @()
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $script:Log.Add("$Severity $Value") }
function Set-DATRegistryValue { param($Name, $Value, $Type) }
function Wait-DATBuildPause { param($Checkpoint) $false }
function Invoke-DATDownloadDefenderScan { param($Paths, $ScanOnlyPaths, $OEM, $Model, $OS, $Kind, $CleanupPaths, [switch]$Append) $script:ScanOnly = @($ScanOnlyPaths) }
function Invoke-DATSecurityScanStep { param($Path, $OEM, $Model, $OS, $Kind, $DownloadPaths, $WorkDirectory) }
function Send-DATDriverManifest { param($OEM, $Model, $OS, $Platform) }
function Test-DATLongPathsEnabled { $true }
function Get-DATEffectiveWimEngine { 'wimlib' }
function Get-DATDriverPackProblem { param($DriverFolder, $FilePath, $OEM, $Model, $ExtractionFailure) $null }
function Get-DATFileCountExtended { param($Path) @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue).Count }

# A made-up INF file with x64 hardware IDs
function New-TestInf {
    param([string]$Path, [string[]]$Ids, [string]$Version = '1.0.0.1', [string]$Class = 'Display', [string]$Provider = 'Contoso')
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    $lines = @('[Version]', 'Signature="$Windows NT$"', "Class=$Class", "Provider=$Provider", "DriverVer=01/02/2026,$Version", '',
        '[Manufacturer]', "$Provider=Models,NTamd64.10.0...16299", '', '[Models.NTamd64.10.0...16299]')
    $n = 0
    foreach ($id in $Ids) { $n++; $lines += "Device$n = Install$n, $id" }
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
    Set-Content -LiteralPath ([IO.Path]::ChangeExtension($Path, '.sys')) -Value "binary of $([IO.Path]::GetFileName($Path)) $Version" -Encoding ASCII
    Set-Content -LiteralPath ([IO.Path]::ChangeExtension($Path, '.cat')) -Value 'catalog' -Encoding ASCII
}
function Get-RelativeFiles([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return @() }
    $full = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/')
    @(Get-ChildItem -LiteralPath $Folder -Recurse -File | ForEach-Object { $_.FullName.Substring($full.Length).TrimStart('\', '/') -replace '\\', '/' } | Sort-Object)
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-excludepack-" + [guid]::NewGuid())
$global:TempDirectory = Join-Path $root 'Temp'
$global:SettingsDirectory = Join-Path $root 'Settings'
$global:DATDriverPackExplorerRun = $false
$global:ScriptRelease = 'test'
New-Item -Path $global:TempDirectory -ItemType Directory -Force | Out-Null
$overridesFile = Join-Path $global:SettingsDirectory 'DriverOverrides.json'
$customRoot = Join-Path $global:SettingsDirectory 'CustomDrivers'
$script:NvidiaVersion = '32.0.15.9999'
$script:NvidiaStaged = $true

# The staging folder of a Latest Drivers build: one folder per component (Dell DUP names here; an
# HP SoftPaq number or a Lenovo package name is the same layout)
function New-LatestStaging([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
    if ($script:NvidiaStaged) {
        New-TestInf -Path (Join-Path $Path 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version $script:NvidiaVersion -Provider 'NVIDIA'
        New-TestInf -Path (Join-Path $Path 'Video_NVIDIA_F1K2T\HDAudio\nvhda.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE') -Version '1.4.5.3' -Class 'MEDIA' -Provider 'NVIDIA'
    }
    New-TestInf -Path (Join-Path $Path 'Video_Intel_9XW3M\Graphics\igdlh.inf') -Ids @('PCI\VEN_8086&DEV_A7A0') -Version '32.0.101.1' -Provider 'Intel'
    New-TestInf -Path (Join-Path $Path 'Audio_Realtek_7HV5C\hdx.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10EC') -Version '6.0.9.1' -Class 'MEDIA' -Provider 'Realtek'
}
# An extracted driver pack: model\OS\arch\category\release\..., a folder per INF and no component list
function New-PackStaging([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
    New-TestInf -Path (Join-Path $Path 'Latitude5440\win11\x64\video\F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version $script:NvidiaVersion -Provider 'NVIDIA'
    New-TestInf -Path (Join-Path $Path 'Latitude5440\win11\x64\video\F1K2T\HDAudio\nvhda.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE') -Version '1.4.5.3' -Class 'MEDIA' -Provider 'NVIDIA'
    New-TestInf -Path (Join-Path $Path 'Latitude5440\win11\x64\video\9XW3M\Graphics\igdlh.inf') -Ids @('PCI\VEN_8086&DEV_A7A0') -Version '32.0.101.1' -Provider 'Intel'
    New-TestInf -Path (Join-Path $Path 'Latitude5440\win11\x64\audio\7HV5C\hdx.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10EC') -Version '6.0.9.1' -Class 'MEDIA' -Provider 'Realtek'
}
$latestComponents = @(
    [ordered]@{ id = 'F1K2T'; name = 'NVIDIA Graphics Driver'; version = '32.0.15.9999'; category = 'Video'; releaseDate = '2026-11-01'; criticality = 'Recommended'; type = 'DRVR' }
    [ordered]@{ id = '9XW3M'; name = 'Intel Graphics Driver'; version = '32.0.101.1'; category = 'Video'; releaseDate = '2026-10-01'; criticality = 'Recommended'; type = 'DRVR' }
    [ordered]@{ id = '7HV5C'; name = 'Realtek Audio Driver'; version = '6.0.9.1'; category = 'Audio'; releaseDate = '2026-09-01'; criticality = 'Optional'; type = 'DRVR' }
)

# One build through the packaging step. Returns the files of the package, the manifest and the error.
function Invoke-TestBuild {
    param([string]$OEM = 'Dell', [string]$Model = 'Latitude 5440', [switch]$Pack, [string]$CustomDriverPath, [object[]]$ExcludedDownloads)
    $staging = Join-Path $root 'Staging'
    if ($Pack) { New-PackStaging $staging } else { New-LatestStaging $staging }
    $out = Join-Path $root 'Out'
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
    New-Item -Path $out -ItemType Directory -Force | Out-Null
    $script:Log.Clear(); $script:ScanOnly = @()
    $params = @{ FilePath = $staging; OEM = $OEM; Model = $Model; OS = 'Windows 11 24H2'; Destination = $out; Platform = 'Download Only'
        DownloadOnlyExtractDestination = $out; PackageVersion = '30122026' }
    if (-not $Pack) { $params['Components'] = $latestComponents }
    if ($CustomDriverPath) { $params['CustomDriverPath'] = $CustomDriverPath }
    if ($ExcludedDownloads) { $params['ExcludedDownloads'] = $ExcludedDownloads }
    $global:DATExcludedDriversResult = @()
    $thrown = ''
    try { $null = Invoke-DATDriverFilePackaging @params } catch { $thrown = "$($_.Exception.Message)" }
    $extracted = Join-Path $out 'Extracted'
    $manifestPath = Join-Path $extracted 'DATDriverManifest.json'
    $manifest = if (Test-Path -LiteralPath $manifestPath) { Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json } else { $null }
    [pscustomobject]@{ Files = @(Get-RelativeFiles $extracted); Manifest = $manifest; Error = $thrown; Log = @($script:Log) }
}
function Set-Overrides([object[]]$Rules, [object[]]$Custom) {
    if (-not (Test-Path -LiteralPath $global:SettingsDirectory)) { New-Item -Path $global:SettingsDirectory -ItemType Directory -Force | Out-Null }
    $content = [ordered]@{}
    if ($null -ne $Custom) { $content['CustomDrivers'] = @($Custom) }
    $content['ExcludeDrivers'] = @($Rules)
    Set-Content -LiteralPath $overridesFile -Value ($content | ConvertTo-Json -Depth 5) -Encoding UTF8
}
$upstreamManifestFields = 'schema,generated,toolVersion,oem,model,os,packageVersion,source,componentCount,driverInfCount,components,drivers'
$latestFiles = @('Audio_Realtek_7HV5C/hdx', 'Video_Intel_9XW3M/Graphics/igdlh', 'Video_NVIDIA_F1K2T/Display.Driver/nvdm', 'Video_NVIDIA_F1K2T/HDAudio/nvhda') |
    ForEach-Object { "$_.cat"; "$_.inf"; "$_.sys" }
$fourModels = @('Latitude 5440', 'Latitude 5550', 'Precision 3591', 'Precision 5690')
$nvidiaRule = @{ Name = 'NVIDIA graphics'; OEM = @('Dell'); Models = $fourModels; Class = 'Display'; Provider = 'NVIDIA'; Reason = 'NoHardware' }

Write-Host 'Off by default: no rule for the model'
$off = Invoke-TestBuild
Assert-That ($off.Error -eq '' -and (@($off.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields) 'without DriverOverrides.json the manifest has upstream''s fields and no others'
Assert-That ((($off.Files | Where-Object { $_ -ne 'DATDriverManifest.json' }) -join '|') -eq (($latestFiles | Sort-Object) -join '|')) 'and the package has the staged files and nothing else'
Assert-That (@($off.Log | Where-Object { $_ -like '*exclude rule*' }).Count -eq 0) 'the log says nothing about exclude rules'
Set-Overrides @(@{ Name = 'Other OEM'; OEM = @('HP'); Models = @('*'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'NoHardware' },
    @{ Name = 'Other model'; OEM = @('Dell'); Models = @('Latitude 5430'); HardwareId = 'PCI\VEN_10DE'; Reason = 'Broken' })
$notListed = Invoke-TestBuild
Assert-That ($notListed.Error -eq '' -and (@($notListed.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields -and $notListed.Manifest.driverInfCount -eq 4) 'rules for another OEM and another model change nothing for this one'
Assert-That (@($notListed.Log | Where-Object { $_ -like '*exclude rule*' }).Count -eq 0 -and (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -eq '') 'no line in the log and no hash'
if ($BaselineModule) {
    Write-Host "Off by default: compared with $BaselineModule"
    $baseline = Get-ModuleFunctions $BaselineModule
    $compare = {
        param($label, $buildArgs)
        $mine = Invoke-TestBuild @buildArgs
        foreach ($name in 'Invoke-DATDriverFilePackaging', 'New-DATDriverManifest') { . ([scriptblock]::Create($baseline[$name])) }
        $ranBaseline = $baseline['Invoke-DATDriverFilePackaging'].Contains((Get-Command Invoke-DATDriverFilePackaging).Definition.Trim())
        $theirs = Invoke-TestBuild @buildArgs
        foreach ($name in 'Invoke-DATDriverFilePackaging', 'New-DATDriverManifest') { . ([scriptblock]::Create($moduleFunctions[$name])) }
        $strip = { param($m) $m.generated = ''; $m | ConvertTo-Json -Depth 8 }
        Assert-That ($ranBaseline -and $theirs.Error -eq '' -and $mine.Error -eq '' -and (& $strip $mine.Manifest) -eq (& $strip $theirs.Manifest)) "$label`: the manifest is the same but for the time stamp"
        Assert-That (($mine.Files -join '|') -eq ($theirs.Files -join '|')) "$label`: the package has the same files"
        Assert-That ((($mine.Log | ForEach-Object { $_ }) -join "`n") -eq (($theirs.Log | ForEach-Object { $_ }) -join "`n")) "$label`: the log is the same, line for line"
    }
    . $compare 'rules for other models, Latest Drivers' @{}
    . $compare 'rules for other models, driver pack' @{ Pack = $true }
    Set-Overrides @()
    . $compare 'an empty ExcludeDrivers list' @{}
    Remove-Item -LiteralPath $overridesFile -Force
    . $compare 'no DriverOverrides.json' @{}
}

Write-Host 'A rule on class and provider in a Latest Drivers build (one folder per component)'
Set-Overrides @($nvidiaRule)
$excluded = Invoke-TestBuild
Assert-That ($excluded.Error -eq '') 'the build runs'
Assert-That (@($excluded.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'the whole component is gone: the graphics INF that matched and the HDMI audio INF beside it'
Assert-That (@($excluded.Files | Where-Object { $_ -like 'Video_Intel_9XW3M/*' -or $_ -like 'Audio_Realtek_7HV5C/*' }).Count -eq 6 -and $excluded.Files.Count -eq 7) 'the other components are untouched, and nothing is added'
Assert-That ((@($excluded.Manifest.PSObject.Properties.Name) -join ',') -eq "$upstreamManifestFields,excludedDrivers,customDriverHash") 'the manifest gets two fields after upstream''s'
$item = @($excluded.Manifest.excludedDrivers)[0]
Assert-That (@($excluded.Manifest.excludedDrivers).Count -eq 1 -and $item.rule -eq 'NVIDIA graphics' -and $item.reason -eq 'NoHardware' -and $item.component -eq 'Video_NVIDIA_F1K2T') 'excludedDrivers names the rule, the reason and the component'
Assert-That (@($item.infs).Count -eq 2 -and @($item.infs | Where-Object { $_.inf -eq 'nvdm.inf' })[0].version -eq '32.0.15.9999' -and @($item.infs | Where-Object { $_.inf -eq 'nvhda.inf' })[0].class -eq 'MEDIA') 'with the INF files and versions that were removed'
Assert-That ($item.PSObject.Properties.Name -notcontains 'fullPath') 'and no path of the build machine'
Assert-That ($item.downloaded -eq $true -and $item.newerVersion -eq '') 'it was downloaded and then removed, and there is no notice of a newer version'
Assert-That ($excluded.Manifest.driverInfCount -eq 2 -and @($excluded.Manifest.drivers | Where-Object { $_.inf -like 'nv*' }).Count -eq 0) 'the driver list is what the package has'
Assert-That ($excluded.Manifest.customDriverHash -match '^[0-9a-f]{64}$' -and $excluded.Manifest.customDriverHash -eq (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440')) 'customDriverHash is the hash the Latest Drivers manifest compares'
Assert-That (@($excluded.Log | Where-Object { $_ -like "1 *Exclude rule 'NVIDIA graphics' (NoHardware) matches the source component Video_NVIDIA_F1K2T (2 .inf file(s)) -- removing it*" }).Count -eq 1) 'the log says what was removed, and why'
Assert-That (@($script:ScanOnly).Count -eq 0) 'nothing is handed to the scan as the admin''s own files'
$again = Invoke-TestBuild
Assert-That ($again.Manifest.customDriverHash -eq $excluded.Manifest.customDriverHash -and ($again.Files -join '|') -eq ($excluded.Files -join '|')) 'the next build is the same'
$without = @(); $with = @()
foreach ($model in @($fourModels + @('Latitude 5430', 'OptiPlex 7020'))) {
    $build = Invoke-TestBuild -Model $model
    if (@($build.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) { $without += $model } elseif ((@($build.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields) { $with += $model }
}
Assert-That (($without -join ',') -eq ($fourModels -join ',') -and ($with -join ',') -eq 'Latitude 5430,OptiPlex 7020') 'one rule for four of six models: four packages without the driver, two with it and upstream''s manifest'
$global:DATDriverPackExplorerRun = $true
$explorer = Invoke-TestBuild
$global:DATDriverPackExplorerRun = $false
Assert-That ($explorer.Error -eq '' -and @($explorer.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 6) 'a Driver Pack Explorer read shows the vendor''s drivers, the excluded one too'

Write-Host 'A rule on a hardware ID, and one on a name'
Set-Overrides @(@{ Name = 'NVIDIA by ID'; OEM = @('*'); Models = @('*'); HardwareId = 'PCI\VEN_10DE'; Reason = 'NoHardware' })
$byId = Invoke-TestBuild
Assert-That ($byId.Error -eq '' -and @($byId.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and $byId.Files.Count -eq 7) 'the vendor part of a hardware ID removes the component and nothing else'
$hpBuild = Invoke-TestBuild -OEM 'HP' -Model 'HP EliteBook 840 G8'
Assert-That ($hpBuild.Error -eq '' -and @($hpBuild.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and @($hpBuild.Manifest.excludedDrivers)[0].rule -eq 'NVIDIA by ID') 'a rule for every OEM does the same in another OEM''s build'
Set-Overrides @(@{ Name = 'Realtek audio'; OEM = @('Dell'); Models = @('*'); NamePattern = 'Audio_Realtek_*'; Reason = 'Broken'; BrokenVersion = '6.0.9.1' })
$byName = Invoke-TestBuild
Assert-That ($byName.Error -eq '' -and @($byName.Files | Where-Object { $_ -like 'Audio_Realtek_7HV5C/*' }).Count -eq 0 -and $byName.Files.Count -eq 10) 'a pattern on the component folder removes that component and nothing else'
Assert-That (@($byName.Manifest.excludedDrivers)[0].reason -eq 'Broken' -and @($byName.Manifest.excludedDrivers)[0].brokenVersion -eq '6.0.9.1') 'the manifest carries the reason and the version that was broken'
Set-Overrides @(@{ Name = 'One INF'; OEM = @('Dell'); Models = @('*'); NamePattern = 'nvhda.inf'; Reason = 'Broken' })
$byInf = Invoke-TestBuild
Assert-That ($byInf.Error -eq '' -and @($byInf.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'a pattern on one INF file name still removes the whole component it belongs to'
Set-Overrides @(@{ Name = 'By provider'; OEM = @('Dell'); Models = @('*'); Provider = 'NVIDIA'; Reason = 'NoHardware' }, @{ Name = 'By ID'; OEM = @('Dell'); Models = @('*'); HardwareId = 'PCI\VEN_10DE'; Reason = 'NoHardware' },
    @{ Name = 'Realtek'; OEM = @('Dell'); Models = @('*'); Provider = 'Realtek'; Reason = 'NoHardware' })
$several = Invoke-TestBuild
Assert-That ($several.Error -eq '' -and $several.Files.Count -eq 4 -and @($several.Files | Where-Object { $_ -like 'Video_Intel_9XW3M/*' }).Count -eq 3) 'several rules: each removes its component'
Assert-That ((@($several.Manifest.excludedDrivers | ForEach-Object { "$($_.rule)=$($_.component)" }) -join ',') -eq 'By provider=Video_NVIDIA_F1K2T,Realtek=Audio_Realtek_7HV5C') 'a component two rules match is listed once, under the first'

Write-Host 'A newer version of an excluded driver'
Set-Overrides @(@{ Name = 'NVIDIA broken'; OEM = @('Dell'); Models = @('Latitude 5440'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken'; BrokenVersion = '32.0.15.9999' })
$hashBroken = Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'
$script:NvidiaVersion = '33.0.1.1'
$newer = Invoke-TestBuild
$script:NvidiaVersion = '32.0.15.9999'
Assert-That ($newer.Error -eq '' -and @($newer.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'stays out: a rule never matches on the version'
$item = @($newer.Manifest.excludedDrivers)[0]
Assert-That ($item.reason -eq 'Broken' -and $item.brokenVersion -eq '32.0.15.9999' -and @($item.infs | Where-Object { $_.inf -eq 'nvdm.inf' })[0].version -eq '33.0.1.1') 'the manifest has the version that was broken and the newer one that was removed'
Assert-That ($newer.Manifest.customDriverHash -eq $hashBroken) 'and the hash is the same: the rule did not change'

Write-Host 'The notice of a newer version than the broken one'
Assert-That ($item.newerVersion -eq '33.0.1.1') 'newerVersion in the manifest is the version the sources have now'
Assert-That (@($newer.Log | Where-Object { $_ -like "2 *Exclude rule 'NVIDIA broken' keeps Video_NVIDIA_F1K2T out because version 32.0.15.9999 is broken, and the sources now have version 33.0.1.1 -- test it, and remove the rule if it works*" }).Count -eq 1) 'and the log has a warning that says what to do'
$same = Invoke-TestBuild
Assert-That (@($same.Manifest.excludedDrivers)[0].newerVersion -eq '' -and @($same.Log | Where-Object { $_ -like '2 *Exclude rule*' }).Count -eq 0) 'the broken version itself: no notice'
Set-Overrides @(@{ Name = 'NVIDIA broken'; OEM = @('Dell'); Models = @('Latitude 5440'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken'; BrokenVersion = '32.0.16' })
$older = Invoke-TestBuild
Assert-That (@($older.Manifest.excludedDrivers)[0].newerVersion -eq '' -and @($older.Log | Where-Object { $_ -like '2 *Exclude rule*' }).Count -eq 0) 'a version below the broken one, written with three parts: no notice'
$script:NvidiaVersion = '33.0.1.1'
Set-Overrides @(@{ Name = 'NVIDIA broken'; OEM = @('Dell'); Models = @('Latitude 5440'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken' })
$noVersion = Invoke-TestBuild
Assert-That ($noVersion.Error -eq '' -and @($noVersion.Manifest.excludedDrivers)[0].newerVersion -eq '' -and @($noVersion.Log | Where-Object { $_ -like '2 *Exclude rule*' }).Count -eq 0) 'Broken without a BrokenVersion: nothing to compare with, no notice'
Set-Overrides @(@{ Name = 'NVIDIA gone'; OEM = @('Dell'); Models = @('Latitude 5440'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'NoHardware' })
$noHardware = Invoke-TestBuild
Assert-That (@($noHardware.Manifest.excludedDrivers)[0].newerVersion -eq '' -and @($noHardware.Log | Where-Object { $_ -like '2 *Exclude rule*' }).Count -eq 0) 'the reason NoHardware: never a notice, whatever the version'
Set-Overrides @(@{ Name = 'NVIDIA audio'; OEM = @('Dell'); Models = @('Latitude 5440'); NamePattern = 'nvhda.inf'; Reason = 'Broken'; BrokenVersion = '1.4.5.3' })
$otherInf = Invoke-TestBuild
Assert-That (@($otherInf.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and @($otherInf.Manifest.excludedDrivers)[0].newerVersion -eq '') 'only the INF files the rule matched are compared, not the others in the component'
$script:NvidiaVersion = '32.0.15.9999'

Write-Host 'Components a Latest Drivers build left out before the download'
Set-Overrides @(@{ Name = 'NVIDIA broken'; OEM = @('Dell'); Models = @('Latitude 5440'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken'; BrokenVersion = '32.0.15.1' })
$learned = Invoke-TestBuild
$resultAfterBuild = @($global:DATExcludedDriversResult)
Assert-That ($resultAfterBuild.Count -eq 1 -and $resultAfterBuild[0]['component'] -eq 'Video_NVIDIA_F1K2T' -and $resultAfterBuild[0]['newerVersion'] -eq '32.0.15.9999') 'a build leaves what it removed for the Latest Drivers manifest entry'
$leftOut = [ordered]@{ rule = 'NVIDIA broken'; reason = 'Broken'; brokenVersion = '32.0.15.1'; component = 'Video_NVIDIA_F1K2T'
    infs = @([ordered]@{ inf = 'nvdm.inf'; class = 'Display'; version = '32.0.15.9999'; date = '01/02/2026' }); newerVersion = '32.0.15.9999'; downloaded = $false }
$script:NvidiaStaged = $false
$skipped = Invoke-TestBuild -ExcludedDownloads @($leftOut)
$script:NvidiaStaged = $true
Assert-That ($skipped.Error -eq '' -and (($skipped.Files | Where-Object { $_ -ne 'DATDriverManifest.json' }) -join '|') -eq (($learned.Files | Where-Object { $_ -ne 'DATDriverManifest.json' }) -join '|')) 'the package without the download is the package with the download removed'
$item = @($skipped.Manifest.excludedDrivers)[0]
Assert-That (@($skipped.Manifest.excludedDrivers).Count -eq 1 -and $item.component -eq 'Video_NVIDIA_F1K2T' -and $item.downloaded -eq $false -and @($item.infs)[0].version -eq '32.0.15.9999') 'the manifest lists the component as not downloaded, with the INF files the last build found'
Assert-That ($skipped.Manifest.customDriverHash -eq $learned.Manifest.customDriverHash) 'the hash is the same'
Assert-That (@($skipped.Log | Where-Object { $_ -like "*Exclude rule 'NVIDIA broken'*nothing removed*" }).Count -eq 0) 'the log does not say that the rule matched nothing'
Assert-That (@($skipped.Log | Where-Object { $_ -like "2 *Exclude rule 'NVIDIA broken' keeps Video_NVIDIA_F1K2T out because version 32.0.15.1 is broken, and the sources now have version 32.0.15.9999*" }).Count -eq 1) 'the notice of a newer version is repeated at every build'
Assert-That (@($global:DATExcludedDriversResult).Count -eq 1 -and @($global:DATExcludedDriversResult)[0]['downloaded'] -eq $false) 'and the component is kept for the next build'
foreach ($build in @(
        @{ OEM = 'Dell'; Save = 'Save-DATDellLatestManifest -Manifest $manifestSave'; Components = '$dellComponents'; Fingerprint = 'Get-DATDellDUPFingerprint' }
        @{ OEM = 'Lenovo'; Save = 'Save-DATLenovoLatestManifest -Manifest $manifestSave'; Components = '$lnvComponents'; Fingerprint = 'Get-DATLenovoPackageFingerprint' }
    )) {
    $text = "$(@($moduleFunctions.GetEnumerator() | Where-Object { $_.Value.Contains($build.Save) -and $_.Value.Contains('Test-DATLatestCadenceElapsed -LastActivity') } | ForEach-Object { $_.Value })[0])"
    $iSelect = $text.IndexOf('$excludedDownloads = @(Get-DATExcludedDownload -OEM $OEM -Model $Model -Entry $entry -CurrentHash $customDriverHash -FileNames @($selected | ForEach-Object { $_.FileName }))')
    $iFilter = $text.IndexOf('$selected = @($selected | Where-Object { $excludedFiles -notcontains $_.FileName })')
    $iTotal = $text.IndexOf('$total = $selected.Count')
    $iDownload = $text.IndexOf('Invoke-DATConcurrentDriverDownload -Items')
    Assert-That ($iSelect -gt 0 -and $iFilter -gt $iSelect -and $iTotal -gt $iFilter -and $iDownload -gt $iTotal) "$($build.OEM): the downloads a rule is certain to match are taken out before the count and the download"
    $iFingerprint = $text.IndexOf("`$fingerprint = $($build.Fingerprint) -Identifiers `$identifiers")
    Assert-That ($iFingerprint -gt 0 -and $iFingerprint -lt $iSelect -and $text.Contains('$builtIdentifiers = @($extractedIdentifiers) + @($nonDriverIdentifiers) + @($excludedIdentifiers)')) "$($build.OEM): they still count in the fingerprint, so the model is not built again for them"
    $iHandOver = $text.IndexOf("-Components $($build.Components).ToArray() ``")
    Assert-That ($iHandOver -gt $iDownload -and $text.IndexOf('-ExcludedDownloads @($excludedDownloads | ForEach-Object { $_.Item })', $iHandOver) -lt ($iHandOver + 120)) "$($build.OEM): they are handed to the packaging step for the manifest"
    Assert-That ($text.Contains('Add-Member -NotePropertyName excludedDrivers -NotePropertyValue @($global:DATExcludedDriversResult) -Force')) "$($build.OEM): what was removed is kept with the manifest entry for the next build"
}

Write-Host 'A rule that matches nothing'
Set-Overrides @(@{ Name = 'AMD graphics'; OEM = @('Dell'); Models = @('*'); HardwareId = 'PCI\VEN_1002'; Reason = 'NoHardware' })
$nothing = Invoke-TestBuild
Assert-That ($nothing.Error -eq '' -and @($latestFiles | Where-Object { $nothing.Files -notcontains $_ }).Count -eq 0) 'removes nothing'
Assert-That (@($nothing.Log | Where-Object { $_ -like "1 *Exclude rule 'AMD graphics': no driver from the sources matches -- nothing removed*" }).Count -eq 1) 'and says so'
Assert-That (@($nothing.Manifest.excludedDrivers).Count -eq 0 -and $nothing.Manifest.customDriverHash -match '^[0-9a-f]{64}$') 'the manifest has an empty list and the hash of the rule'

Write-Host 'Rules in a driver pack (a folder per INF)'
Set-Overrides @($nvidiaRule)
$pack = Invoke-TestBuild -Pack
Assert-That ($pack.Error -eq '') 'the build runs'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/F1K2T/Display.Driver/*' }).Count -eq 0) 'class and provider: the folder of the matching INF is gone'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/F1K2T/HDAudio/*' }).Count -eq 3) 'the folder beside it, with a driver of another class, stays'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/9XW3M/*' -or $_ -like '*/audio/7HV5C/*' }).Count -eq 6) 'and so do the other drivers'
Assert-That (@($pack.Manifest.excludedDrivers)[0].component -eq 'Latitude5440/win11/x64/video/F1K2T/Display.Driver' -and @(@($pack.Manifest.excludedDrivers)[0].infs).Count -eq 1) 'excludedDrivers has the folder inside the pack'
Set-Overrides @(@{ Name = 'NVIDIA all'; OEM = @('Dell'); Models = @('*'); HardwareId = '*VEN_10DE*'; Reason = 'NoHardware' })
$packAll = Invoke-TestBuild -Pack
Assert-That ($packAll.Error -eq '' -and @($packAll.Files | Where-Object { $_ -like '*/video/F1K2T/*' }).Count -eq 0 -and $packAll.Files.Count -eq 7) 'a rule that matches both INF files removes both folders'
Assert-That ((@($packAll.Manifest.excludedDrivers | ForEach-Object { $_.component } | Sort-Object) -join ',') -eq 'Latitude5440/win11/x64/video/F1K2T/Display.Driver,Latitude5440/win11/x64/video/F1K2T/HDAudio') 'and lists them both'

Write-Host 'A rule and a custom driver folder for the same driver'
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.7324' -Provider 'NVIDIA'
$customEntry = @{ Name = 'NVIDIA-573.24'; OEM = @('Dell'); Models = @('Latitude 5440'); Reason = 'the version that works' }
Set-Overrides -Rules @($nvidiaRule) -Custom @($customEntry)
$together = Invoke-TestBuild
Assert-That ($together.Error -eq '') 'the build runs'
Assert-That (@($together.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'the source''s component is removed by the rule'
Assert-That (($together.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf') -and @($together.Files | Where-Object { $_ -like 'CustomDrivers/*' }).Count -eq 3) 'the folder is in the package, although its INF file matches the rule as well'
Assert-That (@($together.Manifest.drivers | Where-Object { $_.inf -eq 'nvdm.inf' }).Count -eq 1 -and @($together.Manifest.drivers | Where-Object { $_.inf -eq 'nvdm.inf' })[0].version -eq '32.0.15.7324') 'the driver list has the folder''s version only'
Assert-That ((@($together.Manifest.PSObject.Properties.Name) -join ',') -eq "$upstreamManifestFields,customDrivers,removedForCustom,customDriverHash,excludedDrivers") 'the manifest has the fields of both'
Assert-That (@($together.Manifest.excludedDrivers)[0].component -eq 'Video_NVIDIA_F1K2T' -and @($together.Manifest.customDrivers)[0].name -eq 'NVIDIA-573.24' -and @($together.Manifest.removedForCustom).Count -eq 0) 'the removal is the rule''s, the folder is the custom driver''s'
$hashTogether = Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'
Assert-That ($together.Manifest.customDriverHash -eq $hashTogether -and $hashTogether -ne $excluded.Manifest.customDriverHash) 'one hash for the two, and not the hash of the rule alone'
Set-Overrides -Rules @() -Custom @($customEntry)
Assert-That ((Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -ne $hashTogether) 'nor the hash of the folder alone'
$customEntry['ReplaceSources'] = $true
Set-Overrides -Rules @($nvidiaRule) -Custom @($customEntry)
$replace = Invoke-TestBuild
Assert-That ($replace.Error -eq '' -and @($replace.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and ($replace.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf')) 'with ReplaceSources on the folder too, the package is the same'
Assert-That (@($replace.Manifest.excludedDrivers).Count -eq 1 -and @($replace.Manifest.removedForCustom).Count -eq 0 -and @($replace.Log | Where-Object { $_ -like "*Custom driver 'NVIDIA-573.24': ReplaceSources is set, but no driver from the sources installs on the same hardware IDs*" }).Count -eq 1) 'the rule ran first, so the folder has nothing left to replace'
Set-Overrides @($nvidiaRule)
$oneRun = Invoke-TestBuild -CustomDriverPath (Join-Path $customRoot 'NVIDIA-573.24')
Assert-That ($oneRun.Error -eq '' -and ($oneRun.Files -contains 'CustomDrivers/Display.Driver/nvdm.inf') -and @($oneRun.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'drivers added for one run are never excluded either'

Write-Host 'A rule that is not valid stops the model'
Set-Overrides @(@{ Name = 'No reason'; OEM = @('Dell'); Models = @('*'); Class = 'Display' })
$invalid = Invoke-TestBuild
Assert-That ($invalid.Error -like "DriverOverrides.json is not valid*exclude rule 'No reason' has a Reason that is not NoHardware or Broken") 'the build stops with the problem'
Assert-That ($null -eq $invalid.Manifest -and @($invalid.Log | Where-Object { $_ -like '3 `[Error`] - DriverOverrides.json is not valid*' }).Count -eq 1 -and @($invalid.Log | Where-Object { $_ -like '*Extracting*' }).Count -eq 0) 'logged as an error before anything is extracted'
Assert-That ((& { try { $null = Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'; '' } catch { "$($_.Exception.Message)" } }) -like 'DriverOverrides.json is not valid*') 'and a Latest Drivers build stops on it before anything is downloaded'

Write-Host 'The hash follows the rules'
Set-Overrides @($nvidiaRule)
$h1 = Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'
$builtEntry = [pscustomobject]@{ fingerprint = 'abc'; customDriverHash = $h1 }
Assert-That ($h1 -eq $excluded.Manifest.customDriverHash -and -not (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'))) 'nothing changed: no new build'
Set-Overrides @(@{ Name = 'NVIDIA graphics'; OEM = @('Dell'); Models = @($fourModels + 'Latitude 5430'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken'; BrokenVersion = '32.0.15.9999'; Note = 'breaks docking' })
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'))) 'another reason, and another model added to the rule: no new build of this model'
Assert-That (Test-DATCustomDriverHashChanged -Entry ([pscustomobject]@{ fingerprint = 'abc' }) -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5430')) 'but a new build of the model that was added'
Set-Overrides @(@{ Name = 'NVIDIA graphics'; OEM = @('Dell'); Models = $fourModels; HardwareId = 'PCI\VEN_10DE'; Reason = 'NoHardware' })
Assert-That (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440')) 'the rule changed to match on something else: a new build'
Set-Overrides @(@{ Name = 'NVIDIA graphics'; OEM = @('Dell'); Models = @('Latitude 5550'); Class = 'Display'; Provider = 'NVIDIA'; Reason = 'NoHardware' })
Assert-That ((Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -eq '' -and (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash '')) 'the model taken out of the rule: a new build, with the driver back'
Remove-Item -LiteralPath $overridesFile -Force
Assert-That ((Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -eq '' -and (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash '')) 'the file removed: the same'
$back = Invoke-TestBuild
Assert-That ($back.Error -eq '' -and (@($back.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields -and ($back.Files -join '|') -eq ($off.Files -join '|')) 'and that build is the package from before the rule'

Write-Host 'The Latest Drivers builds read the rules with the custom drivers'
$hashFunction = $moduleFunctions['Get-DATModelCustomDriverHash']
Assert-That ($hashFunction.Contains('Get-DATModelExcludeRule -OEM $OEM -Model $Model') -and $hashFunction.Contains('Get-DATCustomDriverHash -Entries $entries -ExcludeRules $rules')) 'the hash they compare before the update cadence covers the rules'
foreach ($oem in 'Dell', 'Lenovo', 'HP') {
    $callers = @($moduleFunctions.GetEnumerator() | Where-Object { $_.Value.Contains("[$oem] Custom drivers or exclude rules for `$Model changed since the last build -- rebuilding") -and $_.Value.Contains('$customDriverHash = Get-DATModelCustomDriverHash -OEM $OEM -Model $Model') })
    Assert-That ($callers.Count -eq 1) "$oem`: the build takes that hash and says when it changed"
}

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
