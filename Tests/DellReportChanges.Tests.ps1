<#
    Tests for what changed since the previous build in the reports of a Dell support page build
    (Compare-DATDellReportVersion, Get-DATDellPreviousReport, Add-DATDellReportChange, and the
    Change columns and marks in Export-DATDellDriverSourceReport and ConvertTo-DATDellReportHtml):
    Dell's version forms, which report counts as the previous build, every kind of change, the
    removed drivers, and that a report without a previous build is as before.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\DellReportChanges.Tests.ps1
    -ExamplePath writes the HTML report of the example build to that file. The drivers are made up.
#>
param ([string]$ExamplePath)
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path $PSScriptRoot '..\Driver Automation Tool\Modules\DriverAutomationToolCore\DriverAutomationToolCore.psm1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$needed = 'Compare-DATDellReportVersion', 'Get-DATDellPreviousReport', 'Add-DATDellReportChange', 'Get-DATDellDupFileKey', 'ConvertTo-DATSafePathSegment',
    'ConvertTo-DATDellReportHtml', 'Export-DATDellDriverSourceHtml', 'Export-DATDellDriverSourceReport', 'ConvertTo-DATDellReportRow', 'ConvertTo-DATDellReportDate'
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($needed -contains $f.Name) { . ([scriptblock]::Create($f.Extent.Text)) }
}

$script:failed = 0
$script:Log = [System.Collections.Generic.List[string]]::new()
function Write-DATLogEntry { param($Value, $Severity) $script:Log.Add("$Value") }
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function New-Row([hashtable]$Values) {
    $row = [ordered]@{ Category = 'Test'; Driver = ''; Result = ''; Match_Driver = ''; Match_Newest = '' }
    foreach ($s in 'DCU', 'SupportPage', 'DriverPack') { foreach ($n in 'Id', 'Version', 'ReleaseDate', 'Type') { $row["${s}_$n"] = '' } }
    foreach ($n in 'Included_Id', 'Included_Version', 'Included_ReleaseDate', 'Included_File', 'Note', 'FileKey') { $row[$n] = '' }
    foreach ($k in $Values.Keys) { $row[$k] = $Values[$k] }
    [pscustomobject]$row
}
# A driver both sources have as the same release, which the package gets
function New-Driver($Category, $Driver, $Id, $Version, $File = '') {
    New-Row @{ Category = $Category; Driver = $Driver; Result = 'Same release'; DCU_Id = $Id; DCU_Version = $Version; SupportPage_Id = $Id; SupportPage_Version = $Version
        Included_Id = $Id; Included_Version = $Version; Included_File = $File }
}
function Get-Change($Rows, [string]$Driver) {
    $r = @($Rows | Where-Object { $_.Driver -eq $Driver })[0]
    "$($r.Change)|$($r.Previous_Id)|$($r.Previous_Version)"
}

Write-Host 'Dell''s version forms'
foreach ($case in @(
        , @('10.0.220.1', '10.0.219.9', 1, 'four numbers')
        , @('10.0.1000.1', '10.0.220.1', 1, 'each part as a number, not as text (1000 against 220)')
        , @('2313.4.16.0', '2312.99.1.0', 1, 'the first part decides')
        , @('2313.4.16.0', '2313.4.16.0', 0, 'the same text')
        , @('1.0.50', '1.0.50.0', 0, 'a missing part counts as 0')
        , @('1.0.50', '1.0.41.0', 1, 'three parts against four')
        , @('A09', 'A08', 1, 'Dell''s revision alone')
        , @('A09', 'A10', -1, 'an older revision')
        , @('a09', 'A09', 0, 'the same revision in another case')
        , @('A07.01', 'A07', 1, 'a revision with two numbers')
        , @('A07.01', 'A07.02', -1, 'and an older one')
        , @('6.0.10029.2, A17', '6.0.9954.2, A88', 1, 'the vendor''s numbers decide over the revision, which Dell starts over')
        , @('6.0.9954.2, A89', '6.0.9954.2, A88', 1, 'the revision decides when the numbers are the same')
        , @('6.0.9954.2, A87', '6.0.9954.2, A88', -1, 'also downwards')
        , @('1.0.50.0, A01', '1.0.50', 0, 'the same numbers and a revision on one side only')
        , @('2525', '2524', 1, 'a single number')
        , @('31.0.101.5522', '32.0.101.6078', -1, 'an older graphics driver')
        , @('20261231.123456789012345678901234567890', '20261231.1', 1, 'a part longer than any integer type')
        , @('A09', '10.0.220.1', $null, 'a revision against numbers cannot be put in order')
        , @('Rev B', 'Rev C', $null, 'nor can texts without numbers')
        , @('', '1.0', $null, 'nor an empty version'))) {
    $got = Compare-DATDellReportVersion -Current $case[0] -Previous $case[1]
    Assert-That ($(if ($null -eq $case[2]) { $null -eq $got } else { $null -ne $got -and $got -eq $case[2] })) "'$($case[0])' against '$($case[1])': $($case[3])"
}

