<#
    Tests for the functions behind the Driver Overrides view (Settings\DriverOverrides.json): the
    lists the view shows, and adding, changing and removing a custom driver entry or an exclude
    rule. A change is only written when the functions the build reads the file with accept it,
    and everything the view does not show (a field the tool does not know, the other list) stays
    in the file as it was written.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\DriverOverridesList.Tests.ps1
    Nothing is downloaded and no real driver is used.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$wanted = @('Get-DATDriverOverrides', 'Get-DATDriverExcludeRule', 'Resolve-DATCustomDriverFolder', 'Select-DATCustomDriverEntry',
    'Read-DATDriverOverridesDocument', 'Save-DATDriverOverridesDocument', 'Get-DATDriverOverrideList', 'Set-DATDriverOverrideEntry', 'Remove-DATDriverOverrideEntry')
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($wanted -contains $f.Name) { . ([scriptblock]::Create($f.Extent.Text)) }
}

# The two functions of the view that need no window: a grid row, and a list typed in a text box
$ui = Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'UI') 'MainApplication.ps1'
$uiAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $ui), [ref]$null, [ref]$null)
foreach ($f in $uiAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if (@('ConvertTo-DATDriverOverridesRow', 'ConvertFrom-DATDriverOverridesListText') -contains $f.Name) { . ([scriptblock]::Create($f.Extent.Text)) }
}

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function Get-Thrown([scriptblock]$Action) { try { $null = & $Action; '' } catch { "$($_.Exception.Message)" } }
# The file as it is on disk, parsed without the tool's functions
function Get-RawDocument([string]$Path) { [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json }

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-overrides-list-" + [guid]::NewGuid())
New-Item -Path $root -ItemType Directory -Force | Out-Null
$file = Join-Path $root 'DriverOverrides.json'

Write-Host 'A missing file'
$list = Get-DATDriverOverrideList -Path $file
Assert-That (-not $list.Exists -and @($list.CustomDrivers).Count -eq 0 -and @($list.ExcludeDrivers).Count -eq 0 -and $list.Problem -eq '') 'a missing file gives two empty lists and no problem'
Assert-That (-not (Test-Path -LiteralPath $file)) 'and reading does not create it'
Assert-That ((Get-Thrown { Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name 'Nothing' }) -like "*'Nothing' is no longer in ExcludeDrivers*") 'removing from a missing file says the entry is not there'
Assert-That (-not (Test-Path -LiteralPath $file)) 'and does not create the file'

Write-Host 'Adding to a missing file'
Set-DATDriverOverrideEntry -Path $file -List CustomDrivers -Entry @{ Name = ' NVIDIA-573.24 '; OEM = @('Dell'); Models = @('Latitude 5550', ' Precision 3591 ', ''); ReplaceSources = $true; NotifyOnNewer = $true; Reason = '32.0.15.9999 breaks docking'; Folder = '' }
Assert-That (Test-Path -LiteralPath $file -PathType Leaf) 'the first entry creates the file'
Assert-That (-not (Test-Path -LiteralPath "$file.tmp") -and -not (Test-Path -LiteralPath "$file.bak")) 'with no copy left beside it, and no backup of a file that was not there'
$custom = @(Get-DATDriverOverrides -Path $file)
Assert-That ($custom.Count -eq 1 -and $custom[0].Name -eq 'NVIDIA-573.24' -and ($custom[0].OEM -join '|') -eq 'Dell' -and ($custom[0].Models -join '|') -eq 'Latitude 5550|Precision 3591') 'the build reads the entry, with its name and lists trimmed'
Assert-That ($custom[0].ReplaceSources -eq $true -and $custom[0].NotifyOnNewer -eq $true -and $custom[0].Reason -eq '32.0.15.9999 breaks docking' -and $custom[0].Folder -eq 'NVIDIA-573.24') 'and its choices, reason and default folder'
$raw = Get-RawDocument $file
Assert-That ($raw.CustomDrivers -is [array] -and $raw.CustomDrivers[0].OEM -is [array] -and $raw.CustomDrivers[0].Models -is [array]) 'the lists are written as JSON lists, also with one value'
Assert-That ($raw.CustomDrivers[0].ReplaceSources -is [bool] -and $raw.CustomDrivers[0].PSObject.Properties.Name -notcontains 'Folder') 'a choice is written as true or false, and an empty folder is left out'
Assert-That ($raw.PSObject.Properties.Name -notcontains 'ExcludeDrivers') 'the list that was not touched is not added'

Write-Host 'Adding an exclude rule'
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'NVIDIA graphics'; OEM = 'Dell'; Models = @('Latitude 5440', 'Latitude 5550'); Class = 'Display'; Provider = 'NVIDIA*'; HardwareId = ''; NamePattern = ''; Reason = 'NoHardware'; BrokenVersion = ''; Note = '' }
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'Fingerprint reader'; OEM = '*'; Models = '*'; HardwareId = 'USB\VID_0A5C'; Reason = 'Broken'; BrokenVersion = '6.1.26.47'; Note = "It's <broken> & slow" }
$rules = @(Get-DATDriverExcludeRule -Path $file)
Assert-That ($rules.Count -eq 2 -and $rules[0].Name -eq 'NVIDIA graphics' -and $rules[1].Name -eq 'Fingerprint reader') 'two rules are read by the build, in the order they were added'
Assert-That ($rules[0].Class -eq 'Display' -and $rules[0].Provider -eq 'NVIDIA*' -and $rules[0].Reason -eq 'NoHardware' -and ($rules[0].Models -join '|') -eq 'Latitude 5440|Latitude 5550') 'a rule on class and provider for two models'
Assert-That ($rules[1].HardwareId -eq 'USB\VID_0A5C' -and $rules[1].BrokenVersion -eq '6.1.26.47' -and $rules[1].Note -eq "It's <broken> & slow" -and ($rules[1].OEM -join '|') -eq '*') 'a rule on a hardware ID, with a backslash and a note with quotes and brackets'
$raw = Get-RawDocument $file
Assert-That (@($raw.ExcludeDrivers[0].PSObject.Properties.Name | Where-Object { $_ -in 'HardwareId', 'NamePattern', 'BrokenVersion', 'Note' }).Count -eq 0) 'fields that were left empty are not written'
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 1) 'the custom driver entry is still there'
Assert-That (Test-Path -LiteralPath "$file.bak" -PathType Leaf) 'the file as it was before the last change is kept as .bak'
Assert-That (@((Get-RawDocument "$file.bak").ExcludeDrivers).Count -eq 1) 'and the backup has one rule, as the file had'

