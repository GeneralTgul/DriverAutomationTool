<#
    Tests for persistent custom drivers in the packaging step: Invoke-DATDriverFilePackaging runs
    on a made-up folder of extracted drivers, in the layout of a Latest Drivers build (one folder
    per Dell DUP, HP SoftPaq or Lenovo package) and of a driver pack, with and without
    Settings\DriverOverrides.json. Checked: what is left in the folder that becomes the package,
    DATDriverManifest.json and the log. The first test is the one that matters most: without the
    file, the folder and the manifest are what they were before the feature.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\CustomDriverPackaging.Tests.ps1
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
    'Get-DATDriverExcludeRule', 'Get-DATInfProvider', 'Test-DATDriverExcludeMatch', 'Get-DATModelExcludeRule', 'Invoke-DATDriverExclusion')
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

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-custompack-" + [guid]::NewGuid())
$global:TempDirectory = Join-Path $root 'Temp'
$global:SettingsDirectory = Join-Path $root 'Settings'
$global:DATDriverPackExplorerRun = $false
$global:ScriptRelease = 'test'
New-Item -Path $global:TempDirectory -ItemType Directory -Force | Out-Null
$overridesFile = Join-Path $global:SettingsDirectory 'DriverOverrides.json'
$customRoot = Join-Path $global:SettingsDirectory 'CustomDrivers'

