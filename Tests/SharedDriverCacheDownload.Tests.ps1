<#
    Tests for the shared driver cache in the download step of a Latest Drivers build. The real
    Invoke-DATDellLatestDriverPackage runs for two models that share one DUP, with the real
    downloader (Invoke-DATConcurrentDriverDownload) and the real hash check, against a made-up Dell
    catalog and a local folder in place of Dell's server: Invoke-DATContentDownload is replaced by a
    function that copies from that folder and counts what it was asked for. Checked: a DUP two
    models share is downloaded once and both get it, a damaged file in the cache is found and
    downloaded again, the cleanup removes only what no model uses, emptying the temp folder leaves
    the cache, a model that has not been built for the retention time stops counting while a
    build that ends early as unchanged still counts, a size limit removes the DUPs used longest
    ago and never the build's own, two processes at once do not damage it, and with the setting
    off nothing changes.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\SharedDriverCacheDownload.Tests.ps1
    With -BaselineModule <path to another DriverAutomationToolCore.psm1>, for example upstream's,
    the build with the setting off is also run with that module, and the files and the log of the
    two are compared.
    Nothing is downloaded and no real driver is used. The build runs as Download Only with
    extraction, which ends after the manifest: the WIM itself is not created here.
#>
param ([string]$BaselineModule, [string]$Module, [string]$OffRun, [string]$Worker)
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
if ($Module) { $psm1 = $Module }

# Every function of the module, without its top-level code, then the stand-ins below on top
$tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
foreach ($f in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { . ([scriptblock]::Create($f.Extent.Text)) }

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}

# -- Stand-ins for the tool around the download step --
$global:TestLog = [System.Collections.Generic.List[string]]::new()
$global:TestFetched = @{}
$global:TestCorrupt = $null
$global:TestRegistry = [pscustomobject]@{ RunningState = '' }
$global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationTool'
$global:DATDriverPackExplorerRun = $false
$global:ScriptRelease = 'test'
# The downloader looks for curl under SystemRoot, which PowerShell 7 outside Windows does not have
if (-not $env:SystemRoot) { $env:SystemRoot = [IO.Path]::GetTempPath() }
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $global:TestLog.Add("$Severity $Value") }
# The settings: the test's own values in place of the registry
function Get-ItemProperty {
    param($Path, $Name, $ErrorAction)
    if ("$Path" -eq $global:RegPath) { return $global:TestRegistry }
    Microsoft.PowerShell.Management\Get-ItemProperty @PSBoundParameters
}
function Set-DATRegistryValue { param($Name, $Value, $Type) }
function Test-DATBuildAbortRequested { param($State) $false }
function Test-DATHttpClientEngineSelected { $true }
function Get-DATLatestDriverConcurrency { 1 }
function Get-DATLatestDriverCadence { 'Off' }
function Get-DATWebRequestProxy { @{} }
function Get-DATDefaultDataDirectory { Join-Path $global:TestRoot 'Data' }
function Test-DATLongPathsEnabled { $true }
function Get-DATEffectiveWimEngine { 'wimlib' }
function Wait-DATBuildPause { param($Checkpoint) $false }
function Invoke-DATDownloadDefenderScan { param($Paths, $ScanOnlyPaths, $OEM, $Model, $OS, $Kind, $CleanupPaths, [switch]$Append) }
function Invoke-DATSecurityScanStep { param($Path, $OEM, $Model, $OS, $Kind, $DownloadPaths, $WorkDirectory) }
function Send-DATDriverManifest { param($OEM, $Model, $OS, $Platform) }
function Get-DATDriverPackProblem { param($DriverFolder, $FilePath, $OEM, $Model, $ExtractionFailure) $null }
function Get-DATFileCountExtended { param($Path) @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue).Count }
function Set-DATDriverPackExplorerStatus { param($Message) }
function Publish-DATDriverPackExplorerRow { param($Root, $Path, $OEM, $Components, $Label) }
function Add-DATDriverDownloadFailure { param($OEM, $Model, $Driver, $Reason) $global:TestLog.Add("FAILURE ${Driver}: $Reason") }

