<#
    Tests for the functions behind persistent custom drivers (Settings\DriverOverrides.json): reading
    and validating the file, choosing the entries of an OEM and model, the hardware IDs of an INF
    file, the overlap between a custom folder and the components of the sources, and the hash of a
    model's entries and folders that decides whether a Latest Drivers package is built again.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\CustomDriverOverrides.Tests.ps1
    Nothing is downloaded and no real driver is used: the INF files are a few made-up lines.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$wanted = @('Get-DATDriverOverrides', 'Select-DATCustomDriverEntry', 'Resolve-DATCustomDriverFolder', 'Get-DATInfHardwareId',
    'Get-DATFolderInfHardwareId', 'Get-DATSourceComponentPath', 'Get-DATCustomDriverOverlap', 'Get-DATCustomDriverHash',
    'Test-DATCustomDriverHashChanged')
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($wanted -contains $f.Name) { . ([scriptblock]::Create($f.Extent.Text)) }
}

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function Get-Thrown([scriptblock]$Action) { try { $null = & $Action; '' } catch { "$($_.Exception.Message)" } }
# A made-up INF file: a [Version], one manufacturer with x64 and x86 models sections
function New-TestInf {
    param([string]$Path, [string[]]$Ids, [string[]]$X86Ids = @(), [string]$Version = '1.0.0.1', [string]$Class = 'Display', [string]$Provider = 'Contoso')
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    $lines = @('[Version]', 'Signature="$Windows NT$"', "Class=$Class", "Provider=%Prov%", "DriverVer=01/02/2026,$Version", '',
        '[Manufacturer]', '%Prov%=Models,NTamd64.10.0...16299,NTx86', '', '[Models.NTamd64.10.0...16299]')
    $n = 0
    foreach ($id in $Ids) { $n++; $lines += "%Dev% = Install$n, $id" }
    $lines += @('', '[Models.NTx86]')
    foreach ($id in $X86Ids) { $lines += "%Dev% = InstallX86, $id" }
    $lines += @('', '[Strings]', "Prov=`"$Provider`"", 'Dev="Test device"')
    Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-custom-" + [guid]::NewGuid())
New-Item -Path $root -ItemType Directory -Force | Out-Null
$sep = [IO.Path]::DirectorySeparatorChar

Write-Host 'Reading DriverOverrides.json'
$file = Join-Path $root 'DriverOverrides.json'
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 0) 'a missing file gives no entries'
Set-Content -LiteralPath $file -Value '' -Encoding UTF8
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 0) 'an empty file gives no entries'
Set-Content -LiteralPath $file -Value '{ "ExcludeDrivers": [] }' -Encoding UTF8
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 0) 'a file without CustomDrivers gives no entries'
Set-Content -LiteralPath $file -Encoding UTF8 -Value @'
{ "CustomDrivers": [
    { "Name": "NVIDIA-573.24", "OEM": ["Dell", "HP"], "Models": ["Latitude 5550", "Precision 3591"],
      "ReplaceSources": true, "AllowPartialOverlap": "not used any more", "NotifyOnNewer": true, "Reason": "32.0.15.9999 breaks docking" },
    { "Name": "Fingerprint", "Folder": "D:\\Drivers\\Fingerprint", "OEM": "*", "Models": "*" }
] }
'@
$entries = @(Get-DATDriverOverrides -Path $file)
Assert-That ($entries.Count -eq 2) 'two entries are read'
Assert-That ($entries[0].Name -eq 'NVIDIA-573.24' -and $entries[0].Folder -eq 'NVIDIA-573.24') 'Folder defaults to the Name'
Assert-That (($entries[0].OEM -join ',') -eq 'Dell,HP' -and ($entries[0].Models -join ',') -eq 'Latitude 5550,Precision 3591') 'OEM and Models are lists'
Assert-That ($entries[0].ReplaceSources -eq $true -and $entries[0].NotifyOnNewer -eq $true) 'the two switches are read'
Assert-That ($entries[0].Reason -eq '32.0.15.9999 breaks docking') 'the reason is kept'
Assert-That ($entries[0].PSObject.Properties.Name -notcontains 'AllowPartialOverlap') 'a field the tool does not know, such as AllowPartialOverlap of an earlier draft, is ignored without an error'
Assert-That ($entries[1].Folder -eq 'D:\Drivers\Fingerprint' -and ($entries[1].OEM -join ',') -eq '*' -and ($entries[1].Models -join ',') -eq '*') 'a single value is a list of one, and Folder can be a full path'
Assert-That ($entries[1].ReplaceSources -eq $false -and $entries[1].NotifyOnNewer -eq $false) 'a switch that is left out is off'

Set-Content -LiteralPath $file -Value '{ "CustomDrivers": [ { "Name": "A", ' -Encoding UTF8
Assert-That ((Get-Thrown { Get-DATDriverOverrides -Path $file }) -like 'DriverOverrides.json is not valid JSON*') 'a file that is not JSON throws'
Set-Content -LiteralPath $file -Encoding UTF8 -Value @'
{ "CustomDrivers": [
    { "OEM": ["Dell"], "Models": ["*"] },
    { "Name": "A", "OEM": ["Dell"], "Models": [] },
    { "Name": "a", "OEM": [], "Models": ["*"] },
    { "Name": "B/C", "OEM": ["Dell"], "Models": ["*"] },
    { "Name": "D", "OEM": ["Dell"], "Models": ["*"], "ReplaceSources": "yes" }
] }
'@
$message = Get-Thrown { Get-DATDriverOverrides -Path $file }
Assert-That ($message -like '*entry #1 has no Name*') 'an entry without a name is refused'
Assert-That ($message -like "*entry 'A' has no Models*") 'an entry without models is refused'
Assert-That ($message -like "*entry 'a' is listed more than once*" -and $message -like "*entry 'a' has no OEM*") 'a name used twice and a missing OEM are refused'
Assert-That ($message -like "*entry 'B/C' has a Name that cannot be used as a folder name*") 'a name with a path separator is refused'
Assert-That ($message -like "*entry 'D' has a ReplaceSources that is not true or false*") 'a switch that is not true or false is refused'

Write-Host 'Choosing the entries of an OEM and model'
$list = @(
    [pscustomobject]@{ Name = 'four-of-six'; OEM = @('Dell'); Models = @('Latitude 5440', 'Latitude 5550', 'Precision 3591', 'Precision 5690') }
    [pscustomobject]@{ Name = 'all-dell'; OEM = @('Dell'); Models = @('*') }
    [pscustomobject]@{ Name = 'two-oems'; OEM = @('Dell', 'HP'); Models = @('Latitude 5440', 'HP EliteBook 840 G8') }
    [pscustomobject]@{ Name = 'everything'; OEM = @('*'); Models = @('*') }
)
$names = { param($oem, $model) @(Select-DATCustomDriverEntry -Entries $list -OEM $oem -Model $model | ForEach-Object { $_.Name }) -join ',' }
Assert-That ((& $names 'Dell' 'Latitude 5440') -eq 'four-of-six,all-dell,two-oems,everything') 'a listed model gets every entry that names it'
Assert-That ((& $names 'Dell' 'Latitude 5430') -eq 'all-dell,everything') 'a model that is not listed only gets the entries for all models'
Assert-That ((& $names 'dell' ' latitude 5550 ') -eq 'four-of-six,all-dell,everything') 'case and surrounding spaces do not matter'
Assert-That ((& $names 'HP' 'HP EliteBook 840 G8') -eq 'two-oems,everything') 'one entry serves two OEMs'
Assert-That ((& $names 'HP' 'Latitude 5440') -eq 'two-oems,everything') 'OEM and model are matched separately'
Assert-That ((& $names 'Lenovo' 'ThinkPad T14') -eq 'everything') 'another OEM only gets the entry for all'
Assert-That ((& $names 'Dell' 'Latitude 54') -eq 'all-dell,everything') 'a model name is matched whole, not as a prefix'
Assert-That (@(Select-DATCustomDriverEntry -Entries @() -OEM 'Dell' -Model 'x').Count -eq 0 -and @(Select-DATCustomDriverEntry -Entries $null -OEM 'Dell' -Model 'x').Count -eq 0) 'no entries give nothing'

Write-Host 'The folder of an entry'
$settings = Join-Path $root 'Settings'
Assert-That ((Resolve-DATCustomDriverFolder -Folder 'NVIDIA-573.24' -SettingsDirectory $settings) -eq (Join-Path (Join-Path $settings 'CustomDrivers') 'NVIDIA-573.24')) 'a name is a folder under Settings\CustomDrivers'
$absolute = Join-Path $root 'elsewhere'
Assert-That ((Resolve-DATCustomDriverFolder -Folder $absolute -SettingsDirectory $settings) -eq $absolute) 'a full path is used as it is'

Write-Host 'Hardware IDs of an INF file'
$inf = Join-Path $root 'ids\test.inf'
New-TestInf -Path $inf -Ids @('PCI\VEN_10DE&DEV_25B6', 'pci\ven_10de&dev_25b8, PCI\VEN_10DE&DEV_25B8&SUBSYS_0A211028') -X86Ids @('PCI\VEN_10DE&DEV_0001') -Version '32.0.15.7324'
$parsed = Get-DATInfHardwareId -Path $inf
Assert-That (($parsed.HardwareIds -join '|') -eq 'PCI\VEN_10DE&DEV_25B6|PCI\VEN_10DE&DEV_25B8|PCI\VEN_10DE&DEV_25B8&SUBSYS_0A211028') 'the x64 IDs are read in upper case, compatible IDs too, and x86 is left out'
Assert-That ($parsed.Version -eq '32.0.15.7324' -and $parsed.Date -eq '01/02/2026' -and $parsed.Class -eq 'Display' -and $parsed.Inf -eq 'test.inf') 'with the name, class, version and date'
Set-Content -LiteralPath (Join-Path $root 'ids\empty.inf') -Value @('[Version]', 'Class=System') -Encoding ASCII
Assert-That (@((Get-DATInfHardwareId -Path (Join-Path $root 'ids\empty.inf')).HardwareIds).Count -eq 0) 'an INF without models has no IDs'
New-TestInf -Path (Join-Path $root 'ids\CustomDrivers\own.inf') -Ids @('USB\VID_0001')
$folderInfs = @(Get-DATFolderInfHardwareId -Folder (Join-Path $root 'ids') -ExcludeFolder (Join-Path (Join-Path $root 'ids') 'CustomDrivers'))
Assert-That ($folderInfs.Count -eq 2 -and @($folderInfs | Where-Object { $_.Inf -eq 'own.inf' }).Count -eq 0) 'a folder is read with every INF, except those under the excluded folder'
Assert-That (@(Get-DATFolderInfHardwareId -Folder (Join-Path $root 'ids')).Count -eq 3) 'and with them when nothing is excluded'

Write-Host 'The component a source INF belongs to'
$src = Join-Path $root 'src'
$dupInf = "$src${sep}Video_Driver_ABC12${sep}Display.Driver${sep}nv.inf"
Assert-That ((Get-DATSourceComponentPath -InfPath $dupInf -SourceRoot $src -ComponentLayout) -eq "$src${sep}Video_Driver_ABC12") 'Latest Drivers: the top folder, which is the DUP, SoftPaq or Lenovo package'
Assert-That ((Get-DATSourceComponentPath -InfPath $dupInf -SourceRoot $src) -eq "$src${sep}Video_Driver_ABC12${sep}Display.Driver") 'driver pack: the folder the INF is in'
Assert-That ((Get-DATSourceComponentPath -InfPath "$src${sep}loose.inf" -SourceRoot $src -ComponentLayout) -eq "$src${sep}loose.inf") 'an INF directly in the root is its own component'
Assert-That ((Get-DATSourceComponentPath -InfPath "$src${sep}One${sep}a.inf" -SourceRoot "$src$sep") -eq "$src${sep}One") 'a trailing separator on the root does not matter'

Write-Host 'Overlap between a custom folder and the sources'
$sourceInfs = @(
    [pscustomobject]@{ Path = "$src${sep}Video_NVIDIA${sep}Display.Driver${sep}nv.inf"; Inf = 'nv.inf'; HardwareIds = @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') }
    [pscustomobject]@{ Path = "$src${sep}Video_NVIDIA${sep}HDAudio${sep}nvhda.inf"; Inf = 'nvhda.inf'; HardwareIds = @('HDAUDIO\FUNC_01&VEN_10DE') }
    [pscustomobject]@{ Path = "$src${sep}Video_Intel${sep}Graphics${sep}igdlh.inf"; Inf = 'igdlh.inf'; HardwareIds = @('PCI\VEN_8086&DEV_A7A0') }
    [pscustomobject]@{ Path = "$src${sep}Audio_Realtek${sep}hdx.inf"; Inf = 'hdx.inf'; HardwareIds = @('HDAUDIO\FUNC_01&VEN_10EC') }
)
$full = @(Get-DATCustomDriverOverlap -CustomHardwareIds @('pci\ven_10de&dev_25b6', 'PCI\VEN_10DE&DEV_25B8', 'HDAUDIO\FUNC_01&VEN_10DE', 'PCI\VEN_10DE&DEV_9999') -SourceInfs $sourceInfs -SourceRoot $src -ComponentLayout)
Assert-That ($full.Count -eq 1 -and $full[0].RelativePath -eq 'Video_NVIDIA') 'only the component with the same hardware IDs is replaced'
Assert-That (@($full[0].Infs).Count -eq 2 -and @($full[0].MatchedHardwareIds).Count -eq 3) 'the whole component goes, with every INF in it'
Assert-That (@($full[0].UncoveredHardwareIds).Count -eq 0) 'a custom folder that covers every ID leaves none without a driver'
$partial = @(Get-DATCustomDriverOverlap -CustomHardwareIds @('PCI\VEN_10DE&DEV_25B6') -SourceInfs $sourceInfs -SourceRoot $src -ComponentLayout)
Assert-That ($partial.Count -eq 1 -and (@($partial[0].UncoveredHardwareIds) -join '|') -eq 'HDAUDIO\FUNC_01&VEN_10DE|PCI\VEN_10DE&DEV_25B8') 'a partial overlap names the IDs that are left without a driver'
$elsewhere = @(Get-DATCustomDriverOverlap -CustomHardwareIds @('PCI\VEN_10DE&DEV_25B6') -SourceInfs $sourceInfs -SourceRoot $src -ComponentLayout -CoveredHardwareIds @('hdaudio\func_01&ven_10de'))
Assert-That ((@($elsewhere[0].UncoveredHardwareIds) -join '|') -eq 'PCI\VEN_10DE&DEV_25B8') 'an ID another driver in the package covers is not counted as left out'
$pack = @(Get-DATCustomDriverOverlap -CustomHardwareIds @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B8') -SourceInfs $sourceInfs -SourceRoot $src)
Assert-That ($pack.Count -eq 1 -and $pack[0].Component -eq "$src${sep}Video_NVIDIA${sep}Display.Driver" -and @($pack[0].Infs).Count -eq 1) 'in a driver pack only the folder of the matching INF goes'
Assert-That (@(Get-DATCustomDriverOverlap -CustomHardwareIds @('USB\VID_0001') -SourceInfs $sourceInfs -SourceRoot $src -ComponentLayout).Count -eq 0) 'no shared ID, nothing is replaced'
Assert-That (@(Get-DATCustomDriverOverlap -CustomHardwareIds @() -SourceInfs $sourceInfs -SourceRoot $src -ComponentLayout).Count -eq 0) 'a custom folder without IDs replaces nothing'
$nested = @(
    [pscustomobject]@{ Path = "$src${sep}pack${sep}video${sep}nv.inf"; Inf = 'nv.inf'; HardwareIds = @('PCI\VEN_10DE&DEV_25B6') }
    [pscustomobject]@{ Path = "$src${sep}pack${sep}video${sep}ext${sep}nvext.inf"; Inf = 'nvext.inf'; HardwareIds = @('PCI\VEN_10DE&DEV_25B6&SUBSYS_1') }
)
$nestedResult = @(Get-DATCustomDriverOverlap -CustomHardwareIds @('PCI\VEN_10DE&DEV_25B6', 'PCI\VEN_10DE&DEV_25B6&SUBSYS_1') -SourceInfs $nested -SourceRoot $src)
Assert-That ($nestedResult.Count -eq 1 -and $nestedResult[0].Component -eq "$src${sep}pack${sep}video" -and @($nestedResult[0].Infs).Count -eq 2) 'a matching folder inside another matching folder is one component'

Write-Host 'The hash of a model''s entries and folders'
$folderA = Join-Path $root 'hash\A'
$folderB = Join-Path $root 'hash\B'
New-TestInf -Path (Join-Path $folderA 'a.inf') -Ids @('PCI\VEN_0001')
Set-Content -LiteralPath (Join-Path $folderA 'a.sys') -Value 'binary one' -Encoding ASCII
New-TestInf -Path (Join-Path $folderB 'sub\b.inf') -Ids @('PCI\VEN_0002')
$a = [pscustomobject]@{ Name = 'A'; Path = $folderA; ReplaceSources = $true; NotifyOnNewer = $true; Reason = 'broken' }
$b = [pscustomobject]@{ Name = 'B'; Path = $folderB; ReplaceSources = $false; NotifyOnNewer = $false; Reason = '' }
$hash = Get-DATCustomDriverHash -Entries @($a, $b)
Assert-That ($hash -match '^[0-9a-f]{64}$') 'it is a SHA256 in lower case'
Assert-That ((Get-DATCustomDriverHash -Entries @($a, $b)) -eq $hash) 'nothing changed: the same hash'
Assert-That ((Get-DATCustomDriverHash -Entries @($b, $a)) -eq $hash) 'the order of the entries does not matter'
Assert-That ((Get-DATCustomDriverHash -Entries @()) -eq '' -and (Get-DATCustomDriverHash -Entries $null) -eq '') 'no entries: an empty hash'
Assert-That ((Get-DATCustomDriverHash -Entries @($a)) -ne $hash) 'an entry removed: another hash'
$a2 = $a.PSObject.Copy(); $a2.Reason = 'another reason'; $a2.NotifyOnNewer = $false
Assert-That ((Get-DATCustomDriverHash -Entries @($a2, $b)) -eq $hash) 'the reason and NotifyOnNewer do not change the package, so not the hash'
$a3 = $a.PSObject.Copy(); $a3.ReplaceSources = $false
Assert-That ((Get-DATCustomDriverHash -Entries @($a3, $b)) -ne $hash) 'ReplaceSources changed: another hash'
$a4 = $a.PSObject.Copy(); $a4 | Add-Member -NotePropertyName AllowPartialOverlap -NotePropertyValue $true
Assert-That ((Get-DATCustomDriverHash -Entries @($a4, $b)) -eq $hash) 'a field the tool does not know does not change the hash'
Set-Content -LiteralPath (Join-Path $folderA 'a.sys') -Value 'binary two' -Encoding ASCII
$changed = Get-DATCustomDriverHash -Entries @($a, $b)
Assert-That ($changed -ne $hash) 'a file with new content of the same size: another hash'
Set-Content -LiteralPath (Join-Path $folderA 'a.sys') -Value 'binary one' -Encoding ASCII
Assert-That ((Get-DATCustomDriverHash -Entries @($a, $b)) -eq $hash) 'the old content back: the old hash'
Set-Content -LiteralPath (Join-Path $folderA 'a.cat') -Value 'catalog' -Encoding ASCII
Assert-That ((Get-DATCustomDriverHash -Entries @($a, $b)) -ne $hash) 'a file added: another hash'
Remove-Item -LiteralPath (Join-Path $folderA 'a.cat') -Force
Rename-Item -LiteralPath (Join-Path $folderA 'a.sys') -NewName 'b.sys'
Assert-That ((Get-DATCustomDriverHash -Entries @($a, $b)) -ne $hash) 'a file renamed: another hash'
Rename-Item -LiteralPath (Join-Path $folderA 'b.sys') -NewName 'a.sys'
$gone = [pscustomobject]@{ Name = 'A'; Path = (Join-Path $root 'hash\missing'); ReplaceSources = $true }
Assert-That ((Get-DATCustomDriverHash -Entries @($gone, $b)) -match '^[0-9a-f]{64}$' -and (Get-DATCustomDriverHash -Entries @($gone, $b)) -ne $hash) 'a folder that is missing still hashes, differently'

Write-Host 'Comparing with the Latest Drivers manifest'
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $null -CurrentHash $hash)) 'no manifest entry: nothing to compare, the build decides as before'
$old = [pscustomobject]@{ fingerprint = 'abc'; version = '01012026' }
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $old -CurrentHash '')) 'an entry from before the feature and no custom drivers: unchanged'
Assert-That (Test-DATCustomDriverHashChanged -Entry $old -CurrentHash $hash) 'an entry from before the feature and a new custom driver: changed'
$built = [pscustomobject]@{ fingerprint = 'abc'; version = '01012026'; customDriverHash = $hash }
Assert-That (-not (Test-DATCustomDriverHashChanged -Entry $built -CurrentHash $hash)) 'the same hash as at the last build: unchanged'
Assert-That (Test-DATCustomDriverHashChanged -Entry $built -CurrentHash $changed) 'a folder changed since the last build: changed'
Assert-That (Test-DATCustomDriverHashChanged -Entry $built -CurrentHash '') 'the entry removed since the last build: changed, so the original driver comes back'

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