# The staging folder of a Latest Drivers build: one folder per component (Dell DUP names here; an
# HP SoftPaq number or a Lenovo package name is the same layout)
function New-LatestStaging([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
    New-TestInf -Path (Join-Path $Path 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.9999' -Provider 'NVIDIA'
    New-TestInf -Path (Join-Path $Path 'Video_NVIDIA_F1K2T\HDAudio\nvhda.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE') -Version '1.4.5.3' -Class 'MEDIA' -Provider 'NVIDIA'
    New-TestInf -Path (Join-Path $Path 'Video_Intel_9XW3M\Graphics\igdlh.inf') -Ids @('PCI\VEN_8086&DEV_A7A0') -Version '32.0.101.1' -Provider 'Intel'
    New-TestInf -Path (Join-Path $Path 'Audio_Realtek_7HV5C\hdx.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10EC') -Version '6.0.9.1' -Class 'MEDIA' -Provider 'Realtek'
}
# An extracted driver pack: model\OS\arch\category\release\..., a folder per INF and no component list
function New-PackStaging([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
    New-TestInf -Path (Join-Path $Path 'Latitude5440\win11\x64\video\F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.9999' -Provider 'NVIDIA'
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
    param([string]$OEM = 'Dell', [string]$Model = 'Latitude 5440', [switch]$Pack, [string]$CustomDriverPath, [switch]$KeepStaging)
    $staging = Join-Path $root 'Staging'
    if (-not $KeepStaging) { if ($Pack) { New-PackStaging $staging } else { New-LatestStaging $staging } }
    $out = Join-Path $root 'Out'
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
    New-Item -Path $out -ItemType Directory -Force | Out-Null
    $script:Log.Clear(); $script:ScanOnly = @()
    $params = @{ FilePath = $staging; OEM = $OEM; Model = $Model; OS = 'Windows 11 24H2'; Destination = $out; Platform = 'Download Only'
        DownloadOnlyExtractDestination = $out; PackageVersion = '30122026' }
    if (-not $Pack) { $params['Components'] = $latestComponents }
    if ($CustomDriverPath) { $params['CustomDriverPath'] = $CustomDriverPath }
    $thrown = ''
    try { $null = Invoke-DATDriverFilePackaging @params } catch { $thrown = "$($_.Exception.Message)" }
    $extracted = Join-Path $out 'Extracted'
    $manifestPath = Join-Path $extracted 'DATDriverManifest.json'
    $manifest = if (Test-Path -LiteralPath $manifestPath) { Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json } else { $null }
    [pscustomobject]@{ Files = @(Get-RelativeFiles $extracted); Manifest = $manifest; Error = $thrown; Log = @($script:Log) }
}
function Set-Overrides([object[]]$Entries) {
    if (-not (Test-Path -LiteralPath $global:SettingsDirectory)) { New-Item -Path $global:SettingsDirectory -ItemType Directory -Force | Out-Null }
    Set-Content -LiteralPath $overridesFile -Value (@{ CustomDrivers = @($Entries) } | ConvertTo-Json -Depth 5) -Encoding UTF8
}
$upstreamManifestFields = 'schema,generated,toolVersion,oem,model,os,packageVersion,source,componentCount,driverInfCount,components,drivers'
$latestFiles = @('Audio_Realtek_7HV5C/hdx', 'Video_Intel_9XW3M/Graphics/igdlh', 'Video_NVIDIA_F1K2T/Display.Driver/nvdm', 'Video_NVIDIA_F1K2T/HDAudio/nvhda') |
    ForEach-Object { "$_.cat"; "$_.inf"; "$_.sys" }

Write-Host 'Off by default: no DriverOverrides.json'
$oneRun = Join-Path $root 'OneRun'
New-TestInf -Path (Join-Path $oneRun 'onerun.inf') -Ids @('USB\VID_1234&PID_0001') -Class 'USB'
$offLatest = Invoke-TestBuild
Assert-That ($offLatest.Error -eq '') 'a Latest Drivers build runs'
Assert-That ((@($offLatest.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields) 'the manifest has upstream''s fields and no others'
Assert-That ((($offLatest.Files | Where-Object { $_ -ne 'DATDriverManifest.json' }) -join '|') -eq (($latestFiles | Sort-Object) -join '|')) 'the package has the staged files and nothing else'
Assert-That ($offLatest.Manifest.driverInfCount -eq 4 -and $offLatest.Manifest.componentCount -eq 3) 'with every driver and component'
Assert-That (@($offLatest.Log | Where-Object { $_ -like '*custom driver*' }).Count -eq 0) 'the log says nothing about custom drivers'
Assert-That (-not (Test-Path -LiteralPath $overridesFile)) 'and no DriverOverrides.json is created'
$offPack = Invoke-TestBuild -Pack
Assert-That ($offPack.Error -eq '' -and (@($offPack.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields -and $offPack.Manifest.driverInfCount -eq 4) 'a driver pack build is the same: upstream''s fields, every driver'
$offOneRun = Invoke-TestBuild -CustomDriverPath $oneRun
Assert-That ($offOneRun.Error -eq '' -and ($offOneRun.Files -contains 'CustomDrivers/onerun.inf') -and (@($offOneRun.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields) 'Add Custom Drivers for one run works as before'
Assert-That (@($script:ScanOnly).Count -eq 1 -and $script:ScanOnly[0] -eq $oneRun) 'and only that folder is handed to the scan'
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
    . $compare 'Latest Drivers' @{}
    . $compare 'driver pack' @{ Pack = $true }
    . $compare 'Add Custom Drivers for one run' @{ CustomDriverPath = $oneRun }
    # The file is there but lists nothing for this model
    Set-Overrides @(@{ Name = 'Other'; OEM = @('HP'); Models = @('*') })
    . $compare 'a DriverOverrides.json without an entry for the model' @{}
    Remove-Item -LiteralPath $overridesFile -Force
}

Write-Host 'A folder added on every build, sources untouched'
New-TestInf -Path (Join-Path $customRoot 'Dock-Fix\dock.inf') -Ids @('USB\VID_0BDA&PID_8153') -Version '10.50.1' -Class 'Net' -Provider 'Realtek'
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell', 'HP'); Models = @('Latitude 5440', 'HP EliteBook 840 G8'); Reason = 'dock firmware 1.2 needs it' })
$added = Invoke-TestBuild
Assert-That ($added.Error -eq '') 'the build runs'
Assert-That (@('CustomDrivers/Dock-Fix/dock.inf', 'CustomDrivers/Dock-Fix/dock.sys', 'CustomDrivers/Dock-Fix/dock.cat' | Where-Object { $added.Files -notcontains $_ }).Count -eq 0) 'the folder is in the package under CustomDrivers\<name>'
Assert-That (@($latestFiles | Where-Object { $added.Files -notcontains $_ }).Count -eq 0) 'every source driver is still there'
Assert-That ((@($added.Manifest.PSObject.Properties.Name) -join ',') -eq "$upstreamManifestFields,customDrivers,removedForCustom,customDriverHash") 'the manifest gets three fields after upstream''s'
$entry = @($added.Manifest.customDrivers)[0]
Assert-That (@($added.Manifest.customDrivers).Count -eq 1 -and $entry.name -eq 'Dock-Fix' -and $entry.path -eq 'CustomDrivers/Dock-Fix' -and $entry.reason -eq 'dock firmware 1.2 needs it') 'customDrivers names the folder and the reason'
Assert-That ($entry.replaceSources -eq $false -and $entry.fileCount -eq 3 -and $entry.hardwareIdCount -eq 1 -and @($entry.infs)[0].inf -eq 'dock.inf' -and @($entry.infs)[0].version -eq '10.50.1') 'with its files, INF and version'
Assert-That (@($added.Manifest.removedForCustom).Count -eq 0) 'removedForCustom is empty'
Assert-That ($added.Manifest.driverInfCount -eq 5 -and @($added.Manifest.drivers | Where-Object { $_.inf -eq 'dock.inf' }).Count -eq 1) 'the driver list has the custom INF'
Assert-That ($added.Manifest.customDriverHash -match '^[0-9a-f]{64}$' -and $added.Manifest.customDriverHash -eq (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440')) 'customDriverHash is the hash the Latest Drivers manifest compares'
Assert-That (@($script:ScanOnly) -contains (Join-Path $customRoot 'Dock-Fix')) 'the folder is handed to the Defender scan, as files that are never deleted'
Assert-That (@($added.Log | Where-Object { $_ -like "1 *Injecting persistent custom driver 'Dock-Fix'*" }).Count -eq 1 -and @($added.Log | Where-Object { $_ -like "1 *Persistent custom driver 'Dock-Fix' injected: 3 files (1 .inf files)*" }).Count -eq 1) 'the log says what was added'
$again = Invoke-TestBuild
Assert-That ($again.Manifest.customDriverHash -eq $added.Manifest.customDriverHash -and ($again.Files -join '|') -eq ($added.Files -join '|')) 'the next build is the same'
$hp = Invoke-TestBuild -OEM 'HP' -Model 'HP EliteBook 840 G8'
Assert-That ($hp.Files -contains 'CustomDrivers/Dock-Fix/dock.inf') 'the same folder goes into the other OEM''s model'
$other = Invoke-TestBuild -Model 'Latitude 5430'
Assert-That ($other.Error -eq '' -and @($other.Files | Where-Object { $_ -like 'CustomDrivers/*' }).Count -eq 0 -and (@($other.Manifest.PSObject.Properties.Name) -join ',') -eq $upstreamManifestFields) 'a model that is not listed gets nothing, and upstream''s manifest'
$both = Invoke-TestBuild -CustomDriverPath $oneRun
Assert-That (($both.Files -contains 'CustomDrivers/onerun.inf') -and ($both.Files -contains 'CustomDrivers/Dock-Fix/dock.inf')) 'Add Custom Drivers for one run and the saved folder both go in'
$global:DATDriverPackExplorerRun = $true
$explorer = Invoke-TestBuild
$global:DATDriverPackExplorerRun = $false
Assert-That ($explorer.Error -eq '' -and @($explorer.Files | Where-Object { $_ -like 'CustomDrivers/*' }).Count -eq 0) 'a Driver Pack Explorer read shows the vendor''s drivers, without the custom ones'

Write-Host 'ReplaceSources in a Latest Drivers build (one folder per component)'
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.7324' -Provider 'NVIDIA'
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\HDAudio\nvhda.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE') -Version '1.4.2.6' -Class 'MEDIA' -Provider 'NVIDIA'
Set-Overrides @(@{ Name = 'NVIDIA-573.24'; OEM = @('Dell'); Models = @('Latitude 5440', 'Latitude 5550', 'Precision 3591', 'Precision 5690'); ReplaceSources = $true; NotifyOnNewer = $true; Reason = '32.0.15.9999 breaks docking' })
$replaced = Invoke-TestBuild
Assert-That ($replaced.Error -eq '') 'the build runs'
Assert-That (@($replaced.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0) 'the whole source component is gone: the graphics INF and the HDMI audio INF beside it'
Assert-That (@($replaced.Files | Where-Object { $_ -like 'Video_Intel_9XW3M/*' -or $_ -like 'Audio_Realtek_7HV5C/*' }).Count -eq 6) 'the other components are untouched'
Assert-That (($replaced.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf') -and ($replaced.Files -contains 'CustomDrivers/NVIDIA-573.24/HDAudio/nvhda.inf')) 'the custom folder is in the package'
Assert-That (@($replaced.Manifest.drivers | Where-Object { $_.inf -eq 'nvdm.inf' }).Count -eq 1 -and @($replaced.Manifest.drivers | Where-Object { $_.inf -eq 'nvdm.inf' })[0].version -eq '32.0.15.7324') 'the driver list has the custom version only'
$removed = @($replaced.Manifest.removedForCustom)
Assert-That ($removed.Count -eq 1 -and $removed[0].customDriver -eq 'NVIDIA-573.24' -and $removed[0].component -eq 'Video_NVIDIA_F1K2T') 'removedForCustom names the component and the custom driver'
Assert-That (@($removed[0].infs).Count -eq 2 -and @($removed[0].infs | Where-Object { $_.inf -eq 'nvdm.inf' })[0].version -eq '32.0.15.9999' -and $removed[0].matchedHardwareIds -eq 3 -and @($removed[0].uncoveredHardwareIds).Count -eq 0) 'with the INF files and versions that were removed'
Assert-That ($removed[0].PSObject.Properties.Name -notcontains 'fullPath') 'and no path of the build machine'
Assert-That (@($replaced.Manifest.customDrivers)[0].replaceSources -eq $true -and @($replaced.Manifest.customDrivers)[0].notifyOnNewer -eq $true) 'customDrivers carries the switches'
Assert-That (@($replaced.Log | Where-Object { $_ -like "1 *Custom driver 'NVIDIA-573.24' replaces the source component Video_NVIDIA_F1K2T (2 .inf file(s), 3 matching hardware ID(s)) -- removing it*" }).Count -eq 1) 'the log says what was removed'
$twoOfSix = Invoke-TestBuild -Model 'Latitude 5430'
Assert-That (@($twoOfSix.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 6 -and @($twoOfSix.Files | Where-Object { $_ -like 'CustomDrivers/*' }).Count -eq 0) 'a model outside the list keeps the source driver'
$kept = Invoke-TestBuild -CustomDriverPath (Join-Path $customRoot 'NVIDIA-573.24')
Assert-That ($kept.Error -eq '' -and ($kept.Files -contains 'CustomDrivers/Display.Driver/nvdm.inf') -and ($kept.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf')) 'drivers added for one run are never removed as a source'

Write-Host 'Partial overlap'
Remove-Item -LiteralPath (Join-Path $customRoot 'NVIDIA-573.24\HDAudio') -Recurse -Force
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6') -Version '32.0.15.7324' -Provider 'NVIDIA'
$partial = Invoke-TestBuild
Assert-That ($partial.Error -eq '') 'the build goes on: whoever chose the driver has judged that it fits the model'
Assert-That (@($partial.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and ($partial.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf')) 'the source component is removed and the custom folder added'
Assert-That (@($partial.Log | Where-Object { $_ -like "2 *Custom driver 'NVIDIA-573.24': the source component Video_NVIDIA_F1K2T also installs on 2 hardware ID(s)*left without a driver: HDAUDIO\FUNC_01&VEN_10DE, PCI\VEN_10DE&DEV_25B8*" }).Count -eq 1) 'the log warns with the number of hardware IDs left without a driver, and the IDs'
Assert-That (@($partial.Log | Where-Object { $_ -like '3 *' }).Count -eq 0) 'and there is no error'
Assert-That ((@(@($partial.Manifest.removedForCustom)[0].uncoveredHardwareIds) -join '|') -eq 'HDAUDIO\FUNC_01&VEN_10DE|PCI\VEN_10DE&DEV_25B8') 'the manifest lists the IDs left without a driver'
Assert-That (@($partial.Manifest.customDrivers)[0].PSObject.Properties.Name -notcontains 'allowPartialOverlap') 'and has no switch for it'
Set-Overrides @(@{ Name = 'NVIDIA-573.24'; OEM = @('Dell'); Models = @('Latitude 5440'); ReplaceSources = $true; AllowPartialOverlap = $false })
$oldField = Invoke-TestBuild
Assert-That ($oldField.Error -eq '' -and @($oldField.Files | Where-Object { $_ -like 'Video_NVIDIA_F1K2T/*' }).Count -eq 0 -and $oldField.Manifest.customDriverHash -eq $partial.Manifest.customDriverHash) 'AllowPartialOverlap in a file from an earlier draft is ignored: the same build, the same hash'
# A real overlap leaves thousands of IDs: the log line names five and counts the rest, the manifest has them all
$manyStaging = Join-Path $root 'Staging'
New-LatestStaging $manyStaging
$manyIds = @(0..11 | ForEach-Object { 'PCI\VEN_10DE&DEV_25B6&SUBSYS_{0:X4}1028' -f (0x0B00 + $_) })
New-TestInf -Path (Join-Path $manyStaging 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf') -Ids (@('PCI\VEN_10DE&DEV_25B6') + $manyIds) -Version '32.0.15.9999' -Provider 'NVIDIA'
$many = Invoke-TestBuild -KeepStaging
$manyLine = @($many.Log | Where-Object { $_ -like "2 *also installs on 13 hardware ID(s)*left without a driver: *" })
Assert-That ($many.Error -eq '' -and $manyLine.Count -eq 1) 'a partial overlap with many IDs warns once, with the number'
$manyListed = @([regex]::Matches(($manyLine -join ''), '(PCI|HDAUDIO)\\[^, ]+') | ForEach-Object { $_.Value })
Assert-That ($manyListed.Count -eq 5 -and ($manyLine -join '') -like '*(and 8 more; the full list is uncoveredHardwareIds in DATDriverManifest.json)') 'the log line names five of them and says how many more there are'
Assert-That (@(@($many.Manifest.removedForCustom)[0].uncoveredHardwareIds).Count -eq 13 -and @($manyListed | Where-Object { @(@($many.Manifest.removedForCustom)[0].uncoveredHardwareIds) -notcontains $_ }).Count -eq 0) 'and the manifest has all of them'
Assert-That (($partial.Log -join '') -notlike '*more; the full list*') 'five IDs or fewer are all named, with nothing added'
# A second custom folder that covers the rest: nothing is left without a driver
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-Rest\rest.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE', 'PCI\VEN_10DE&DEV_25B8') -Provider 'NVIDIA'
Set-Overrides @(@{ Name = 'NVIDIA-573.24'; OEM = @('Dell'); Models = @('*'); ReplaceSources = $true }, @{ Name = 'NVIDIA-Rest'; OEM = @('Dell'); Models = @('*') })
$covered = Invoke-TestBuild
Assert-That ($covered.Error -eq '' -and @(@($covered.Manifest.removedForCustom)[0].uncoveredHardwareIds).Count -eq 0) 'IDs that another custom folder of the model covers are not a partial overlap'
Remove-Item -LiteralPath (Join-Path $customRoot 'NVIDIA-Rest') -Recurse -Force
# No source driver for the IDs at all
New-TestInf -Path (Join-Path $customRoot 'Unrelated\u.inf') -Ids @('USB\VID_FFFF&PID_0001') -Class 'USB'
Set-Overrides @(@{ Name = 'Unrelated'; OEM = @('Dell'); Models = @('*'); ReplaceSources = $true })
$unrelated = Invoke-TestBuild
Assert-That ($unrelated.Error -eq '' -and @($latestFiles | Where-Object { $unrelated.Files -notcontains $_ }).Count -eq 0 -and @($unrelated.Manifest.removedForCustom).Count -eq 0) 'ReplaceSources with nothing to replace removes nothing'
Assert-That (@($unrelated.Log | Where-Object { $_ -like "1 *Custom driver 'Unrelated': ReplaceSources is set, but no driver from the sources installs on the same hardware IDs*" }).Count -eq 1) 'and says so'

Write-Host 'ReplaceSources in a driver pack (a folder per INF)'
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.7324' -Provider 'NVIDIA'
Set-Overrides @(@{ Name = 'NVIDIA-573.24'; OEM = @('Dell'); Models = @('Latitude 5440'); ReplaceSources = $true })
$pack = Invoke-TestBuild -Pack
Assert-That ($pack.Error -eq '') 'the build runs'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/F1K2T/Display.Driver/*' }).Count -eq 0) 'the folder of the matching INF is gone'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/F1K2T/HDAudio/*' }).Count -eq 3) 'the folder beside it, with another driver, stays'
Assert-That (@($pack.Files | Where-Object { $_ -like '*/video/9XW3M/*' -or $_ -like '*/audio/7HV5C/*' }).Count -eq 6) 'and so do the other drivers'
Assert-That (@($pack.Manifest.removedForCustom)[0].component -eq 'Latitude5440/win11/x64/video/F1K2T/Display.Driver' -and @(@($pack.Manifest.removedForCustom)[0].uncoveredHardwareIds).Count -eq 0) 'removedForCustom has the folder inside the pack'
Assert-That ($pack.Files -contains 'CustomDrivers/NVIDIA-573.24/Display.Driver/nvdm.inf' -and @($pack.Manifest.drivers | Where-Object { $_.inf -eq 'nvdm.inf' }).Count -eq 1) 'and the custom driver is the only one for the device'
New-TestInf -Path (Join-Path $customRoot 'NVIDIA-573.24\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6') -Version '32.0.15.7324' -Provider 'NVIDIA'
$packPartial = Invoke-TestBuild -Pack
Assert-That ($packPartial.Error -eq '' -and @($packPartial.Files | Where-Object { $_ -like '*/video/F1K2T/Display.Driver/*' }).Count -eq 0 -and (@(@($packPartial.Manifest.removedForCustom)[0].uncoveredHardwareIds) -join '|') -eq 'PCI\VEN_10DE&DEV_25B8') 'a partial overlap in a driver pack: built, with the ID left without a driver in the manifest'
Assert-That (@($packPartial.Log | Where-Object { $_ -like "2 *also installs on 1 hardware ID(s)*left without a driver: PCI\VEN_10DE&DEV_25B8*" }).Count -eq 1) 'and a warning in the log'

Write-Host 'A broken folder or file stops the model'
Set-Overrides @(@{ Name = 'Missing'; OEM = @('Dell'); Models = @('*') })
$missing = Invoke-TestBuild
Assert-That ($missing.Error -like "Custom driver 'Missing' for Dell Latitude 5440: the folder *Missing does not exist") 'a folder that does not exist'
Assert-That ($null -eq $missing.Manifest -and @($missing.Log | Where-Object { $_ -like '3 `[Error`] - Custom driver ''Missing''*' }).Count -eq 1 -and @($missing.Log | Where-Object { $_ -like '*Extracting*' }).Count -eq 0) 'is logged as an error before anything is extracted'
New-Item -Path (Join-Path $customRoot 'NoInf') -ItemType Directory -Force | Out-Null
Set-Content -LiteralPath (Join-Path $customRoot 'NoInf\setup.exe') -Value 'installer' -Encoding ASCII
Set-Overrides @(@{ Name = 'NoInf'; OEM = @('Dell'); Models = @('*') })
Assert-That ((Invoke-TestBuild).Error -like "Custom driver 'NoInf' for Dell Latitude 5440: the folder * has no .inf file*") 'a folder without an INF file, such as an installer that was not extracted'
New-Item -Path (Join-Path $customRoot 'NoIds') -ItemType Directory -Force | Out-Null
Set-Content -LiteralPath (Join-Path $customRoot 'NoIds\x86only.inf') -Value @('[Version]', 'Class=Display', '[Manufacturer]', 'Contoso=Models,NTx86', '[Models.NTx86]', 'Dev = Install, PCI\VEN_0001') -Encoding ASCII
Set-Overrides @(@{ Name = 'NoIds'; OEM = @('Dell'); Models = @('*') })
Assert-That ((Invoke-TestBuild).Error -like "Custom driver 'NoIds' for Dell Latitude 5440: the .inf files in * list no x64 hardware IDs") 'a folder whose INF files have no x64 hardware IDs'
Assert-That ((Invoke-TestBuild -OEM 'HP' -Model 'HP EliteBook 840 G8').Error -eq '') 'a model the broken entry does not apply to still builds'
Set-Content -LiteralPath $overridesFile -Value '{ "CustomDrivers": [ { "Name": ' -Encoding UTF8
Assert-That ((Invoke-TestBuild).Error -like 'DriverOverrides.json is not valid JSON*') 'a DriverOverrides.json that cannot be read stops the build rather than leaving the drivers out'
Remove-Item -LiteralPath (Join-Path $customRoot 'Dock-Fix\dock.cat') -Force
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell'); Models = @('*') })
$noCat = Invoke-TestBuild
Assert-That ($noCat.Error -eq '' -and @($noCat.Log | Where-Object { $_ -like "2 *Custom driver 'Dock-Fix': no catalog (.cat) file*" }).Count -eq 1) 'a folder without a catalog file is added with a warning'

Write-Host 'The hash follows the entries and the folders'
New-TestInf -Path (Join-Path $customRoot 'Dock-Fix\dock.inf') -Ids @('USB\VID_0BDA&PID_8153') -Version '10.50.1' -Class 'Net' -Provider 'Realtek'
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell'); Models = @('Latitude 5440') })
$h1 = Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'
$builtEntry = [pscustomobject]@{ fingerprint = 'abc'; customDriverHash = $h1 }
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'))) 'nothing changed: no new build'
New-TestInf -Path (Join-Path $customRoot 'Dock-Fix\dock.inf') -Ids @('USB\VID_0BDA&PID_8153') -Version '10.60.2' -Class 'Net' -Provider 'Realtek'
Assert-That (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440')) 'the files in the folder replaced by a new version: a new build'
New-TestInf -Path (Join-Path $customRoot 'Dock-Fix\dock.inf') -Ids @('USB\VID_0BDA&PID_8153') -Version '10.50.1' -Class 'Net' -Provider 'Realtek'
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell'); Models = @('Latitude 5440', 'Latitude 5550'); Reason = 'now for the 5550 too' })
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440'))) 'another model added to the entry: no new build of this model'
Assert-That (Test-DATCustomDriverHashChanged -Entry ([pscustomobject]@{ fingerprint = 'abc' }) -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5550')) 'but a new build of the model that was added'
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell'); Models = @('Latitude 5440'); ReplaceSources = $true })
Assert-That (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash (Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440')) 'the entry changed to ReplaceSources: a new build'
Set-Overrides @(@{ Name = 'Dock-Fix'; OEM = @('Dell'); Models = @('Latitude 5550') })
Assert-That ((Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -eq '' -and (Test-DATCustomDriverHashChanged -Entry $builtEntry -CurrentHash '')) 'the model taken out of the entry: a new build, back to the source driver'
Remove-Item -LiteralPath $overridesFile -Force
Assert-That ((Get-DATModelCustomDriverHash -OEM 'Dell' -Model 'Latitude 5440') -eq '' -and -not (Test-DATCustomDriverHashChanged -Entry ([pscustomobject]@{ fingerprint = 'abc' }) -CurrentHash '')) 'no file and a manifest entry from before the feature: unchanged'

Write-Host 'The Latest Drivers builds compare and save the hash'
foreach ($build in @(
        @{ OEM = 'Dell'; Entry = '$entryEarly'; Unchanged = '$listUnchanged'; Save = 'Save-DATDellLatestManifest -Manifest $manifestSave'; Key = '$manifestSave[$manifestKey]'; OemArg = '$OEM' }
        @{ OEM = 'Lenovo'; Entry = '$entry'; Unchanged = '$listUnchanged'; Save = 'Save-DATLenovoLatestManifest -Manifest $manifestSave'; Key = '$manifestSave[$manifestKey]'; OemArg = '$OEM' }
        @{ OEM = 'HP'; Entry = '$spCadenceEntry'; Unchanged = '$spListUnchanged'; Save = 'Save-DATHPSoftPaqManifest -Manifest $spManifestSave'; Key = '$spManifestSave[$spManifestKey]'; OemArg = '$OEM' }
    )) {
    $text = @($moduleFunctions.GetEnumerator() | Where-Object { $_.Value.Contains($build.Save) -and $_.Value.Contains('Test-DATLatestCadenceElapsed -LastActivity') } | ForEach-Object { $_.Value })
    Assert-That ($text.Count -eq 1) "$($build.OEM): the build function is found"
    $text = "$($text[0])"
    $iHash = $text.IndexOf("`$customDriverHash = Get-DATModelCustomDriverHash -OEM $($build.OemArg) -Model `$Model")
    $iChanged = $text.IndexOf("`$customDriversChanged = Test-DATCustomDriverHashChanged -Entry $($build.Entry) -CurrentHash `$customDriverHash")
    $iGate = $text.IndexOf("-and -not `$customDriversChanged -and`n")
    $iCadence = $text.IndexOf('Test-DATLatestCadenceElapsed -LastActivity')
    Assert-That ($iHash -gt 0 -and $iChanged -gt $iHash -and $iGate -gt $iChanged -and $iCadence -gt $iGate -and ($iCadence - $iGate) -lt 200) "$($build.OEM): the update cadence does not skip a model whose custom drivers changed"
    $iUnchanged = $text.IndexOf("if (`$customDriversChanged) { $($build.Unchanged) = `$false }")
    $iFingerprint = $text.IndexOf("$($build.Unchanged) = (`$null -ne ")
    Assert-That ($iFingerprint -gt $iGate -and $iUnchanged -gt $iFingerprint -and ($iUnchanged - $iFingerprint) -lt 300) "$($build.OEM): an unchanged driver set with changed custom drivers is built again"
    $iSaveHash = $text.IndexOf("if (`$customDriverHash) { $($build.Key) | Add-Member -NotePropertyName customDriverHash -NotePropertyValue `$customDriverHash -Force }")
    $iSave = $text.IndexOf("[void]($($build.Save))", [Math]::Max(0, $iSaveHash))
    Assert-That ($iSaveHash -gt $iUnchanged -and $iSave -gt $iSaveHash -and ($iSave - $iSaveHash) -lt 250) "$($build.OEM): the hash is saved with the manifest entry, and only when there is one"
}

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