$work = Join-Path ([IO.Path]::GetTempPath()) "DATReportChanges_$([guid]::NewGuid().ToString('N'))"
$global:LogDirectory = $work
$dir = Join-Path $work 'DellDriverSources'
New-Item -Path $dir -ItemType Directory -Force | Out-Null
try {
    Write-Host 'Which report is the previous build'
    Assert-That ($null -eq (Get-DATDellPreviousReport -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2')) 'none when the model has no report'
    $noPrevious = @(New-Driver 'Audio' 'Example Audio Driver' 'AAAA1' '6.0.1.1, A01')
    $none = Add-DATDellReportChange -Rows $noPrevious -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2'
    Assert-That (-not $none.HasPrevious -and (Get-Change $noPrevious 'Example Audio Driver') -eq '||' -and @($none.RemovedRows).Count -eq 0) 'without a previous build no row has a change'
    $csvNone = Export-DATDellDriverSourceReport -Rows $noPrevious -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -Path (Join-Path $work 'none.csv') -Change $none
    $columns = @((Import-Csv -LiteralPath $csvNone)[0].PSObject.Properties.Name)
    Assert-That (($columns[8..11] -join ',') -eq 'Included_File,Change,Previous_Id,Previous_Version' -and "$((Import-Csv -LiteralPath $csvNone)[0].Change)" -eq '') 'the CSV has the three columns after Included_File, empty'
    $htmlNone = ConvertTo-DATDellReportHtml -Rows $noPrevious -Model 'Example 5000' -Change $none
    Assert-That ($htmlNone -like '*No earlier build of this model to compare with*' -and $htmlNone -notlike '*class="chg *' -and $htmlNone -notlike '*id="chg"*' -and $htmlNone -notlike '*Changes since the previous build</h2>*') 'the page says there is nothing to compare with, and has no marks, summary or filter'
    $notBuilt = ConvertTo-DATDellReportHtml -Rows $noPrevious -Model 'Example 5000'
    Assert-That ($notBuilt -like '*What changed since the previous build is worked out when the package is built, and this run built nothing.*' -and $notBuilt -notlike '*No earlier build*' -and $notBuilt -notlike '*class="chg *') 'a report written before the package is built says the changes come with the build'

    # The previous build, 28 December: a report with its hardware ID report
    $previousRows = @(
        New-Row @{ Category = 'Driver pack'; Driver = 'Example-5000-PACK1_Win11_1.0_A03.exe'; Result = 'Driver pack in DriverPackCatalog'; DriverPack_Id = 'PACK1'; DriverPack_Version = 'A03' }
        New-Driver 'Audio' 'Example Audio Driver' 'AAAA1' '6.0.9954.2, A88' 'Example-Audio-Driver_AAAA1_WIN64_6.0.9954.2_A88.EXE'
        New-Driver 'Chipset' 'Example Chipset Device Software' 'CCCC1' '10.1.19913.8607' 'Example-Chipset-Device-Software_CCCC1_WIN64_10.1.19913.8607_A00.EXE'
        New-Driver 'Video' 'Example Graphics Driver' 'VVVV1' '32.0.101.6078, A05' 'Example-Graphics-Driver_VVVV1_WIN64_32.0.101.6078_A05.EXE'
        New-Driver 'Network' 'Example Wi-Fi Driver' 'NNNN1' '23.60.1.2, A10' 'Example-Wi-Fi-Driver_NNNN1_WIN64_23.60.1.2_A10.EXE'
        New-Driver 'Network' 'Example Bluetooth Driver' 'BBBB1' '23.60.0.1' 'Example-Bluetooth-Driver_BBBB1_WIN64_23.60.0.1_A04.EXE'
        New-Driver 'Storage' 'Example Rapid Storage Driver' 'SSSS1' '20.2.1.1016' 'Example-Rapid-Storage-Driver_SSSS1_WIN64_20.2.1.1016_A02.EXE'
        New-Driver 'Docks/Stands' 'Example Dock Firmware Driver' 'DDDD1' 'A09' 'Example-Dock-Firmware-Driver_DDDD1_WIN64_A09.EXE'
        New-Driver 'Input' 'Example Touchpad Driver' 'TTTT1' '10.3201.101.215, A06' 'Example-Touchpad-Driver_TTTT1_WIN64_10.3201.101.215_A06.EXE'
        New-Driver 'Security' 'Example Fingerprint Driver' 'FFFF1' '3.5.1' 'Example-Fingerprint-Driver_FFFF1_WIN64_3.5.1_A00.EXE'
        New-Driver 'Security' 'Example Smart Card Driver' 'GGGG1' 'Rev B' 'Example-Smart-Card-Driver_GGGG1_WIN64_B.EXE'
        New-Driver 'Application' 'Example Watchdog Driver' 'WWWW1' '1.0.0.7' 'Example-Watchdog-Driver_WWWW1_WIN64_1.0.0.7_A00.EXE'
        New-Driver 'Modem' 'Example WWAN Driver' 'MMMM1' '2.2.4' 'Example-WWAN-Driver_MMMM1_WIN64_2.2.4_A01.EXE'
        New-Row @{ Category = 'Video' ; Driver = 'Example Old Graphics Driver'; Result = 'Same INF files as a newer release - left out'; SupportPage_Id = 'VVVV0'; SupportPage_Version = '31.0'; Included_Id = 'VVVV1' }
    )
    $previousPath = Join-Path $dir 'Example 5000_Windows1124H2_20261228-140300.csv'
    $null = Export-DATDellDriverSourceReport -Rows $previousRows -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -Path $previousPath
    Assert-That ($null -eq (Get-DATDellPreviousReport -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2')) 'a report without hardware IDs built no package, so it is not a previous build'
    Set-Content -LiteralPath ($previousPath -replace '\.csv$', '_HardwareIds.csv') -Value '"HardwareId"' -Encoding UTF8
    # A run that only checked on 29 December, another model, another operating system, and an older build
    $checkedOnly = Join-Path $dir 'Example 5000_Windows1124H2_20261229-020000.csv'
    Copy-Item -LiteralPath $previousPath -Destination $checkedOnly
    foreach ($other in 'Example 5000 Plus_Windows1124H2_20261230-010101', 'Example 5000_Windows1125H2_20261230-010101', 'Example 5000_Windows1124H2_20261101-090000') {
        Copy-Item -LiteralPath $previousPath -Destination (Join-Path $dir "$other.csv")
        Set-Content -LiteralPath (Join-Path $dir "${other}_HardwareIds.csv") -Value '"HardwareId"' -Encoding UTF8
    }
    $found = Get-DATDellPreviousReport -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2'
    Assert-That ($found.Path -eq $previousPath -and $found.Time -eq [datetime]'2026-12-28 14:03:00') 'the newest report of the model and operating system that has hardware IDs, passing over a run that only checked'
    Assert-That ((Get-DATDellPreviousReport -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -ExcludePath $previousPath).Path -like '*_20261101-090000.csv') 'this run''s own report is never the previous build'
    Assert-That ($null -eq (Get-DATDellPreviousReport -Model 'Example 500' -WindowsVersion 'Windows 11 24H2')) 'a model whose name another model''s begins with has its own reports'
    Set-Content -LiteralPath (Join-Path $dir 'Broken (model)_Windows11_20261201-000000_HardwareIds.csv') -Value 'x'
    [IO.File]::WriteAllBytes((Join-Path $dir 'Broken (model)_Windows11_20261201-000000.csv'), [byte[]]@())
    $broken = Add-DATDellReportChange -Rows @(New-Driver 'Audio' 'X' 'AAAA1' '1.0') -Model 'Broken (model)' -WindowsVersion 'Windows 11'
    Assert-That ($broken.HasPrevious -and $broken.Counts['New'] -eq 1) 'an empty previous report makes every driver new, and stops nothing'

    Write-Host 'Every kind of change'
    $rows = @(
        New-Row @{ Category = 'Driver pack'; Driver = 'Example-5000-PACK2_Win11_1.0_A04.exe'; Result = 'Driver pack in DriverPackCatalog'; DriverPack_Id = 'PACK2'; DriverPack_Version = 'A04' }
        New-Driver 'Audio' 'Example Audio Driver' 'AAAA2' '6.0.10029.2, A17' 'Example-Audio-Driver_AAAA2_WIN64_6.0.10029.2_A17.EXE'
        New-Driver 'Chipset' 'Example Chipset Device Software' 'CCCC2' '10.1.20020.8623' 'Example-Chipset-Device-Software_CCCC2_WIN64_10.1.20020.8623_A00.EXE'
        New-Driver 'Video' 'Example Graphics Driver' 'VVVV2' '32.0.101.7026, A06' 'Example-Graphics-Driver_VVVV2_WIN64_32.0.101.7026_A06.EXE'
        New-Driver 'Network' 'Example Wi-Fi Driver' 'NNNN0' '23.40.0.4, A12' 'Example-Wi-Fi-Driver_NNNN0_WIN64_23.40.0.4_A12.EXE'
        New-Driver 'Network' 'Example Bluetooth Driver' 'BBBB2' '23.60.0.1' 'Example-Bluetooth-Driver_BBBB2_WIN64_23.60.0.1_A05.EXE'
        New-Driver 'Storage' 'Example Rapid Storage Driver' 'SSSS1' '20.2.1.1016' 'Example-Rapid-Storage-Driver_SSSS1_WIN64_20.2.1.1016_A02.EXE'
        New-Driver 'Docks/Stands' 'Example Dock Firmware Driver' 'DDDD2' 'A10' 'Example-Dock-Firmware-Driver_DDDD2_WIN64_A10.EXE'
        New-Driver 'Input' 'Example Precision Touchpad Driver' 'TTTT2' '10.3201.101.300, A07' 'Example-Touchpad-Driver_TTTT2_WIN64_10.3201.101.300_A07.EXE'
        New-Driver 'Security' 'Example Fingerprint Driver' 'FFFF1' '3.5.1' 'Example-Fingerprint-Driver_FFFF1_WIN64_3.5.1_A00.EXE'
        New-Driver 'Security' 'Example Smart Card Driver' 'GGGG2' 'Rev C' 'Example-Smart-Card-Driver_GGGG2_WIN64_C.EXE'
        New-Driver 'Camera' 'Example <IR> Camera & Driver' 'KKKK1' '1.0.2.3, A00' 'Example-IR-Camera-Driver_KKKK1_WIN64_1.0.2.3_A00.EXE'
        New-Row @{ Category = 'Application'; Driver = 'Example Watchdog Driver'; Result = 'No driver files (an application) - left out'; DCU_Id = 'WWWW2'; DCU_Version = '1.0.0.9'; Included_Id = 'WWWW2'; Included_Version = '1.0.0.9' }
        New-Row @{ Category = 'Video' ; Driver = 'Example Old Graphics Driver'; Result = 'Same INF files as a newer release - left out'; SupportPage_Id = 'VVVV0'; SupportPage_Version = '31.0'; Included_Id = 'VVVV2' }
    )
    $change = Add-DATDellReportChange -Rows $rows -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2'
    Assert-That ($change.HasPrevious -and $change.PreviousPath -eq $previousPath) 'the comparison is with the build of 28 December'
    Assert-That ((Get-Change $rows 'Example Audio Driver') -eq 'Upgraded|AAAA1|6.0.9954.2, A88') 'upgraded: higher vendor numbers with a lower revision, and the previous release ID and version'
    Assert-That ((Get-Change $rows 'Example Dock Firmware Driver') -eq 'Upgraded|DDDD1|A09') 'upgraded: A09 to A10'
    Assert-That ((Get-Change $rows 'Example Wi-Fi Driver') -eq 'Downgraded|NNNN1|23.60.1.2, A10') 'downgraded: lower vendor numbers, though the revision is higher'
    Assert-That ((Get-Change $rows 'Example Rapid Storage Driver') -eq 'Unchanged|SSSS1|20.2.1.1016') 'unchanged: the same release ID'
    Assert-That ((Get-Change $rows 'Example Bluetooth Driver') -eq 'Re-released|BBBB1|23.60.0.1') 'the same version under a new release ID is re-released, not upgraded'
    Assert-That ((Get-Change $rows 'Example Smart Card Driver') -eq 'Changed|GGGG1|Rev B') 'versions that cannot be put in order are changed, not upgraded'
    Assert-That ((Get-Change $rows 'Example <IR> Camera & Driver') -eq 'New||') 'new: no driver of that name or file in the previous build'
    Assert-That ((Get-Change $rows 'Example Precision Touchpad Driver') -eq 'Upgraded|TTTT1|10.3201.101.215, A06') 'a renamed driver is found by its DUP file name'
    Assert-That ((Get-Change $rows 'Example Watchdog Driver') -eq 'Removed|WWWW1|1.0.0.7') 'removed: a row that was packaged and is left out now'
    Assert-That ((Get-Change $rows 'Example Old Graphics Driver') -eq '||' -and (Get-Change $rows 'Example-5000-PACK2_Win11_1.0_A04.exe') -eq '||') 'a row left out in both builds and the driver pack''s own row have no change'
    Assert-That (@($change.RemovedRows).Count -eq 1 -and $change.RemovedRows[0].Driver -eq 'Example WWAN Driver' -and $change.RemovedRows[0].Previous_Id -eq 'MMMM1' -and $change.RemovedRows[0].Previous_Version -eq '2.2.4') 'removed: a driver with no row in this build is listed apart'
    $counts = @($change.Counts.Keys | ForEach-Object { "$_=$($change.Counts[$_])" }) -join ' '
    Assert-That ($counts -eq 'New=1 Upgraded=5 Downgraded=1 Re-released=1 Changed=1 Removed=2 Unchanged=2') "the counts: $counts"
    Assert-That (($change.Categories['Upgraded'].Keys -join ',') -eq 'Audio,Chipset,Video,Docks/Stands,Input' -and $change.Categories['Removed']['Modem'] -eq 1) 'the categories of the upgraded and the removed drivers'
    Assert-That ($change.Summary -like '1 new (Camera), 5 upgraded (Audio, Chipset, Video, Docks/Stands, Input), 1 downgraded (Network), 1 re-released (Network), 1 changed (Security), 2 removed (*), 2 unchanged since the build of 2026-12-28 14:03') "the line for the log: $($change.Summary)"

    Write-Host 'Two drivers of one name'
    $twoBefore = [pscustomobject]@{ Path = 'x'; Time = [datetime]'2026-12-01'; Rows = @(ConvertTo-DATDellReportRow -Rows @((New-Driver 'Video' 'Example GPU Driver' 'GPU01' '1.0'), (New-Driver 'Video' 'Example GPU Driver' 'GPU02' '5.0'))) }
    $twoNow = @((New-Driver 'Video' 'Example GPU Driver' 'GPU02' '5.0'), (New-Driver 'Video' 'Example GPU Driver' 'GPU03' '1.1'), (New-Driver 'Video' 'Example GPU Driver' 'GPU04' '9.0'))
    $two = Add-DATDellReportChange -Rows $twoNow -Model 'M' -Previous $twoBefore
    Assert-That ((@($twoNow | ForEach-Object { "$($_.Included_Id)=$($_.Change):$($_.Previous_Id)" }) -join ' ') -eq 'GPU02=Unchanged:GPU02 GPU03=Upgraded:GPU01 GPU04=New:') 'the same release ID is matched first, and each previous driver is used once'
    $again = Add-DATDellReportChange -Rows $twoNow -Model 'M' -Previous ([pscustomobject]@{ Path = 'x'; Time = [datetime]'2026-12-01'; Rows = @() })
    Assert-That ((@($twoNow | ForEach-Object { "$($_.Change):$($_.Previous_Id)" }) -join ' ') -eq 'New: New: New:' -and $again.Counts['New'] -eq 3) 'working the changes out again replaces the marks of the first time'

    Write-Host 'The CSV'
    $csvPath = Join-Path $dir 'Example 5000_Windows1124H2_20261231-090000.csv'
    $null = Export-DATDellDriverSourceReport -Rows $rows -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -Path $csvPath -Change $change
    $csv = @(Import-Csv -LiteralPath $csvPath)
    $audio = $csv | Where-Object Driver -eq 'Example Audio Driver'
    Assert-That ($audio.Change -eq 'Upgraded' -and $audio.Previous_Id -eq 'AAAA1' -and $audio.Previous_Version -eq '6.0.9954.2, A88' -and $audio.Included_Version -eq '6.0.10029.2, A17') 'a row has Change, Previous_Id and Previous_Version'
    $gone = $csv[-1]
    Assert-That ($csv.Count -eq $rows.Count + 1 -and $gone.Driver -eq 'Example WWAN Driver' -and $gone.Included -eq 'No' -and $gone.Change -eq 'Removed' -and $gone.Previous_Id -eq 'MMMM1' -and $gone.Result -eq 'Removed since the previous build') 'a removed driver has a row of its own, last, not included'
    Set-Content -LiteralPath ($csvPath -replace '\.csv$', '_HardwareIds.csv') -Value '"HardwareId"' -Encoding UTF8
    $next = @($rows | ForEach-Object { $_.PSObject.Copy() })
    $third = Add-DATDellReportChange -Rows $next -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2'
    $counts3 = @($third.Counts.Keys | Where-Object { $third.Counts[$_] } | ForEach-Object { "$_=$($third.Counts[$_])" }) -join ' '
    Assert-That ($third.PreviousPath -eq $csvPath -and $counts3 -eq 'Unchanged=11' -and @($third.RemovedRows).Count -eq 0 -and $third.Summary -like 'no driver changed, 11 unchanged since*') "the same build again: nothing changed, and a removed row of the previous report is not removed again ($counts3)"

    Write-Host 'The HTML'
    $html = ConvertTo-DATDellReportHtml -Rows $rows -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -Change $change
    $rowOf = { param($driver) [regex]::Match($html, '<tr class="([^"]*)"><td>[^<]*</td><td>' + [regex]::Escape([System.Net.WebUtility]::HtmlEncode($driver)) + '(?:(?!</tr>)[\s\S])*</tr>') }
    $audioRow = & $rowOf 'Example Audio Driver'
    Assert-That ($audioRow.Value -like '*<span class="chg up" title="Previous build: AAAA1 6.0.9954.2, A88">&#9650; Upgraded <small>was AAAA1 6.0.9954.2, A88</small></span>*' -and $audioRow.Groups[1].Value -notmatch 'unch') 'an upgraded row has the mark with the previous release and version, as text and as a tooltip'
    Assert-That ((& $rowOf 'Example Wi-Fi Driver').Value -like '*class="chg down"*&#9660; Downgraded*' -and (& $rowOf 'Example <IR> Camera & Driver').Value -like '*<span class="chg new" title="">+ New</span>*') 'downgraded and new have their own marks'
    Assert-That ((& $rowOf 'Example Bluetooth Driver').Value -like '*class="chg other" title="The same version under a new release ID. Previous build: BBBB1 23.60.0.1"*Re-released*') 're-released says it is the same version under a new release ID'
    $storageRow = & $rowOf 'Example Rapid Storage Driver'
    $oldRow = & $rowOf 'Example Old Graphics Driver'
    Assert-That ($storageRow.Value -like '*<small class="chg">= unchanged</small>*') 'an unchanged row is marked quietly'
    Assert-That ("$($storageRow.Groups[1].Value)" -like '*unch*' -and "$($oldRow.Groups[1].Value)" -like '*unch*') "the filter hides it and the rows without a change (classes '$($storageRow.Groups[1].Value)' and '$($oldRow.Groups[1].Value)')"
    Assert-That ((& $rowOf 'Example Watchdog Driver').Value -like '*<b>Not packaged</b><span class="chg down"*Removed <small>was WWWW1 1.0.0.7</small>*') 'a row left out now says removed'
    Assert-That ($html -like '*<h2>Changes since the previous build</h2>*Compared with the build of 2026-12-28 14:03 (Example 5000_Windows1124H2_20261228-140300.csv)*') 'the summary names the build it compares with'
    Assert-That ($html -like '*<span class="chg new">+ 1 new</span> <span class="chg up">&#9650; 5 upgraded</span> <span class="chg down">&#9660; 1 downgraded</span>*2 removed</span> <span class="info">2 unchanged</span>*') 'with the counts of each kind'
    Assert-That ($html -like '*<li><b>Upgraded:</b> Audio, Chipset, Video, Docks/Stands, Input</li>*' -and $html -like '*<li><b>Downgraded:</b> Network</li>*') 'and the categories of each kind'
    Assert-That ($html -like '*No longer in the package and in no source of this build:*<li>Modem: Example WWAN Driver <small>was MMMM1 2.2.4</small></li>*') 'the removed driver is listed apart, with what the previous build had'
    Assert-That ($html -like '*<input type="checkbox" id="chg"> <label for="chg">Only rows that changed since the previous build</label>*' -and $html -like '*#chg:checked ~ .wrap tr.unch { display: none; }*') 'a filter shows only the changed rows, without script'
    Assert-That ($html -notlike '*<IR>*' -and $html -notmatch '(?i)(src|href)\s*=\s*["'']?https?:') 'every text is encoded and the page fetches nothing'
    $same = ConvertTo-DATDellReportHtml -Rows $next -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -Change $third
    Assert-That ($same -like '*<p class="chgsum">No driver changed. <span class="info">11 unchanged</span></p>*' -and $same -notlike '*chglist*<li>*') 'a build with the same drivers says no driver changed'
    $htmlPath = Export-DATDellDriverSourceHtml -Rows $rows -Model 'Example 5000' -WindowsVersion 'Windows 11 24H2' -CsvPath $csvPath -Change $change
    Assert-That ($htmlPath -and (Get-Content -LiteralPath $htmlPath -Raw) -like '*Changes since the previous build*') 'the file the build writes has the changes'
    if ($ExamplePath) { Copy-Item -LiteralPath $htmlPath -Destination $ExamplePath -Force; Write-Host "  example written to $ExamplePath" }

    Write-Host 'In the build'
    $text = Get-Content -LiteralPath $psm1 -Raw
    $build = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-DATDellLatestDriverPackage' }, $true).Extent.Text
    $at = { param($t) $build.IndexOf($t) }
    Assert-That (([regex]::Matches($build, 'Add-DATDellReportChange -Rows \$merge\.Rows')).Count -eq 1 -and $build -match 'Add-DATDellReportChange[^\r\n]*-ExcludePath \$reportPath' -and (& $at 'Add-DATDellReportChange') -gt (& $at 'Add-DATDellReportHardwareId')) 'the changes are worked out once, after the extraction, when the rows are what the package got, and without this run''s own report'
    Assert-That (([regex]::Matches($build, '-Change \$reportChange')).Count -eq 2) 'and passed to the CSV and the HTML written after the extraction'
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host "$script:failed test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All passed'