# Dell's server: a local folder. The downloader asks for a URL and gets the file of that name.
function Invoke-DATContentDownload {
    param($DownloadURL, $DownloadDestination, [switch]$ResumePartial)
    $leaf = ("$DownloadURL" -split '/')[-1]
    $global:TestFetched[$leaf] = 1 + [int]$global:TestFetched[$leaf]
    if ($leaf -eq $global:TestCorrupt) { Set-Content -LiteralPath (Join-Path $DownloadDestination $leaf) -Value 'not what the catalog says' -Encoding ASCII; return }
    Copy-Item -LiteralPath (Join-Path $global:TestSource $leaf) -Destination (Join-Path $DownloadDestination $leaf) -Force
}
# Dell's catalog: $global:TestCatalog has, per system ID, the model name and its DUPs
function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec) Set-Content -LiteralPath $OutFile -Value 'cab' }
function expand.exe {
    $target = @($args | Where-Object { Test-Path -LiteralPath "$_" -PathType Container })[0]
    if ("$($args[0])" -like '*CatalogIndexPC.cab') {
        $groups = foreach ($id in $global:TestCatalog.Keys) {
            "<GroupManifest><SupportedSystems><Brand><Model systemID='$id'><Display>$($global:TestCatalog[$id].Model)</Display></Model></Brand></SupportedSystems><ManifestInformation path='FOLDER/slice_$id.cab'/></GroupManifest>"
        }
        Set-Content -LiteralPath (Join-Path $target 'CatalogIndexPC.xml') -Value "<ManifestIndex>$($groups -join '')</ManifestIndex>"
    } else {
        $id = [IO.Path]::GetFileNameWithoutExtension("$($args[0])") -replace '^slice_', ''
        $components = foreach ($dup in $global:TestCatalog[$id].Dups) {
            $file = "$($dup.Name -replace ' ', '-')_$($dup.Id)_WIN64_$($dup.Version)_A01.EXE"
            $hash = (Get-FileHash -LiteralPath (Join-Path $global:TestSource $file) -Algorithm SHA256).Hash
            "<SoftwareComponent releaseID='$($dup.Id)' vendorVersion='$($dup.Version)' dellVersion='A01' releaseDate='$($dup.Date)' path='FOLDER1/$file'><Name><Display>$($dup.Name)</Display></Name><ComponentType value='DRVR'/><Category value='XX'><Display>$($dup.Category)</Display></Category>" +
            "<SupportedOperatingSystems><OperatingSystem osCode='W21H4' osArch='x64'/></SupportedOperatingSystems><SupportedSystems><Brand><Model systemID='$id'/></Brand></SupportedSystems><Cryptography><Hash algorithm='SHA256'>$hash</Hash></Cryptography></SoftwareComponent>"
        }
        Set-Content -LiteralPath (Join-Path $target "slice_$id.xml") -Value "<Manifest>$($components -join '')</Manifest>"
    }
}
# A DUP "extracts" to one made-up INF file that says which DUP it came from
function Invoke-DATLatestDriverExtract {
    param([string]$OEM, [string]$PackagePath, [string]$Destination, [string]$ArgumentTemplate, [string]$LogPath, [switch]$SevenZipFallback)
    New-Item -Path $Destination -ItemType Directory -Force | Out-Null
    $content = Get-Content -LiteralPath $PackagePath -Raw
    Set-Content -LiteralPath (Join-Path $Destination 'driver.inf') -Encoding ASCII -Value @('[Version]', 'Signature="$Windows NT$"', 'Class=System', 'Provider=Contoso', 'DriverVer=01/02/2026,1.0.0.1',
        '[Manufacturer]', 'Contoso=Models,NTamd64', '[Models.NTamd64]', "Device = Install, PCI\VEN_1234&DEV_0001 ; $($content.Trim())")
    [pscustomobject]@{ Classification = 'Driver'; InfCount = 1; FileCount = 1; ExitCode = 0; Reason = 'test'; UsedFallback = $false; FallbackMethod = '' }
}