Write-Host 'The lists the view shows'
$driverFolder = Join-Path (Join-Path $root 'CustomDrivers') 'NVIDIA-573.24'
$list = Get-DATDriverOverrideList -Path $file
Assert-That ($list.Exists -and $list.Problem -eq '' -and @($list.CustomDrivers).Count -eq 1 -and @($list.ExcludeDrivers).Count -eq 2) 'one custom driver entry and two rules'
Assert-That ($list.CustomDrivers[0].FolderPath -eq $driverFolder -and $list.CustomDrivers[0].FolderStatus -eq 'Folder not found') 'the folder of an entry is under CustomDrivers beside the file, and is not there yet'
New-Item -Path $driverFolder -ItemType Directory -Force | Out-Null
Assert-That ((Get-DATDriverOverrideList -Path $file).CustomDrivers[0].FolderStatus -eq 'No .inf files') 'an empty folder has no INF files'
Set-Content -LiteralPath (Join-Path $driverFolder 'a.inf') -Value '[Version]' -Encoding ASCII
New-Item -Path (Join-Path $driverFolder 'sub') -ItemType Directory -Force | Out-Null
Set-Content -LiteralPath (Join-Path (Join-Path $driverFolder 'sub') 'b.inf') -Value '[Version]' -Encoding ASCII
Assert-That ((Get-DATDriverOverrideList -Path $file).CustomDrivers[0].FolderStatus -eq '2 .inf file(s)') 'INF files are counted, in subfolders too'
$otherSettings = Join-Path $root 'Elsewhere'
Assert-That ((Get-DATDriverOverrideList -Path $file -SettingsDirectory $otherSettings).CustomDrivers[0].FolderPath -eq (Join-Path (Join-Path $otherSettings 'CustomDrivers') 'NVIDIA-573.24')) 'the settings directory can be given'


