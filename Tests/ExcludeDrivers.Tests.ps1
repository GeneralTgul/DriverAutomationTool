<#
    Tests for the functions behind Exclude Drivers (the ExcludeDrivers list of
    Settings\DriverOverrides.json): reading and validating the rules, choosing the rules of an OEM
    and model, the provider of an INF file, what a rule matches, the rules in the hash that
    decides whether a Latest Drivers package is built again, and the downloads a Latest Drivers
    build can leave out before it fetches them.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\ExcludeDrivers.Tests.ps1
    Nothing is downloaded and no real driver is used: the INF files are a few made-up lines.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$wanted = @('Get-DATDriverOverrides', 'Select-DATCustomDriverEntry', 'Get-DATInfHardwareId', 'Get-DATFolderInfHardwareId', 'Get-DATCustomDriverHash',
    'Test-DATCustomDriverHashChanged', 'Get-DATDriverExcludeRule', 'Get-DATInfProvider', 'Test-DATDriverExcludeMatch',
    'Get-DATLatestStagingName', 'Select-DATExcludedDownload')
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($wanted -contains $f.Name) { . ([scriptblock]::Create($f.Extent.Text)) }
}

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function Get-Thrown([scriptblock]$Action) { try { $null = & $Action; '' } catch { "$($_.Exception.Message)" } }
# A made-up INF file: a [Version] with the provider as a %string%, one manufacturer with x64 models
function New-TestInf {
    param([string]$Path, [string[]]$Ids, [string]$Version = '1.0.0.1', [string]$Class = 'Display', [string]$Provider = 'Contoso')
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    $lines = @('[Version]', 'Signature="$Windows NT$"', "Class=$Class", 'Provider=%Prov%', "DriverVer=01/02/2026,$Version", '',
        '[Manufacturer]', '%Prov%=Models,NTamd64.10.0...16299', '', '[Models.NTamd64.10.0...16299]')
    $n = 0
    foreach ($id in $Ids) { $n++; $lines += "%Dev% = Install$n, $id" }
    $lines += @('', '[Strings]', "Prov=`"$Provider`"", 'Dev="Test device"')
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
}
# A source INF as Invoke-DATDriverExclusion hands it to the match: Get-DATFolderInfHardwareId and the provider
function Get-TestInf([string]$Path) {
    $inf = @(Get-DATFolderInfHardwareId -Folder (Split-Path $Path -Parent) | Where-Object { $_.Path -eq $Path })[0]
    $inf | Add-Member -NotePropertyName Provider -NotePropertyValue (Get-DATInfProvider -Path $Path) -PassThru
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-exclude-" + [guid]::NewGuid())
New-Item -Path $root -ItemType Directory -Force | Out-Null

Write-Host 'Reading the ExcludeDrivers list of DriverOverrides.json'
$file = Join-Path $root 'DriverOverrides.json'
Assert-That (@(Get-DATDriverExcludeRule -Path $file).Count -eq 0) 'a missing file gives no rules'
Set-Content -LiteralPath $file -Value '' -Encoding UTF8
Assert-That (@(Get-DATDriverExcludeRule -Path $file).Count -eq 0) 'an empty file gives no rules'
Set-Content -LiteralPath $file -Value '{ "CustomDrivers": [ { "Name": "Dock-Fix", "OEM": "*", "Models": "*" } ] }' -Encoding UTF8
Assert-That (@(Get-DATDriverExcludeRule -Path $file).Count -eq 0) 'a file with custom drivers only gives no rules'
Set-Content -LiteralPath $file -Encoding UTF8 -Value @'
{ "CustomDrivers": [ { "Name": "Dock-Fix", "OEM": "*", "Models": "*" } ],
  "ExcludeDrivers": [
    { "Name": "NVIDIA graphics", "OEM": ["Dell", "HP"], "Models": ["Latitude 5440", "Latitude 5550", "Precision 3591", "Precision 5690"],
      "Class": "Display", "Provider": "NVIDIA*", "Reason": "NoHardware", "Note": "these models have no NVIDIA card", "Colour": "not a field" },
    { "Name": "Fingerprint reader", "OEM": "*", "Models": "*", "HardwareId": "USB\\VID_0A5C", "Reason": "broken", "BrokenVersion": "6.1.26.47" },
    { "Name": "Dock audio", "OEM": ["Dell"], "Models": ["Latitude 5440"], "NamePattern": "*dockaudio*", "Reason": "Broken" }
] }
'@
$rules = @(Get-DATDriverExcludeRule -Path $file)
Assert-That ($rules.Count -eq 3) 'three rules are read'
Assert-That ($rules[0].Name -eq 'NVIDIA graphics' -and $rules[0].Class -eq 'Display' -and $rules[0].Provider -eq 'NVIDIA*' -and $rules[0].HardwareId -eq '' -and $rules[0].NamePattern -eq '') 'a rule on class and provider'
Assert-That (($rules[0].OEM -join ',') -eq 'Dell,HP' -and $rules[0].Models.Count -eq 4 -and $rules[0].Reason -eq 'NoHardware' -and $rules[0].Note -eq 'these models have no NVIDIA card') 'with its OEMs, models, reason and note'
Assert-That ($rules[0].PSObject.Properties.Name -notcontains 'Colour') 'a field the tool does not know is ignored'
Assert-That ($rules[1].HardwareId -eq 'USB\VID_0A5C' -and ($rules[1].OEM -join ',') -eq '*' -and ($rules[1].Models -join ',') -eq '*') 'a rule on a hardware ID, with * given as plain text'
Assert-That ($rules[1].Reason -eq 'Broken' -and $rules[1].BrokenVersion -eq '6.1.26.47') 'the reason is read without regard to case, with the version that was broken'
Assert-That ($rules[2].NamePattern -eq '*dockaudio*' -and $rules[2].Reason -eq 'Broken' -and $rules[2].BrokenVersion -eq '') 'a rule on a name pattern; BrokenVersion may be left out'
Assert-That (@($rules | ForEach-Object { $_.PSObject.Properties.Name } | Where-Object { $_ -like '*Version' -and $_ -ne 'BrokenVersion' }).Count -eq 0) 'a rule has no version to match on'
$custom = @(Get-DATDriverOverrides -Path $file)
Assert-That ($custom.Count -eq 1 -and $custom[0].Name -eq 'Dock-Fix') 'the custom drivers in the same file are read as before'

Write-Host 'A rule that is not valid'
Set-Content -LiteralPath $file -Value '{ "ExcludeDrivers": [ { "Name": ' -Encoding UTF8
Assert-That ((Get-Thrown { Get-DATDriverExcludeRule -Path $file }) -like 'DriverOverrides.json is not valid JSON*') 'a file that cannot be parsed throws'
Set-Content -LiteralPath $file -Encoding UTF8 -Value @'
{ "ExcludeDrivers": [
    { "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "NoHardware" },
    { "Name": "Twice", "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "NoHardware" },
    { "Name": "twice", "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "NoHardware" },
    { "Name": "NoOem", "Models": ["*"], "Class": "Display", "Reason": "NoHardware" },
    { "Name": "NoModels", "OEM": ["Dell"], "Models": [], "Class": "Display", "Reason": "NoHardware" },
    { "Name": "NoMatch", "OEM": ["Dell"], "Models": ["*"], "Reason": "NoHardware" },
    { "Name": "Everything", "OEM": ["Dell"], "Models": ["*"], "NamePattern": "*", "Reason": "NoHardware" },
    { "Name": "TwoClasses", "OEM": ["Dell"], "Models": ["*"], "Class": ["Display", "MEDIA"], "Reason": "NoHardware" },
    { "Name": "NoReason", "OEM": ["Dell"], "Models": ["*"], "Class": "Display" },
    { "Name": "OtherReason", "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "do not like it" },
    { "Name": "VersionNoHardware", "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "NoHardware", "BrokenVersion": "1.2.3.4" },
    { "Name": "VersionNotOne", "OEM": ["Dell"], "Models": ["*"], "Class": "Display", "Reason": "Broken", "BrokenVersion": "A07" }
] }
'@
$message = Get-Thrown { Get-DATDriverExcludeRule -Path $file }
Assert-That ($message -like 'DriverOverrides.json is not valid*') 'the file is refused'
Assert-That ($message -like '*exclude rule #1 has no Name*') 'a rule without a name'
Assert-That ($message -like "*exclude rule 'twice' is listed more than once*") 'a name used twice, without regard to case'
Assert-That ($message -like "*exclude rule 'NoOem' has no OEM*" -and $message -like "*exclude rule 'NoModels' has no Models*") 'a rule without an OEM or without models'
Assert-That ($message -like "*exclude rule 'NoMatch' has nothing to match on*") 'a rule with nothing to match on'
Assert-That ($message -like "*exclude rule 'Everything' has a NamePattern that matches everything*") 'a pattern of wildcards only, which would empty the package'
Assert-That ($message -like "*exclude rule 'TwoClasses' has a Class that is not one text value*") 'a list where one value is expected'
Assert-That ($message -like "*exclude rule 'NoReason' has a Reason that is not NoHardware or Broken*" -and $message -like "*exclude rule 'OtherReason' has a Reason that is not NoHardware or Broken*") 'a missing reason and a reason the tool does not know'
Assert-That ($message -like "*exclude rule 'VersionNoHardware' has a BrokenVersion, which only goes with the Reason Broken*") 'a broken version on a rule for hardware that is not there'
Assert-That ($message -like "*exclude rule 'VersionNotOne' has a BrokenVersion that is not a driver version*") 'a broken version that is not a version'
Assert-That (@($message -split '; ').Count -eq 11) 'every problem is listed in the one error, once'
Assert-That ((Get-Thrown { Get-DATDriverOverrides -Path $file }) -eq '') 'the custom drivers of such a file are still read; the build stops on the rules'

Write-Host 'The rules of an OEM and model'
Set-Content -LiteralPath $file -Encoding UTF8 -Value @'
{ "ExcludeDrivers": [
    { "Name": "NVIDIA graphics", "OEM": ["Dell"], "Models": ["Latitude 5440", "Latitude 5550", "Precision 3591", "Precision 5690"], "Class": "Display", "Provider": "NVIDIA", "Reason": "Broken" },
    { "Name": "Fingerprint reader", "OEM": ["Dell", "HP"], "Models": ["*"], "HardwareId": "USB\\VID_0A5C", "Reason": "NoHardware" },
    { "Name": "Everywhere", "OEM": ["*"], "Models": ["*"], "NamePattern": "*telemetry*", "Reason": "NoHardware" }
] }
'@
$rules = @(Get-DATDriverExcludeRule -Path $file)
$six = @('Latitude 5440', 'Latitude 5550', 'Precision 3591', 'Precision 5690', 'Latitude 5430', 'OptiPlex 7020')
$withRule = @($six | Where-Object { @(Select-DATCustomDriverEntry -Entries $rules -OEM 'Dell' -Model $_ | Where-Object { $_.Name -eq 'NVIDIA graphics' }).Count -eq 1 })
Assert-That (($withRule -join ',') -eq 'Latitude 5440,Latitude 5550,Precision 3591,Precision 5690') 'a rule for four of six models applies to those four'
Assert-That ((@(Select-DATCustomDriverEntry -Entries $rules -OEM 'Dell' -Model 'Latitude 5430' | ForEach-Object { $_.Name }) -join ',') -eq 'Fingerprint reader,Everywhere') 'the two other models get the rules for all models only'
Assert-That ((@(Select-DATCustomDriverEntry -Entries $rules -OEM 'HP' -Model 'Latitude 5440' | ForEach-Object { $_.Name }) -join ',') -eq 'Fingerprint reader,Everywhere') 'a model name under another OEM does not get the Dell rule'
Assert-That ((@(Select-DATCustomDriverEntry -Entries $rules -OEM 'Lenovo' -Model 'ThinkPad T14' | ForEach-Object { $_.Name }) -join ',') -eq 'Everywhere') 'OEM * applies to every OEM'

Write-Host 'The provider of an INF file'
$infDir = Join-Path $root 'inf'
New-TestInf -Path (Join-Path $infDir 'nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6') -Provider 'NVIDIA'
Assert-That ((Get-DATInfProvider -Path (Join-Path $infDir 'nvdm.inf')) -eq 'NVIDIA') 'a %string% is expanded from [Strings]'
Set-Content -LiteralPath (Join-Path $infDir 'plain.inf') -Value @('; header', '[Version] ; the version', 'Class = Net', 'Provider = Realtek ; who made it', '[Strings]', 'Provider="not this one"') -Encoding ASCII
Assert-That ((Get-DATInfProvider -Path (Join-Path $infDir 'plain.inf')) -eq 'Realtek') 'a plain value is read up to a comment'
Set-Content -LiteralPath (Join-Path $infDir 'quoted.inf') -Value @('[version]', 'PROVIDER="Intel Corporation" ; quoted', '[Manufacturer]', 'Provider=Models') -Encoding ASCII
Assert-That ((Get-DATInfProvider -Path (Join-Path $infDir 'quoted.inf')) -eq 'Intel Corporation') 'a quoted value, a section and a key in another case'
Set-Content -LiteralPath (Join-Path $infDir 'utf16.inf') -Value @('[Version]', 'Provider=%Mfg%', '[Strings]', 'Mfg = "NVIDIA Corporation"') -Encoding Unicode
Assert-That ((Get-DATInfProvider -Path (Join-Path $infDir 'utf16.inf')) -eq 'NVIDIA Corporation') 'a UTF-16 file, as most real INF files are'
Set-Content -LiteralPath (Join-Path $infDir 'none.inf') -Value @('[Version]', 'Class=Net') -Encoding ASCII
Assert-That ((Get-DATInfProvider -Path (Join-Path $infDir 'none.inf')) -eq '' -and (Get-DATInfProvider -Path (Join-Path $infDir 'missing.inf')) -eq '') 'no provider and no file give an empty value'

Write-Host 'What a rule matches'
$src = Join-Path $root 'src'
New-TestInf -Path (Join-Path $src 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '32.0.15.9999' -Provider 'NVIDIA'
New-TestInf -Path (Join-Path $src 'Video_NVIDIA_F1K2T\HDAudio\nvhda.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10DE') -Version '1.4.5.3' -Class 'MEDIA' -Provider 'NVIDIA'
New-TestInf -Path (Join-Path $src 'Video_Intel_9XW3M\Graphics\igdlh.inf') -Ids @('PCI\VEN_8086&DEV_A7A0') -Version '32.0.101.1' -Provider 'Intel Corporation'
New-TestInf -Path (Join-Path $src 'Audio_Realtek_7HV5C\hdx.inf') -Ids @('HDAUDIO\FUNC_01&VEN_10EC') -Version '6.0.9.1' -Class 'MEDIA' -Provider 'Realtek'
$nv = Get-TestInf (Join-Path $src 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf')
$nvAudio = Get-TestInf (Join-Path $src 'Video_NVIDIA_F1K2T\HDAudio\nvhda.inf')
$intel = Get-TestInf (Join-Path $src 'Video_Intel_9XW3M\Graphics\igdlh.inf')
$realtek = Get-TestInf (Join-Path $src 'Audio_Realtek_7HV5C\hdx.inf')
$all = @($nv, $nvAudio, $intel, $realtek)
$paths = @{ 'nvdm.inf' = 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf'; 'nvhda.inf' = 'Video_NVIDIA_F1K2T\HDAudio\nvhda.inf'; 'igdlh.inf' = 'Video_Intel_9XW3M\Graphics\igdlh.inf'; 'hdx.inf' = 'Audio_Realtek_7HV5C\hdx.inf' }
function Get-Hits($Rule) { (@($all | Where-Object { Test-DATDriverExcludeMatch -Rule ([pscustomobject]$Rule) -Inf $_ -RelativePath $paths[$_.Inf] } | ForEach-Object { $_.Inf }) -join ',') }
Assert-That ((Get-Hits @{ Class = 'Display'; Provider = 'NVIDIA' }) -eq 'nvdm.inf') 'class and provider: the NVIDIA display driver, not Intel''s display driver and not NVIDIA''s audio driver'
Assert-That ((Get-Hits @{ Class = 'display'; Provider = 'nvidia' }) -eq 'nvdm.inf') 'without regard to case'
Assert-That ((Get-Hits @{ Provider = 'NVIDIA' }) -eq 'nvdm.inf,nvhda.inf') 'provider alone: every driver from that provider'
Assert-That ((Get-Hits @{ Class = 'MEDIA' }) -eq 'nvhda.inf,hdx.inf') 'class alone: every driver of that class'
Assert-That ((Get-Hits @{ Provider = 'Intel' }) -eq '' -and (Get-Hits @{ Provider = 'Intel*' }) -eq 'igdlh.inf') 'a provider is matched whole, or with a wildcard'
Assert-That ((Get-Hits @{ HardwareId = 'PCI\VEN_10DE' }) -eq 'nvdm.inf') 'a hardware ID matches from the start: the vendor part of the ID'
Assert-That ((Get-Hits @{ HardwareId = 'pci\ven_10de&dev_25b8' }) -eq 'nvdm.inf') 'a longer start, in another case, matches one device of several'
Assert-That ((Get-Hits @{ HardwareId = 'VEN_10DE' }) -eq '') 'a vendor in the middle of the ID does not match without a wildcard'
Assert-That ((Get-Hits @{ HardwareId = '*VEN_10DE*' }) -eq 'nvdm.inf,nvhda.inf') 'with a wildcard it matches anywhere: the display and the audio driver of the vendor'
Assert-That ((Get-Hits @{ HardwareId = 'PCI\VEN_1002' }) -eq '') 'another vendor matches nothing'
Assert-That ((Get-Hits @{ NamePattern = 'nvdm.inf' }) -eq 'nvdm.inf' -and (Get-Hits @{ NamePattern = 'nv*.inf' }) -eq 'nvdm.inf,nvhda.inf') 'a name pattern against the INF file name'
Assert-That ((Get-Hits @{ NamePattern = 'Video_NVIDIA_*' }) -eq 'nvdm.inf,nvhda.inf' -and (Get-Hits @{ NamePattern = '*/HDAudio/*' }) -eq 'nvhda.inf' -and (Get-Hits @{ NamePattern = '*\HDAudio\*' }) -eq 'nvhda.inf') 'and against the path inside the driver folder, with either slash'
Assert-That ((Get-Hits @{ NamePattern = 'NVIDIA' }) -eq '') 'a pattern without a wildcard is the whole name'
Assert-That ((Get-Hits @{ Class = 'MEDIA'; HardwareId = '*VEN_10DE*' }) -eq 'nvhda.inf' -and (Get-Hits @{ Class = 'Display'; Provider = 'NVIDIA'; HardwareId = 'PCI\VEN_8086' }) -eq '') 'every field of a rule must match the same INF file'
Assert-That ((Get-Hits @{ }) -eq '' -and (Get-Hits @{ Reason = 'Broken'; BrokenVersion = '32.0.15.9999' }) -eq '') 'a rule with nothing to match on matches nothing'
New-TestInf -Path (Join-Path $src 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf') -Ids @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -Version '33.0.1.1' -Provider 'NVIDIA'
$nvNew = Get-TestInf (Join-Path $src 'Video_NVIDIA_F1K2T\Display.Driver\nvdm.inf')
$brokenRule = [pscustomobject]@{ Class = 'Display'; Provider = 'NVIDIA'; Reason = 'Broken'; BrokenVersion = '32.0.15.9999' }
Assert-That ($nvNew.Version -eq '33.0.1.1' -and (Test-DATDriverExcludeMatch -Rule $brokenRule -Inf $nvNew) -and (Test-DATDriverExcludeMatch -Rule $brokenRule -Inf $nv)) 'a newer version than the broken one is matched just the same: the version is never compared'

Write-Host 'The rules in the hash'
$ruleA = [pscustomobject]@{ Name = 'NVIDIA graphics'; Class = 'Display'; Provider = 'NVIDIA'; HardwareId = ''; NamePattern = ''; Reason = 'NoHardware'; BrokenVersion = '' }
$ruleB = [pscustomobject]@{ Name = 'Fingerprint reader'; Class = ''; Provider = ''; HardwareId = 'USB\VID_0A5C'; NamePattern = ''; Reason = 'Broken'; BrokenVersion = '6.1.26.47' }
$hashA = Get-DATCustomDriverHash -ExcludeRules @($ruleA)
Assert-That ((Get-DATCustomDriverHash -Entries @() -ExcludeRules @()) -eq '' -and (Get-DATCustomDriverHash -ExcludeRules $null) -eq '') 'no custom drivers and no rules: no hash'
Assert-That ($hashA -match '^[0-9a-f]{64}$') 'rules alone give a SHA256 hash'
Assert-That ((Get-DATCustomDriverHash -ExcludeRules @($ruleA)) -eq $hashA) 'the same rule gives the same hash'
$renamed = [pscustomobject]@{ Name = 'No NVIDIA'; Class = 'DISPLAY'; Provider = 'nvidia'; HardwareId = ''; NamePattern = ''; Reason = 'Broken'; BrokenVersion = '32.0.15.9999' }
Assert-That ((Get-DATCustomDriverHash -ExcludeRules @($renamed)) -eq $hashA) 'the name, the reason, the broken version and the case do not change it: the package is the same'
foreach ($change in @(@{ Class = 'MEDIA' }, @{ Provider = 'NVIDIA*' }, @{ HardwareId = 'PCI\VEN_10DE' }, @{ NamePattern = 'nv*.inf' })) {
    $changed = $ruleA.PSObject.Copy()
    foreach ($key in $change.Keys) { $changed.$key = $change[$key] }
    Assert-That ((Get-DATCustomDriverHash -ExcludeRules @($changed)) -ne $hashA) "a changed $(@($change.Keys)[0]) changes it"
}
$hashAB = Get-DATCustomDriverHash -ExcludeRules @($ruleA, $ruleB)
Assert-That ($hashAB -ne $hashA -and $hashAB -eq (Get-DATCustomDriverHash -ExcludeRules @($ruleB, $ruleA))) 'a rule added changes it, whatever the order of the rules'
$folder = Join-Path $root 'custom\Dock-Fix'
New-TestInf -Path (Join-Path $folder 'dock.inf') -Ids @('USB\VID_0BDA&PID_8153') -Class 'Net' -Provider 'Realtek'
$entry = [pscustomobject]@{ Name = 'Dock-Fix'; Path = $folder; ReplaceSources = $false }
$hashEntry = Get-DATCustomDriverHash -Entries @($entry)
Assert-That ((Get-DATCustomDriverHash -Entries @($entry) -ExcludeRules @()) -eq $hashEntry) 'custom drivers without rules hash as they did before the rules'
$hashBoth = Get-DATCustomDriverHash -Entries @($entry) -ExcludeRules @($ruleA)
Assert-That ($hashBoth -match '^[0-9a-f]{64}$' -and $hashBoth -ne $hashEntry -and $hashBoth -ne $hashA) 'custom drivers and rules together are one hash, unlike either alone'
$built = [pscustomobject]@{ fingerprint = 'abc'; customDriverHash = $hashA }
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $built -CurrentHash $hashA)) 'the rules as at the last build: no new build'
Assert-That ((Test-DATCustomDriverHashChanged -Entry $built -CurrentHash $hashAB) -and (Test-DATCustomDriverHashChanged -Entry $built -CurrentHash '')) 'a rule added, or the last rule removed: a new build'
Assert-That (Test-DATCustomDriverHashChanged -Entry ([pscustomobject]@{ fingerprint = 'abc' }) -CurrentHash $hashA) 'a first rule for a model built before: a new build'

Write-Host 'The downloads left out before they are fetched'
$nvidiaFile = 'NVIDIA-RTX-Graphics-Driver_F1K2T_WIN64_32.0.15.9999_A05.EXE'
$nvidiaNewFile = 'NVIDIA-RTX-Graphics-Driver_G7H8J_WIN64_33.0.1.1_A06.EXE'
$intelFile = 'Intel-Graphics-Driver_9XW3M_WIN64_32.0.101.1_A01.EXE'
$files = @($nvidiaFile, $intelFile)
$nameRule = [pscustomobject]@{ Name = 'NVIDIA by name'; Class = ''; Provider = ''; HardwareId = ''; NamePattern = 'NVIDIA-*'; Reason = 'Broken'; BrokenVersion = '32.0.15.9999' }
$skips = @(Select-DATExcludedDownload -Rules @($nameRule) -FileNames $files)
Assert-That ($skips.Count -eq 1 -and $skips[0].FileName -eq $nvidiaFile) 'a rule on the name alone, ending in *, that matches the staging folder: that download is left out, the other is not'
$item = $skips[0].Item
Assert-That ($item['rule'] -eq 'NVIDIA by name' -and $item['reason'] -eq 'Broken' -and $item['brokenVersion'] -eq '32.0.15.9999' -and $item['component'] -eq (Get-DATLatestStagingName -FileName $nvidiaFile)) 'its entry for the manifest names the rule and the staging folder'
Assert-That ($item['downloaded'] -eq $false -and @($item['infs']).Count -eq 0 -and $item['newerVersion'] -eq '') 'and says that it was not downloaded: no INF files are known'
Assert-That ((@($item.Keys) -join ',') -eq 'rule,reason,brokenVersion,component,infs,newerVersion,downloaded') 'with the fields of a component removed after extraction'
foreach ($uncertain in @(
        @{ What = 'a name pattern that does not end in *'; Rule = @{ NamePattern = '*nvdm.inf' } }
        @{ What = 'a name pattern for something inside the folder'; Rule = @{ NamePattern = '*/Display.Driver/*' } }
        @{ What = 'a name pattern with a class beside it'; Rule = @{ NamePattern = 'NVIDIA-*'; Class = 'Display' } }
        @{ What = 'a rule on class and provider'; Rule = @{ Class = 'Display'; Provider = 'NVIDIA*' } }
        @{ What = 'a rule on a hardware ID'; Rule = @{ HardwareId = 'PCI\VEN_10DE' } }
    )) {
    $rule = [pscustomobject]@{ Name = 'r'; Class = "$($uncertain.Rule.Class)"; Provider = "$($uncertain.Rule.Provider)"; HardwareId = "$($uncertain.Rule.HardwareId)"; NamePattern = "$($uncertain.Rule.NamePattern)"; Reason = 'NoHardware'; BrokenVersion = '' }
    Assert-That (@(Select-DATExcludedDownload -Rules @($rule) -FileNames $files).Count -eq 0) "$($uncertain.What) cannot be decided before the extraction: everything is downloaded"
}
$idRule = [pscustomobject]@{ Name = 'NVIDIA by ID'; Class = ''; Provider = ''; HardwareId = 'PCI\VEN_10DE'; NamePattern = ''; Reason = 'Broken'; BrokenVersion = '32.0.15.1' }
$lastBuild = '[ { "rule": "NVIDIA by ID", "reason": "Broken", "brokenVersion": "32.0.15.1", "component": "' + (Get-DATLatestStagingName -FileName $nvidiaFile) + '", "infs": [ { "inf": "nvdm.inf", "class": "Display", "version": "32.0.15.9999", "date": "01/02/2026" } ], "newerVersion": "32.0.15.9999", "downloaded": true } ]' | ConvertFrom-Json
$skips = @(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems @($lastBuild) -FileNames $files)
Assert-That ($skips.Count -eq 1 -and $skips[0].FileName -eq $nvidiaFile) 'a download the last build removed is left out, whatever the rule matches on'
Assert-That ($skips[0].Item['downloaded'] -eq $false -and @($skips[0].Item['infs'])[0]['inf'] -eq 'nvdm.inf' -and @($skips[0].Item['infs'])[0]['version'] -eq '32.0.15.9999' -and $skips[0].Item['newerVersion'] -eq '32.0.15.9999') 'with the INF files, versions and notice the last build found'
Assert-That (@(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems @($lastBuild) -FileNames @($nvidiaNewFile, $intelFile)).Count -eq 0) 'a new release of that driver is another file: downloaded, extracted and matched again'
Assert-That (@(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems @() -FileNames $files).Count -eq 0 -and @(Select-DATExcludedDownload -Rules @($idRule) -RememberedItems $null -FileNames $null).Count -eq 0) 'nothing remembered: nothing left out'

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