function New-TestDup([string]$Name, [string]$Id, [string]$Version = '1.0.0.0', [string]$Date = 'December 1, 2026', [string]$Category = 'Chipset') {
    $file = "$($Name -replace ' ', '-')_${Id}_WIN64_${Version}_A01.EXE"
    Set-Content -LiteralPath (Join-Path $global:TestSource $file) -Value ("DUP $Id $Version " + ('x' * 2000)) -Encoding ASCII
    [pscustomobject]@{ Name = $Name; Id = $Id; Version = $Version; Date = $Date; Category = $Category; File = $file }
}
function Get-RelativeFiles([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return @() }
    $full = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/')
    @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($full.Length).TrimStart('\', '/') -replace '\\', '/' } | Sort-Object)
}
# JSON with the properties in name order: the tool's manifests are hashtables, saved in any order
function ConvertTo-SortedJson($Value) {
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $sorted = [ordered]@{}
        foreach ($name in ($Value.PSObject.Properties.Name | Sort-Object)) { $sorted[$name] = ConvertTo-SortedJson $Value.$name }
        return '{' + (($sorted.Keys | ForEach-Object { "`"$_`":$($sorted[$_])" }) -join ',') + '}'
    }
    if ($Value -is [array]) { return '[' + (($Value | ForEach-Object { ConvertTo-SortedJson $_ }) -join ',') + ']' }
    return ($Value | ConvertTo-Json -Compress)
}
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Set-TestFolders([string]$Root) {
    $global:TestRoot = $Root
    $global:TestSource = Join-Path $Root 'DellServer'
    $global:TempDirectory = Join-Path (Join-Path $Root 'Data') 'Temp'
    $global:SettingsDirectory = Join-Path (Join-Path $Root 'Data') 'Settings'
    $global:DataDirectory = Join-Path $Root 'Data'
    $global:LogDirectory = Join-Path $Root 'Logs'
    foreach ($d in $global:TestSource, $global:TempDirectory, $global:SettingsDirectory, $global:LogDirectory) { New-Item -Path $d -ItemType Directory -Force | Out-Null }
}
# One Dell Latest Drivers build of a model. Returns the log of that build.
function Invoke-TestBuild([string]$SystemId, [switch]$NoForce) {
    $model = $global:TestCatalog[$SystemId].Model
    $out = Join-Path (Join-Path $global:TestRoot 'Out') $SystemId
    New-Item -Path $out -ItemType Directory -Force | Out-Null
    $global:TestLog.Clear()
    $null = Invoke-DATDellLatestDriverPackage -Model $model -SystemSKU $SystemId -WindowsVersion 'Windows 11' -WindowsBuild '26H2' -Architecture 'x64' `
        -TempDirectory $global:TempDirectory -DownloadDestination $out -RunningMode 'Download Only' -ForceRebuild:(-not $NoForce)
    @($global:TestLog)
}
function Get-DupFolder([string]$SystemId) {
    Join-Path (Join-Path (Join-Path (Join-Path (Join-Path $global:TempDirectory 'DellLatest') ($global:TestCatalog[$SystemId].Model)) 'Windows11') '26H2') 'DUPs'
}

# -- Worker (a process of its own): stores, takes and cleans the same cache files over and over --
if ($Worker) {
    Set-TestFolders $Worker
    $global:TestRegistry = [pscustomobject]@{ RunningState = ''; SharedDriverCache = 1 }
    $model = "worker-$PID"
    $folder = Join-Path $global:TempDirectory $model
    New-Item -Path $folder -ItemType Directory -Force | Out-Null
    $names = @(Get-ChildItem -LiteralPath $global:TestSource -File | ForEach-Object { $_.Name })
    for ($round = 0; $round -lt 15; $round++) {
        # Every other round the model uses only the first file, so the cleanup has something to remove
        $use = if ($round % 2) { @($names[0]) } else { $names }
        $items = @($use | ForEach-Object { [pscustomobject]@{ Url = "https://dell.test/$_"; FileName = $_; Name = $_; CacheKey = (Get-DATSharedDriverCacheKey -OEM 'Dell' -FileName $_)
            Hash = (Get-FileHash -LiteralPath (Join-Path $global:TestSource $_) -Algorithm SHA256).Hash; HashAlgorithm = 'SHA256' } })
        Get-ChildItem -LiteralPath $folder -File | Remove-Item -Force
        $got = @(Invoke-DATSharedDriverCacheDownload -Items $items -DestinationDirectory $folder -OEM 'Dell' -Model $model -ModelKey $model -TempDirectory $global:TempDirectory)
        foreach ($it in $items) {
            if ($got -notcontains $it.FileName) { Write-Host "worker: $($it.FileName) missing in round $round"; exit 1 }
            if ((Get-Sha (Join-Path $folder $it.FileName)) -ne $it.Hash) { Write-Host "worker: $($it.FileName) damaged in round $round"; exit 1 }
        }
        $null = Save-DATSharedDriverCacheFile -Items $items -SourceDirectory $folder -OEM 'Dell' -TempDirectory $global:TempDirectory
    }
    # What the cache could not do while the other processes held a file: for the test's output
    $global:TestLog | Where-Object { $_ -notmatch '^1 ' } | ForEach-Object { Write-Host "worker ${PID}: $_" }
    exit 0
}

# -- The build with the setting off, in a process of its own: files and log go to a JSON file --
function Invoke-OffRun([string]$Root, $Setting) {
    Set-TestFolders $Root
    $global:TestRegistry = if ($null -eq $Setting) { [pscustomobject]@{ RunningState = '' } } else { [pscustomobject]@{ RunningState = ''; SharedDriverCache = $Setting } }
    $global:TestCatalog = [ordered]@{
        '0CB0' = @{ Model = 'Latitude 5550'; Dups = @((New-TestDup 'NVIDIA Graphics Driver' 'SHAR1' -Category 'Video'), (New-TestDup 'Realtek Audio Driver' 'AUD01' -Category 'Audio')) }
        '0CB1' = @{ Model = 'Precision 3591'; Dups = @((New-TestDup 'NVIDIA Graphics Driver' 'SHAR1' -Category 'Video'), (New-TestDup 'Intel Chipset Driver' 'CHP01')) }
    }
    $log = @(Invoke-TestBuild '0CB0') + @(Invoke-TestBuild '0CB1')
    $rootFull = (Get-Item -LiteralPath $Root).FullName
    $normal = { param($text) (("$text".Replace($rootFull, '<root>')) -replace '\d{4}-\d\d-\d\dT[0-9:.+\-]+Z?', '<time>') -replace '\\', '/' }
    $files = [ordered]@{}
    foreach ($rel in (Get-RelativeFiles $Root)) {
        $path = Join-Path $Root $rel
        $files[$rel] = if ($rel -like '*.json') { ConvertTo-SortedJson (& $normal (Get-Content -LiteralPath $path -Raw) | ConvertFrom-Json) } else { Get-Sha $path }
    }
    $fetched = [ordered]@{}
    foreach ($name in ($global:TestFetched.Keys | Sort-Object)) { $fetched[$name] = $global:TestFetched[$name] }
    [pscustomobject]@{ Log = @($log | ForEach-Object { & $normal $_ }); Files = $files; Fetched = $fetched }
}
if ($OffRun) {
    $setting = if ([string]::IsNullOrEmpty($env:DAT_TEST_SETTING)) { $null } else { [int]$env:DAT_TEST_SETTING }
    $result = Invoke-OffRun (Join-Path $OffRun 'run') $setting
    Set-Content -LiteralPath (Join-Path $OffRun 'result.json') -Value ($result | ConvertTo-Json -Depth 6) -Encoding UTF8
    exit 0
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("dat-sharedcache-" + [guid]::NewGuid())
Set-TestFolders (Join-Path $testRoot 'main')
$shell = (Get-Process -Id $PID).Path
$cacheRoot = Join-Path $global:DataDirectory 'DriverCache'
$cacheDell = Join-Path $cacheRoot 'Dell'
# Can this file system hard-link? Then the cache must have used a hard link, not a copy.
$canLink = $true
try { Set-Content -LiteralPath (Join-Path $testRoot 'probe') -Value 'x'; $null = New-Item -ItemType HardLink -Path (Join-Path $testRoot 'probe2') -Value (Join-Path $testRoot 'probe') -ErrorAction Stop } catch { $canLink = $false }
$how = if ($canLink) { 'hard link' } else { 'copy' }

try {
    $shared = New-TestDup 'NVIDIA Graphics Driver' 'SHAR1' -Category 'Video'
    $audio = New-TestDup 'Realtek Audio Driver' 'AUD01' -Category 'Audio'
    $chipset = New-TestDup 'Intel Chipset Driver' 'CHP01'
    $global:TestCatalog = [ordered]@{
        '0CB0' = @{ Model = 'Latitude 5550'; Dups = @($shared, $audio) }
        '0CB1' = @{ Model = 'Precision 3591'; Dups = @($shared, $chipset) }
    }
    $global:TestRegistry = [pscustomobject]@{ RunningState = ''; SharedDriverCache = 1 }

    Write-Host 'A DUP two models share is downloaded once'
    $log = Invoke-TestBuild '0CB0'
    Assert-That ($global:TestFetched[$shared.File] -eq 1 -and $global:TestFetched[$audio.File] -eq 1) 'first model: both DUPs are downloaded'
    Assert-That (($log -join "`n") -match 'Shared driver cache: 0 of 2 driver file\(s\) taken from the cache, 2 to download') 'first model: the log says nothing came from the cache'
    Assert-That ((Get-RelativeFiles $cacheDell | Where-Object { $_ -like '*.EXE' }).Count -eq 2) 'first model: both DUPs are stored in the cache'
    Assert-That (Test-Path -LiteralPath (Join-Path (Join-Path $cacheDell 'SHAR1') $shared.File)) 'the cache file is <cache>\Dell\<release ID>\<file name>'
    Assert-That (-not ((Get-Item -LiteralPath $cacheRoot).FullName.StartsWith((Get-Item -LiteralPath $global:TempDirectory).FullName))) 'the cache is not inside the temp folder'
    $log = Invoke-TestBuild '0CB1'
    Assert-That ($global:TestFetched[$shared.File] -eq 1) 'second model: the shared DUP is not downloaded again'
    Assert-That ($global:TestFetched[$chipset.File] -eq 1) 'second model: its own DUP is downloaded'
    Assert-That (($log -join "`n") -match "$([regex]::Escape($shared.File)) taken from the cache \($how\)") "second model: the log says the shared DUP came from the cache ($how)"
    foreach ($id in '0CB0', '0CB1') {
        $inModel = Join-Path (Get-DupFolder $id) $shared.File
        Assert-That ((Test-Path -LiteralPath $inModel) -and (Get-Sha $inModel) -eq (Get-Sha (Join-Path $global:TestSource $shared.File))) "$($global:TestCatalog[$id].Model) has the shared DUP, intact"
        $inf = Get-ChildItem -LiteralPath (Join-Path (Join-Path (Join-Path $global:TestRoot 'Out') $id) 'Extracted') -Recurse -Filter 'driver.inf' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'DUP SHAR1' }
        Assert-That (@($inf).Count -eq 1) "$($global:TestCatalog[$id].Model): the package has the shared DUP's driver"
    }
    if ($canLink) {
        $linkType = (Get-Item -LiteralPath (Join-Path (Get-DupFolder '0CB1') $shared.File)).LinkType
        Assert-That ($linkType -eq 'HardLink') 'the DUP in the model''s folder is a hard link to the cache file'
    }
    Assert-That (-not ($log -match '^3 |^FAILURE')) 'no error in the log'

    Write-Host 'A damaged file in the cache is found and downloaded again'
    $cached = Join-Path (Join-Path $cacheDell 'SHAR1') $shared.File
    Remove-Item -LiteralPath $cached -Force
    Set-Content -LiteralPath $cached -Value 'damaged' -Encoding ASCII
    $log = Invoke-TestBuild '0CB1'
    Assert-That (($log -join "`n") -match 'failed its integrity check and was removed from the cache') 'the log says the file failed its check'
    Assert-That ($global:TestFetched[$shared.File] -eq 2) 'the damaged DUP is downloaded again'
    Assert-That ($global:TestFetched[$chipset.File] -eq 1) 'the intact DUP is not'
    Assert-That ((Get-Sha $cached) -eq (Get-Sha (Join-Path $global:TestSource $shared.File))) 'the cache holds the right file again'
    Assert-That (@(Get-ChildItem -LiteralPath (Join-Path (Join-Path (Join-Path $global:TestRoot 'Out') '0CB1') 'Extracted') -Recurse -Filter 'driver.inf' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 'damaged' }).Count -eq 0) 'the damaged file was not used'

    Write-Host 'A file that changes on the way from the server is not stored'
    $bluetooth = New-TestDup 'Intel Bluetooth Driver' 'BTH01'
    $global:TestCatalog['0CB1'].Dups = @($shared, $chipset, $bluetooth)
    $global:TestCorrupt = $bluetooth.File
    $log = Invoke-TestBuild '0CB1'
    $global:TestCorrupt = $null
    Assert-That (($log -join "`n") -match 'Hash mismatch \(SHA256\) for Intel-Bluetooth-Driver_BTH01') 'the build''s own check refuses the file, as without the cache'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path $cacheDell 'BTH01') $bluetooth.File))) 'the file is not in the cache'
    $global:TestCatalog['0CB1'].Dups = @($shared, $chipset)
    $null = Invoke-TestBuild '0CB1'

    Write-Host 'The cleanup removes only what no model uses'
    $audioNew = New-TestDup 'Realtek Audio Driver' 'AUD02' -Version '2.0.0.0' -Date 'December 20, 2026' -Category 'Audio'
    $global:TestCatalog['0CB0'].Dups = @($shared, $audioNew)
    $log = Invoke-TestBuild '0CB0'
    $inCache = @(Get-RelativeFiles $cacheDell | Where-Object { $_ -like '*.EXE' })
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $cacheDell 'AUD01'))) 'the DUP the model no longer uses is gone, with its folder'
    Assert-That ($inCache -contains "AUD02/$($audioNew.File)") 'the DUP that replaced it is there'
    Assert-That ($inCache -contains "SHAR1/$($shared.File)" -and $inCache -contains "CHP01/$($chipset.File)") 'the DUPs the other model uses are still there'
    Assert-That ($inCache.Count -eq 3) 'nothing else is in the cache'
    Assert-That (($log -join "`n") -match 'removed 1 file\(s\) no model uses any more \(AUD01/') 'the log says what was removed'
    Assert-That (@(Get-ChildItem -LiteralPath $cacheDell -Recurse -File -Force -Filter '*.tmp').Count -eq 0) 'no temporary file is left in the cache'

    Write-Host 'Emptying the temp folder leaves the cache'
    Get-ChildItem -LiteralPath $global:TempDirectory -Force | Remove-Item -Recurse -Force
    $before = @{} + $global:TestFetched
    $log = Invoke-TestBuild '0CB1'
    Assert-That ($global:TestFetched[$shared.File] -eq $before[$shared.File] -and $global:TestFetched[$chipset.File] -eq $before[$chipset.File]) 'after the temp folder is emptied the model is built without any download'
    Assert-That (($log -join "`n") -match 'Shared driver cache: 2 of 2 driver file\(s\) taken from the cache, 0 to download') 'the log says both DUPs came from the cache'
    Assert-That (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $global:TestRoot 'Out') '0CB1') 'Extracted') 'DATDriverManifest.json')) 'and the package is built'

    Write-Host 'A model that has not been built for the retention time no longer counts'
    $null = Invoke-TestBuild '0CB0'
    $listOf = { param($id) Get-DATSharedDriverCacheReferencePath -Root $cacheRoot -OEM 'Dell' -ModelKey (Get-DATDellLatestManifestKey -Model $global:TestCatalog[$id].Model -OSVersion 'Windows 11' -Build '26H2' -Architecture 'x64') }
    function Set-ListAge([string]$Id, [double]$Days) {
        $path = & $listOf $Id
        $list = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        Set-Content -LiteralPath $path -Encoding UTF8 -Value ([ordered]@{ model = "$($list.model)"; updated = (Get-Date).AddDays(-$Days).ToString('o'); files = @($list.files | ForEach-Object { "$_" }) } | ConvertTo-Json -Depth 4)
    }
    $dupsInCache = { @(Get-RelativeFiles $cacheDell | Where-Object { $_ -like '*.EXE' }) }
    Assert-That ((Test-Path -LiteralPath (& $listOf '0CB0')) -and (& $dupsInCache).Count -eq 3) 'both models have a list, and the cache has their three DUPs'
    Set-ListAge '0CB0' 89
    $null = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 3) 'the other model was built 89 days ago: its DUP stays (90 days by default)'
    Set-ListAge '0CB0' 100
    $before = @{} + $global:TestFetched
    # Download Only counts a package as still there when its folder holds a file
    Set-Content -LiteralPath (Join-Path (Join-Path (Join-Path $global:TestRoot 'Out') '0CB0') 'package.txt') -Value 'the package of the last build' -Encoding ASCII
    $log = Invoke-TestBuild '0CB0' -NoForce
    Assert-That (($log -join "`n") -match 'Latest driver set unchanged since last build for Latitude 5550') 'a build of that model ends early: its driver set is unchanged'
    Assert-That ($global:TestFetched[$audioNew.File] -eq $before[$audioNew.File]) 'and downloads nothing'
    $null = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 3 -and (Test-Path -LiteralPath (& $listOf '0CB0'))) 'but it marked the list as used, so the model still counts and its DUP stays'
    Set-ListAge '0CB0' 100
    $log = Invoke-TestBuild '0CB1'
    $inCache = & $dupsInCache
    Assert-That (($log -join "`n") -match 'Latitude 5550.* has not been built for 100 days \(the limit is 90\)') 'not built for 100 days: the log says the model no longer counts'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $cacheDell 'AUD02')) -and $inCache.Count -eq 2) 'the DUP only that model used is removed from the cache'
    Assert-That ($inCache -contains "SHAR1/$($shared.File)" -and $inCache -contains "CHP01/$($chipset.File)") 'the DUP both used and the built model''s own DUP stay'
    Assert-That (-not (Test-Path -LiteralPath (& $listOf '0CB0'))) 'the expired list is removed'
    $inModel = Join-Path (Get-DupFolder '0CB0') $audioNew.File
    Assert-That ((Test-Path -LiteralPath $inModel) -and (Get-Sha $inModel) -eq (Get-Sha (Join-Path $global:TestSource $audioNew.File))) 'the file in the old model''s own folder is untouched'
    $before = @{} + $global:TestFetched
    $log = Invoke-TestBuild '0CB0'
    Assert-That ($global:TestFetched[$audioNew.File] -eq $before[$audioNew.File] + 1 -and $global:TestFetched[$shared.File] -eq $before[$shared.File]) 'when the old model is built again, only the removed DUP is downloaded again'
    Assert-That ((& $dupsInCache).Count -eq 3 -and (Test-Path -LiteralPath (& $listOf '0CB0'))) 'and the model counts again'
    $global:TestRegistry = [pscustomobject]@{ RunningState = ''; SharedDriverCache = 1; SharedDriverCacheRetentionDays = 30 }
    Set-ListAge '0CB0' 40
    $null = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 2 -and -not (Test-Path -LiteralPath (Join-Path $cacheDell 'AUD02'))) 'the setting 30 days: a model not built for 40 days no longer counts'
    $global:TestRegistry = [pscustomobject]@{ RunningState = ''; SharedDriverCache = 1; SharedDriverCacheRetentionDays = 0 }
    $null = Invoke-TestBuild '0CB0'
    Set-ListAge '0CB0' 4000
    $null = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 3) 'the setting 0: a model counts however long ago it was built'
    $global:TestRegistry = [pscustomobject]@{ RunningState = ''; SharedDriverCache = 1 }

    Write-Host 'A size limit: the DUPs used longest ago are removed when the cache is above it'
    $realMaxSize = ${function:Get-DATSharedDriverCacheMaxSizeGB}
    # The setting is in whole GB and the test's DUPs are 2 kB each, so the limit is given in bytes here
    function Get-DATSharedDriverCacheMaxSizeGB { $global:TestMaxBytes / 1GB }
    $dupBytes = (Get-Item -LiteralPath (Join-Path $global:TestSource $shared.File)).Length
    $manifestOf = { param($id) Join-Path (Join-Path (Join-Path (Join-Path $global:TestRoot 'Out') $id) 'Extracted') 'DATDriverManifest.json' }
    $global:TestMaxBytes = 0
    $null = Invoke-TestBuild '0CB0'
    $log = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 3 -and -not ($log -match 'size limit')) 'no limit: the cache holds the three DUPs of the two models, and the log does not mention a limit'
    $global:TestMaxBytes = [int]($dupBytes * 2.5)
    Set-ListAge '0CB0' 5
    $before = @{} + $global:TestFetched
    $log = Invoke-TestBuild '0CB1'
    $inCache = & $dupsInCache
    Assert-That ($inCache.Count -eq 2 -and $inCache -contains "SHAR1/$($shared.File)" -and $inCache -contains "CHP01/$($chipset.File)") 'a limit that holds two of the three DUPs: the DUP only the other model uses, built 5 days ago, is removed; the DUP both use and the built model''s own stay'
    Assert-That (($log -join "`n") -match "above the size limit of .* removed the 1 file\(s\) used longest ago, .* \(Dell/AUD02/$([regex]::Escape($audioNew.File))\)") 'the log says which file was removed and why'
    if ($canLink) { Assert-That (($log -join "`n") -match 'is still on the disk through hard links in the models'' download folders') 'and that its space is still held by the hard link in the other model''s folder' }
    $inModel = Join-Path (Get-DupFolder '0CB0') $audioNew.File
    Assert-That ((Test-Path -LiteralPath $inModel) -and (Get-Sha $inModel) -eq (Get-Sha (Join-Path $global:TestSource $audioNew.File)) -and (Test-Path -LiteralPath (& $listOf '0CB0'))) 'the file in the other model''s own folder is intact, and the model still has its list'
    Assert-That ($global:TestFetched[$shared.File] -eq $before[$shared.File] -and $global:TestFetched[$chipset.File] -eq $before[$chipset.File] -and (Test-Path -LiteralPath (& $manifestOf '0CB1')) -and -not ($log -match '^3 |^FAILURE')) 'the build itself took both its DUPs from the cache and built its package, without an error'
    $before = @{} + $global:TestFetched
    $log = Invoke-TestBuild '0CB0'
    $inCache = & $dupsInCache
    Assert-That ($inCache.Count -eq 2 -and $inCache -contains "SHAR1/$($shared.File)" -and $inCache -contains "AUD02/$($audioNew.File)") 'when the other model is built, its DUP is stored again and the first model''s own DUP, now the oldest, is removed'
    Assert-That ($global:TestFetched[$shared.File] -eq $before[$shared.File] -and (Test-Path -LiteralPath (& $manifestOf '0CB0')) -and -not ($log -match '^3 |^FAILURE')) 'the DUP both use is never downloaded again, and the package is built'
    $global:TestMaxBytes = [int]($dupBytes * 1.5)
    $log = Invoke-TestBuild '0CB1'
    $inCache = & $dupsInCache
    Assert-That ($inCache.Count -eq 2 -and $inCache -contains "SHAR1/$($shared.File)" -and $inCache -contains "CHP01/$($chipset.File)") 'a limit below what the model being built needs: its two DUPs stay in the cache during the build, the other model''s goes'
    Assert-That (($log -join "`n") -match '2 \[Cache\] Shared driver cache: .* is left, above the size limit of .* belongs to the model being built and is kept' -and (Test-Path -LiteralPath (& $manifestOf '0CB1')) -and -not ($log -match '^3 |^FAILURE')) 'the log warns that the cache is still above the limit, and the package is built'
    $global:TestMaxBytes = [int]($dupBytes / 2)
    Get-ChildItem -LiteralPath $global:TempDirectory -Force | Remove-Item -Recurse -Force
    $log = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 0 -and (($log -join "`n") -match "$([regex]::Escape($chipset.File)) \(.*\) is larger than the size limit of the cache \(.*\) -- it is not stored")) 'a limit smaller than one DUP: nothing is stored or left in the cache, and the log says so'
    Assert-That ((Test-Path -LiteralPath (Join-Path (Get-DupFolder '0CB1') $shared.File)) -and (Test-Path -LiteralPath (& $manifestOf '0CB1')) -and -not ($log -match '^3 |^FAILURE')) 'the build has its own files and builds the package all the same'
    $global:TestMaxBytes = 0
    $null = Invoke-TestBuild '0CB0'; $null = Invoke-TestBuild '0CB1'
    Assert-That ((& $dupsInCache).Count -eq 3) 'the limit taken away: the cache holds all three DUPs again'
    Set-Item -Path function:Get-DATSharedDriverCacheMaxSizeGB -Value $realMaxSize

    Write-Host 'Two processes at once do not damage the cache'
    $workerRoot = Join-Path $testRoot 'workers'
    Set-TestFolders $workerRoot
    $w1 = New-TestDup 'Worker Driver One' 'WRK01'; $w2 = New-TestDup 'Worker Driver Two' 'WRK02'; $w3 = New-TestDup 'Worker Driver Three' 'WRK03'
    $procs = @(1..3 | ForEach-Object {
        Start-Process -FilePath $shell -ArgumentList "-NoProfile -NonInteractive -File `"$PSCommandPath`" -Worker `"$workerRoot`" -Module `"$psm1`"" -PassThru `
            -RedirectStandardOutput (Join-Path $testRoot "worker$_.txt") -RedirectStandardError (Join-Path $testRoot "worker$_.err")
    })
    # Windows PowerShell only gives the exit code of a process whose handle was read before it ended
    $procs | ForEach-Object { $null = $_.Handle }
    $procs | ForEach-Object { $_.WaitForExit() }
    $workerOutput = (1..3 | ForEach-Object { Get-Content -LiteralPath (Join-Path $testRoot "worker$_.txt"), (Join-Path $testRoot "worker$_.err") -Raw }) -join ''
    Assert-That (@($procs | Where-Object { $_.ExitCode -ne 0 }).Count -eq 0) 'three processes: every file each of them got was intact, 15 rounds each'
    $workerCache = Join-Path (Join-Path (Join-Path $workerRoot 'Data') 'DriverCache') 'Dell'
    $bad = @(Get-ChildItem -LiteralPath $workerCache -Recurse -File -Force -Filter '*.EXE' | Where-Object { (Get-Sha $_.FullName) -ne (Get-Sha (Join-Path $global:TestSource $_.Name)) })
    Assert-That ($bad.Count -eq 0) 'every file left in the cache is intact'
    Assert-That (@(Get-ChildItem -LiteralPath $workerCache -Recurse -File -Force -Filter '*.tmp').Count -eq 0) 'no temporary file is left in the cache'
    if ($workerOutput.Trim()) { Write-Host "  note  what the workers logged:`n$workerOutput" }

    Write-Host 'Off by default: with the setting off or missing there is no cache'
    foreach ($setting in '', '0') {
        $offRoot = Join-Path $testRoot "off$setting"
        New-Item -Path $offRoot -ItemType Directory -Force | Out-Null
        $env:DAT_TEST_SETTING = $setting
        & $shell -NoProfile -NonInteractive -File $PSCommandPath -OffRun $offRoot -Module $psm1 | Out-Null
        $mine = Get-Content -LiteralPath (Join-Path $offRoot 'result.json') -Raw | ConvertFrom-Json
        $label = if ($setting -eq '') { 'setting missing' } else { 'setting 0' }
        Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $offRoot 'run') 'Data') 'DriverCache'))) "${label}: no DriverCache folder is made"
        Assert-That (-not ($mine.Log -match 'Shared driver cache')) "${label}: the log does not mention the cache"
        Assert-That (@($mine.Fetched.PSObject.Properties | Where-Object { $_.Name -like 'NVIDIA*' })[0].Value -eq 2) "${label}: the shared DUP is downloaded for each model, as before"
        if ($BaselineModule) {
            $baseRoot = Join-Path $testRoot "base$setting"
            New-Item -Path $baseRoot -ItemType Directory -Force | Out-Null
            & $shell -NoProfile -NonInteractive -File $PSCommandPath -OffRun $baseRoot -Module (Resolve-Path $BaselineModule).Path | Out-Null
            $base = Get-Content -LiteralPath (Join-Path $baseRoot 'result.json') -Raw | ConvertFrom-Json
            Assert-That ($mine.Log.Count -gt 20 -and (($mine.Log -join "`n") -ceq ($base.Log -join "`n"))) "${label}: the log is the baseline module's, line for line ($($mine.Log.Count) lines)"
            $mineFiles = ($mine.Files | ConvertTo-Json -Depth 4); $baseFiles = ($base.Files | ConvertTo-Json -Depth 4)
            Assert-That (@($mine.Files.PSObject.Properties).Count -gt 10 -and $mineFiles -ceq $baseFiles) "${label}: every file is the baseline module's, same names and contents ($(@($mine.Files.PSObject.Properties).Count) files)"
            Assert-That (($mine.Fetched | ConvertTo-Json) -ceq ($base.Fetched | ConvertTo-Json)) "${label}: the same downloads are made"
        }
    }
    $env:DAT_TEST_SETTING = $null
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host "$($script:failed) check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