Write-Host 'The rows and the lists of the view'
$row = ConvertTo-DATDriverOverridesRow -Entry $list.CustomDrivers[0] -List CustomDrivers
Assert-That ($row.Name -eq 'NVIDIA-573.24' -and $row.OEMText -eq 'Dell' -and $row.ModelsText -eq 'Latitude 5550; Precision 3591' -and $row.ReplaceSourcesText -eq 'Yes' -and $row.NotifyOnNewerText -eq 'Yes') 'a custom driver row has its lists and choices as text'
Assert-That ($row.FolderPath -eq $driverFolder -and $row.Folder -eq 'NVIDIA-573.24' -and @($row.Models).Count -eq 2 -and $row.ReplaceSources -eq $true) 'and the fields of the entry as they are, for the editor'
$rows = @($list.ExcludeDrivers | ForEach-Object { ConvertTo-DATDriverOverridesRow -Entry $_ -List ExcludeDrivers })
Assert-That ($rows[0].MatchText -eq 'Class: Display; Provider: NVIDIA*' -and $rows[1].MatchText -eq 'Hardware ID: USB\VID_0A5C' -and $rows[1].OEMText -eq '*' -and $rows[1].BrokenVersion -eq '6.1.26.47') 'an exclude rule row says what it matches on'
$typed = ConvertFrom-DATDriverOverridesListText -Text " Latitude 5440 `r`n`r`nLatitude 5550; Precision 3591 ;`nSurface Laptop 5, 13.5 inch"
Assert-That ($typed.Count -eq 4 -and $typed[0] -eq 'Latitude 5440' -and $typed[2] -eq 'Precision 3591' -and $typed[3] -eq 'Surface Laptop 5, 13.5 inch') 'a typed list is one value on each line or between semicolons, and a comma stays in a name'
Assert-That (@(ConvertFrom-DATDriverOverridesListText -Text '').Count -eq 0 -and @(ConvertFrom-DATDriverOverridesListText -Text " `r`n ; ").Count -eq 0 -and @(ConvertFrom-DATDriverOverridesListText -Text '*').Count -eq 1) 'nothing typed is an empty list'
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -OriginalName $rows[0].Name -Entry @{ Name = $rows[0].Name; OEM = (ConvertFrom-DATDriverOverridesListText -Text (@($rows[0].OEM) -join "`r`n")); Models = (ConvertFrom-DATDriverOverridesListText -Text (@($rows[0].Models) -join "`r`n")); Class = $rows[0].Class; Provider = $rows[0].Provider; HardwareId = $rows[0].HardwareId; NamePattern = $rows[0].NamePattern; Reason = $rows[0].Reason; BrokenVersion = $rows[0].BrokenVersion; Note = $rows[0].Note }
$again = @(Get-DATDriverExcludeRule -Path $file)
Assert-That (($again | ConvertTo-Json -Depth 4) -eq ($rules | ConvertTo-Json -Depth 4)) 'a row opened in the editor and saved unchanged leaves the rules as they were'

Write-Host 'Changing an entry'
Set-DATDriverOverrideEntry -Path $file -List CustomDrivers -OriginalName 'nvidia-573.24' -Entry @{ Name = 'NVIDIA-573.24'; OEM = @('Dell', 'HP'); Models = '*'; Folder = $driverFolder; ReplaceSources = $false; NotifyOnNewer = $true; Reason = '' }
$custom = @(Get-DATDriverOverrides -Path $file)
Assert-That ($custom.Count -eq 1 -and ($custom[0].OEM -join '|') -eq 'Dell|HP' -and ($custom[0].Models -join '|') -eq '*' -and $custom[0].ReplaceSources -eq $false -and $custom[0].NotifyOnNewer -eq $true) 'the entry is found without regard to case and changed, not added again'
Assert-That ($custom[0].Folder -eq $driverFolder -and $custom[0].Reason -eq '') 'a folder is set and the reason taken away'
Assert-That ((Get-RawDocument $file).CustomDrivers[0].PSObject.Properties.Name -notcontains 'Reason') 'the emptied field is taken out of the file'
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -OriginalName 'Fingerprint reader' -Entry @{ Name = 'Fingerprint'; BrokenVersion = '6.1.26.50' }
$rules = @(Get-DATDriverExcludeRule -Path $file)
Assert-That ($rules.Count -eq 2 -and $rules[1].Name -eq 'Fingerprint' -and $rules[1].BrokenVersion -eq '6.1.26.50') 'a rule is renamed and keeps its place'
Assert-That ($rules[1].HardwareId -eq 'USB\VID_0A5C' -and $rules[1].Reason -eq 'Broken' -and $rules[1].Note -eq "It's <broken> & slow") 'a field that was not given is left as it was'
Assert-That ((Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -OriginalName 'Fingerprint reader' -Entry @{ Note = 'x' } }) -like "*'Fingerprint reader' is no longer in ExcludeDrivers*refresh the list*") 'changing an entry that is no longer in the file is refused'
Assert-That ((Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List CustomDrivers -Entry @{ Name = 'X'; OEM = '*'; Models = '*'; Class = 'Display' } }) -like "*'Class' is not a field of CustomDrivers*") 'a field of the other list is refused'

Write-Host 'An entry that is not valid is not written'
$before = [System.IO.File]::ReadAllText($file)
$cases = @(
    @{ What = 'a custom driver without a name'; List = 'CustomDrivers'; Entry = @{ Name = ''; OEM = '*'; Models = '*' }; Like = '*has no Name*' },
    @{ What = 'a custom driver whose name cannot be a folder'; List = 'CustomDrivers'; Entry = @{ Name = 'NVIDIA:573'; OEM = '*'; Models = '*' }; Like = '*cannot be used as a folder name*' },
    @{ What = 'a custom driver without models'; List = 'CustomDrivers'; Entry = @{ Name = 'Dock'; OEM = 'Dell'; Models = @('', ' ') }; Like = "*'Dock' has no Models*" },
    @{ What = 'a custom driver with a name that is taken'; List = 'CustomDrivers'; Entry = @{ Name = 'nvidia-573.24'; OEM = '*'; Models = '*' }; Like = '*is listed more than once*' },
    @{ What = 'a rule without anything to match on'; List = 'ExcludeDrivers'; Entry = @{ Name = 'Empty'; OEM = '*'; Models = '*'; Reason = 'Broken' }; Like = '*has nothing to match on*' },
    @{ What = 'a rule that matches everything'; List = 'ExcludeDrivers'; Entry = @{ Name = 'All'; OEM = '*'; Models = '*'; Provider = '*'; Reason = 'Broken' }; Like = '*has a Provider that matches everything*' },
    @{ What = 'a rule without a reason'; List = 'ExcludeDrivers'; Entry = @{ Name = 'Why'; OEM = '*'; Models = '*'; Class = 'Display'; Reason = '' }; Like = '*has a Reason that is not NoHardware or Broken*' },
    @{ What = 'a rule with a broken version and no hardware'; List = 'ExcludeDrivers'; Entry = @{ Name = 'Mixed'; OEM = '*'; Models = '*'; Class = 'Display'; Reason = 'NoHardware'; BrokenVersion = '1.2.3.4' }; Like = '*only goes with the Reason Broken*' },
    @{ What = 'a rule with a broken version that is not a version'; List = 'ExcludeDrivers'; Entry = @{ Name = 'Version'; OEM = '*'; Models = '*'; Class = 'Display'; Reason = 'Broken'; BrokenVersion = 'A07' }; Like = '*is not a driver version*' },
    @{ What = 'a rule without an OEM'; List = 'ExcludeDrivers'; Entry = @{ Name = 'NoOem'; OEM = @(); Models = '*'; Class = 'Display'; Reason = 'Broken' }; Like = "*'NoOem' has no OEM*" },
    @{ What = 'a rule with a name that is taken'; List = 'ExcludeDrivers'; Entry = @{ Name = 'NVIDIA GRAPHICS'; OEM = '*'; Models = '*'; Class = 'Display'; Reason = 'Broken' }; Like = '*is listed more than once*' }
)
foreach ($case in $cases) {
    $thrown = Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List $case.List -Entry $case.Entry }
    Assert-That ($thrown -like $case.Like -and $thrown -like "*$file*" -and $thrown -notlike '*.tmp*') "$($case.What) is refused with the build's own words, naming the file"
}
Assert-That ([System.IO.File]::ReadAllText($file) -eq $before) 'and the file is byte for byte as it was'
Assert-That (-not (Test-Path -LiteralPath "$file.tmp")) 'with no copy left beside it'
$thrown = Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -OriginalName 'Fingerprint' -Entry @{ Name = 'NVIDIA graphics' } }
Assert-That ($thrown -like '*is listed more than once*' -and [System.IO.File]::ReadAllText($file) -eq $before) 'renaming a rule to a name that is taken is refused, and nothing is written'
$thrown = Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -OriginalName 'Fingerprint' -Entry @{ HardwareId = ''; Reason = 'NoHardware' } }
Assert-That ($thrown -like '*has nothing to match on*' -and $thrown -like '*only goes with the Reason Broken*') 'every problem of a change is listed at once'

Write-Host 'Removing an entry'
Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name ' nvidia GRAPHICS '
$rules = @(Get-DATDriverExcludeRule -Path $file)
Assert-That ($rules.Count -eq 1 -and $rules[0].Name -eq 'Fingerprint') 'a rule is removed by its name, without regard to case'
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 1) 'the custom driver entry is not touched'
Assert-That ((Get-Thrown { Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name 'NVIDIA graphics' }) -like '*is no longer in ExcludeDrivers*') 'removing it again says it is not there'
Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name 'Fingerprint'
Remove-DATDriverOverrideEntry -Path $file -List CustomDrivers -Name 'NVIDIA-573.24'
$list = Get-DATDriverOverrideList -Path $file
Assert-That ($list.Exists -and $list.Problem -eq '' -and @($list.CustomDrivers).Count -eq 0 -and @($list.ExcludeDrivers).Count -eq 0) 'with the last entries removed the file has two empty lists'
$raw = Get-RawDocument $file
Assert-That ($raw.PSObject.Properties.Name -contains 'CustomDrivers' -and $raw.PSObject.Properties.Name -contains 'ExcludeDrivers' -and @($raw.CustomDrivers).Count -eq 0) 'written as empty JSON lists'
Assert-That (Test-Path -LiteralPath (Join-Path $driverFolder 'a.inf')) 'the folder of the removed custom driver is still on the disk'
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'Again'; OEM = '*'; Models = '*'; NamePattern = 'NVIDIA-*'; Reason = 'NoHardware' }
Assert-That (@(Get-DATDriverExcludeRule -Path $file).Count -eq 1) 'a rule can be added to the emptied lists'

Write-Host 'An empty file'
[System.IO.File]::WriteAllText($file, '')
$list = Get-DATDriverOverrideList -Path $file
Assert-That ($list.Exists -and $list.Problem -eq '' -and @($list.CustomDrivers).Count -eq 0 -and @($list.ExcludeDrivers).Count -eq 0) 'an empty file gives two empty lists and no problem'
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'First'; OEM = '*'; Models = '*'; Class = 'Net'; Reason = 'NoHardware' }
Assert-That (@(Get-DATDriverExcludeRule -Path $file).Count -eq 1 -and @(Get-DATDriverOverrides -Path $file).Count -eq 0) 'a rule can be added to an empty file'

Write-Host 'Fields the tool does not know are kept'
[System.IO.File]::WriteAllText($file, @'
{ "SchemaNote": "edited by hand",
  "Owner": { "Team": "Client", "Contacts": ["one", "two"] },
  "CustomDrivers": [
    { "Name": "Dock-Fix", "OEM": "*", "Models": "*", "Ticket": "INC-1", "Added": "2026-12-30T10:00:00Z" },
    null,
    { "Name": "Audio", "OEM": ["HP"], "Models": ["EliteBook 840 G10"], "Tags": ["a"], "Extra": { "Depth": { "More": [1, 2, { "Deep": true }] } } }
  ],
  "ExcludeDrivers": [
    { "Name": "NVIDIA graphics", "OEM": ["Dell"], "Models": ["Latitude 5440"], "Provider": "NVIDIA*", "Reason": "NoHardware", "Colour": "not a field", "Count": 3 }
  ],
  "FutureList": [ { "Name": "something else" } ] }
'@)
Set-DATDriverOverrideEntry -Path $file -List CustomDrivers -OriginalName 'Audio' -Entry @{ Name = 'Audio'; OEM = @('HP', 'Dell'); Models = @('EliteBook 840 G10'); ReplaceSources = $true; NotifyOnNewer = $false; Reason = 'pops'; Folder = '' }
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'Camera'; OEM = '*'; Models = '*'; Class = 'Camera'; Reason = 'Broken' }
Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name 'Camera'
$raw = Get-RawDocument $file
$text = [System.IO.File]::ReadAllText($file)
Assert-That ($raw.SchemaNote -eq 'edited by hand' -and $raw.Owner.Team -eq 'Client' -and ($raw.Owner.Contacts -join '|') -eq 'one|two' -and $raw.Owner.Contacts -is [array]) 'a field beside the lists is kept, with what is in it'
Assert-That (@($raw.FutureList).Count -eq 1 -and $raw.FutureList[0].Name -eq 'something else' -and $raw.FutureList -is [array]) 'a list the tool does not know is kept'
Assert-That (($raw.PSObject.Properties.Name -join '|') -eq 'SchemaNote|Owner|CustomDrivers|ExcludeDrivers|FutureList') 'the fields of the file keep their order'
Assert-That ($raw.CustomDrivers.Count -eq 3 -and $raw.CustomDrivers[0].Ticket -eq 'INC-1' -and $null -eq $raw.CustomDrivers[1]) 'an entry that was not changed keeps its unknown field, and an empty place stays'
Assert-That ($text -like '*"Added"*"2026-12-30T10:00:00Z"*') 'a text that looks like a date is written back as it was'
Assert-That ($raw.CustomDrivers[0].OEM -eq '*' -and $raw.CustomDrivers[0].OEM -isnot [array]) 'a list given as plain text in an entry that was not changed stays plain text'
Assert-That ($raw.CustomDrivers[2].Reason -eq 'pops' -and $raw.CustomDrivers[2].ReplaceSources -eq $true -and ($raw.CustomDrivers[2].OEM -join '|') -eq 'HP|Dell') 'the changed entry has its new values'
Assert-That (($raw.CustomDrivers[2].Tags -join '|') -eq 'a' -and $raw.CustomDrivers[2].Tags -is [array] -and $raw.CustomDrivers[2].Extra.Depth.More[2].Deep -eq $true -and $raw.CustomDrivers[2].Extra.Depth.More.Count -eq 3) 'and keeps its unknown fields, however deep'
Assert-That ($raw.ExcludeDrivers.Count -eq 1 -and $raw.ExcludeDrivers[0].Colour -eq 'not a field' -and $raw.ExcludeDrivers[0].Count -eq 3) 'the rule that was there keeps its unknown fields through an add and a remove in its list'
Assert-That (@(Get-DATDriverOverrides -Path $file).Count -eq 2 -and @(Get-DATDriverExcludeRule -Path $file).Count -eq 1) 'and the build reads the file as before'

Write-Host 'A file the tool cannot read is not written over'
foreach ($broken in @(
    @{ What = 'a file that is not JSON'; Text = '{ "CustomDrivers": [ { "Name": "Dock-Fix", ] }'; Like = '*is not valid JSON*' },
    @{ What = 'a file that is a list'; Text = '[ { "Name": "Dock-Fix" } ]'; Like = '*is not a JSON object*' },
    @{ What = 'a file that is only null'; Text = 'null'; Like = '*is not a JSON object*' },
    @{ What = 'a file with an entry that is not valid'; Text = '{ "CustomDrivers": [ { "Name": "Dock-Fix", "OEM": "*" } ], "ExcludeDrivers": [ { "Name": "Old", "OEM": "*", "Models": "*", "Reason": "Maybe", "Class": "Net" } ] }'; Like = "*'Dock-Fix' has no Models*" }
)) {
    [System.IO.File]::WriteAllText($file, $broken.Text)
    $thrown = Get-Thrown { Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'New'; OEM = '*'; Models = '*'; Class = 'Net'; Reason = 'Broken' } }
    Assert-That ($thrown -like $broken.Like) "$($broken.What): adding is refused"
    Assert-That ([System.IO.File]::ReadAllText($file) -eq $broken.Text -and -not (Test-Path -LiteralPath "$file.tmp")) "$($broken.What): the file is as it was"
}
$list = Get-DATDriverOverrideList -Path $file
Assert-That ($list.Problem -like "*'Dock-Fix' has no Models*" -and $list.Problem -like "*'Old' has a Reason that is not NoHardware or Broken*") 'the view gets the problems of both lists'
Assert-That ((Get-Thrown { Remove-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Name 'Old' }) -like "*'Dock-Fix' has no Models*") 'removing an entry from a file with another problem is refused too'
[System.IO.File]::WriteAllText($file, '{ "CustomDrivers": [ { "Name": "Dock-Fix", ] }')
$list = Get-DATDriverOverrideList -Path $file
Assert-That ($list.Problem -like '*is not valid JSON*' -and @($list.Problem -split "`n").Count -eq 1) 'a file that is not JSON is one problem, not one for each list'

Write-Host 'Names outside ASCII'
$name = 'Ljud f' + [char]0xF6 + 'r docka'
[System.IO.File]::WriteAllText($file, ('{ "ExcludeDrivers": [ { "Name": "' + $name + '", "OEM": "*", "Models": "*", "Class": "MEDIA", "Reason": "NoHardware" } ] }'), (New-Object System.Text.UTF8Encoding($false)))
Set-DATDriverOverrideEntry -Path $file -List ExcludeDrivers -Entry @{ Name = 'Second'; OEM = '*'; Models = '*'; Class = 'Net'; Reason = 'NoHardware' }
Assert-That ((Get-RawDocument $file).ExcludeDrivers[0].Name -eq $name) 'a name written by hand as UTF-8 without a byte order mark is not damaged by a change'
Assert-That (@(Get-DATDriverExcludeRule -Path $file)[0].Name -eq $name) 'and the build reads it right afterwards'

Remove-Item -LiteralPath $root -Recurse -Force
Write-Host ''
if ($script:failed -gt 0) { Write-Host "$script:failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
