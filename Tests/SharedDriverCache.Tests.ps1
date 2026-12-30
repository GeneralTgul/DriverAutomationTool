<#
    Tests for the functions of the shared driver cache: the setting, where the cache is, the key of
    a file per OEM, the integrity check, hard link or copy, storing a file, the models' lists of
    files, the cleanup and the lock. Then the two calls an HP SoftPaqs build makes (take from the
    cache before the downloads, store after the checks), the call a Dell or Lenovo build makes, and
    that the three builds call them.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\SharedDriverCache.Tests.ps1
    Nothing is downloaded: the files are a few made-up bytes.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Test-DATSharedDriverCacheEnabled', 'Get-DATSharedDriverCacheRoot', 'Get-DATSharedDriverCacheKey', 'Get-DATSharedDriverCachePath', 'Test-DATSharedDriverCacheFile',
    'Lock-DATSharedDriverCacheEntry', 'Unlock-DATSharedDriverCacheEntry', 'Copy-DATSharedDriverCacheFile', 'Add-DATSharedDriverCacheFile', 'Get-DATSharedDriverCacheReferencePath',
    'Set-DATSharedDriverCacheReference', 'Get-DATSharedDriverCacheReference', 'Get-DATSharedDriverCacheEntry', 'Get-DATSharedDriverCacheUnused', 'Remove-DATSharedDriverCacheUnused',
    'Restore-DATSharedDriverCacheFile', 'Save-DATSharedDriverCacheFile', 'Remove-DATSharedDriverCacheFile', 'Invoke-DATSharedDriverCacheDownload', 'Get-DATVerificationHash')
$tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$moduleFunctions = @{}
foreach ($f in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $moduleFunctions[$f.Name] = $f.Extent.Text }
foreach ($name in $real) { . ([scriptblock]::Create($moduleFunctions[$name])) }

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}

# Stand-ins: the log, and the test's own values in place of the registry
$script:Log = [System.Collections.Generic.List[string]]::new()
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $script:Log.Add("$Severity $Value") }
$global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationTool'
$global:TestRegistry = [pscustomobject]@{ }
function Get-ItemProperty {
    param($Path, $Name, $ErrorAction)
    if ([string]::IsNullOrEmpty("$Path")) { throw 'Cannot bind argument to parameter Path because it is an empty string.' }
    if ("$Path" -eq $global:RegPath) { return $global:TestRegistry }
    Microsoft.PowerShell.Management\Get-ItemProperty @PSBoundParameters
}
function Get-DATDefaultDataDirectory { Join-Path $root 'DefaultData' }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function New-TestFile([string]$Path, [string]$Text) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    Set-Content -LiteralPath $Path -Value $Text -Encoding ASCII
}
function Get-CacheFiles([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return @() }
    $full = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/')
    @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($full.Length).TrimStart('\', '/') -replace '\\', '/' } | Sort-Object)
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-sharedcache-unit-" + [guid]::NewGuid())
New-Item -Path $root -ItemType Directory -Force | Out-Null
$sep = [IO.Path]::DirectorySeparatorChar
$canLink = $true
try { New-TestFile (Join-Path $root 'probe') 'x'; $null = New-Item -ItemType HardLink -Path (Join-Path $root 'probe2') -Value (Join-Path $root 'probe') -ErrorAction Stop } catch { $canLink = $false }

try {
    Write-Host 'The setting is off by default'
    Assert-That (-not (Test-DATSharedDriverCacheEnabled)) 'no value: off'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 0 }
    Assert-That (-not (Test-DATSharedDriverCacheEnabled)) 'value 0: off'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 2 }
    Assert-That (-not (Test-DATSharedDriverCacheEnabled)) 'another value: off'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    Assert-That (Test-DATSharedDriverCacheEnabled) 'value 1: on'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = '1' }
    Assert-That (Test-DATSharedDriverCacheEnabled) 'value "1": on'
    $global:RegPath = ''
    Assert-That (-not (Test-DATSharedDriverCacheEnabled)) 'no registry path: off'
    $global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationTool'

    Write-Host 'Where the cache is'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    $global:DataDirectory = Join-Path $root 'Data'
    $temp = Join-Path (Join-Path $root 'Data') 'Temp'
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory $temp) -eq (Join-Path (Join-Path $root 'Data') 'DriverCache')) 'next to the temp folder: <data>\DriverCache for <data>\Temp'
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory "$temp$sep") -eq (Join-Path (Join-Path $root 'Data') 'DriverCache')) 'a trailing separator makes no difference'
    Assert-That (-not (Get-DATSharedDriverCacheRoot -TempDirectory $temp).StartsWith("$temp$sep")) 'never inside the temp folder'
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory 'E:\') -eq (Join-Path $global:DataDirectory 'DriverCache')) 'temp folder is the root of a drive: DriverCache in the data directory'
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory '') -eq (Join-Path $global:DataDirectory 'DriverCache')) 'no temp folder: DriverCache in the data directory'
    $global:DataDirectory = ''
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory '') -eq (Join-Path (Join-Path $root 'DefaultData') 'DriverCache')) 'no data directory either: the default data directory'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCachePath = (Join-Path $root 'Elsewhere') }
    Assert-That ((Get-DATSharedDriverCacheRoot -TempDirectory $temp) -eq (Join-Path $root 'Elsewhere')) 'SharedDriverCachePath is used as it is'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    $global:DataDirectory = Join-Path $root 'Data'

    Write-Host 'The key of a file'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Dell' -Identifier 'G3KPN' -FileName 'Intel-Graphics-Driver_G3KPN_WIN64_31.0.101.5333_A05.EXE') -eq 'G3KPN') 'Dell: the release ID'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Dell' -Identifier '' -FileName 'Intel-Graphics-Driver_G3KPN_WIN64_31.0.101.5333_A05.EXE') -eq 'Intel-Graphics-Driver_G3KPN_WIN64_31.0.101.5333_A05') 'Dell without a release ID: the file name'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'HP' -Identifier '151234') -eq 'sp151234') 'HP: sp and the SoftPaq number'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'HP' -Identifier 'SP151234') -eq 'sp151234') 'HP: a number that already has SP'
    Assert-That ($null -eq (Get-DATSharedDriverCacheKey -OEM 'HP' -Identifier '12; calc')) 'HP: anything but a number gets no key'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hku11w' -Version '1.2.3') -eq 'n3hku11w_1.2.3') 'Lenovo: the package ID and the version'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hku11w' -Version '1.2.4') -ne (Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hku11w' -Version '1.2.3')) 'Lenovo: a new version of the same package is another key'
    Assert-That ($null -eq (Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier '' -Version '1.2.3')) 'Lenovo without a package ID gets no key'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Dell' -Identifier 'a b/c\d:e') -eq 'a_b_c_d_e') 'characters that cannot be in a folder name become underscores'
    Assert-That ((Get-DATSharedDriverCacheKey -OEM 'Dell' -Identifier '..\..\Windows') -eq 'Windows') 'a key cannot point out of the cache'
    Assert-That ($null -eq (Get-DATSharedDriverCacheKey -OEM 'Dell' -Identifier '' -FileName '')) 'nothing to build a key from: no key'
    $cache = Join-Path $root 'DriverCache'
    Assert-That ((Get-DATSharedDriverCachePath -Root $cache -OEM 'Dell' -Key 'G3KPN' -FileName 'a.EXE') -eq (Join-Path (Join-Path (Join-Path $cache 'Dell') 'G3KPN') 'a.EXE')) 'the path is <cache>\<OEM>\<key>\<file name>'

    Write-Host 'Hard link, or a copy'
    $source = Join-Path $root 'source.bin'; New-TestFile $source 'the driver'
    $linked = Join-Path (Join-Path $root 'model') 'linked.bin'
    New-TestFile $linked 'something older'
    $made = Copy-DATSharedDriverCacheFile -SourcePath $source -Destination $linked
    Assert-That ((Get-Sha $linked) -eq (Get-Sha $source)) 'the file is in place, in a folder that did not exist, over an older file'
    if ($canLink) {
        Assert-That ($made -eq 'HardLink' -and (Get-Item -LiteralPath $linked).LinkType -eq 'HardLink') 'as a hard link where the file system can'
        Remove-Item -LiteralPath $linked -Force
        Assert-That ((Get-Content -LiteralPath $source -Raw).Trim() -eq 'the driver') 'removing the link leaves the other file'
    } else {
        Assert-That ($made -eq 'Copy') 'as a copy where the file system cannot hard-link'
    }
    # A hard link that cannot be made (New-Item fails) falls back to a copy
    function New-Item { param($ItemType, $Path, $Value, [switch]$Force, $ErrorAction) if ("$ItemType" -eq 'HardLink') { throw 'no hard links here' }; Microsoft.PowerShell.Management\New-Item @PSBoundParameters }
    $copied = Join-Path (Join-Path $root 'model') 'copied.bin'
    $made = Copy-DATSharedDriverCacheFile -SourcePath $source -Destination $copied
    Remove-Item function:New-Item
    Assert-That ($made -eq 'Copy' -and (Get-Sha $copied) -eq (Get-Sha $source)) 'a copy when the hard link cannot be made (another volume)'

    Write-Host 'Storing a file, and the integrity check'
    $dupSource = Join-Path $root 'dup.EXE'; New-TestFile $dupSource 'a Dell DUP'
    $dupHash = Get-Sha $dupSource
    $dupMd5 = (Get-FileHash -LiteralPath $dupSource -Algorithm MD5).Hash
    $dupCache = Get-DATSharedDriverCachePath -Root $cache -OEM 'Dell' -Key 'AAAA1' -FileName 'dup.EXE'
    New-Item -Path (Split-Path $dupCache -Parent) -ItemType Directory -Force | Out-Null
    Assert-That (-not (Add-DATSharedDriverCacheFile -SourcePath $dupSource -CachePath $dupCache -Hash ('0' * 64) -HashAlgorithm 'SHA256')) 'a file that does not match the catalog hash is not stored'
    Assert-That (@(Get-CacheFiles $cache).Count -eq 0) 'and nothing of it is left in the cache'
    Assert-That (($script:Log -join "`n") -match 'was not stored in the shared driver cache') 'the log says so'
    Assert-That (Add-DATSharedDriverCacheFile -SourcePath $dupSource -CachePath $dupCache -Hash $dupHash.ToLower() -HashAlgorithm 'SHA256') 'a file that matches is stored (the hash in any case)'
    Assert-That ((Get-Sha $dupCache) -eq $dupHash -and @(Get-CacheFiles $cache | Where-Object { $_ -like '*.tmp' }).Count -eq 0) 'the file is there under its own name, no temporary file left'
    Assert-That (Test-DATSharedDriverCacheFile -Path $dupCache -Hash $dupHash -HashAlgorithm 'SHA256') 'intact: matches the catalog hash (SHA256)'
    Assert-That (Test-DATSharedDriverCacheFile -Path $dupCache -Hash $dupMd5 -HashAlgorithm 'MD5') 'intact: matches the catalog hash (MD5)'
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $dupCache -Hash ('1' * 32) -HashAlgorithm 'MD5')) 'not intact: another catalog hash'
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path (Join-Path $root 'missing.EXE') -Hash $dupHash -HashAlgorithm 'SHA256')) 'not intact: the file is missing'
    Remove-Item -LiteralPath $dupCache -Force; New-TestFile $dupCache 'a damaged DUP'
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $dupCache -Hash $dupHash -HashAlgorithm 'SHA256')) 'not intact: the content changed'
    # No catalog hash (HP SoftPaqs): the SHA256 recorded when the file was stored
    $spSource = Join-Path $root 'SP151234.exe'; New-TestFile $spSource 'an HP SoftPaq'
    $spCache = Get-DATSharedDriverCachePath -Root $cache -OEM 'HP' -Key 'sp151234' -FileName 'SP151234.exe'
    New-Item -Path (Split-Path $spCache -Parent) -ItemType Directory -Force | Out-Null
    Assert-That (Add-DATSharedDriverCacheFile -SourcePath $spSource -CachePath $spCache) 'a file without a catalog hash is stored'
    $info = Get-Content -LiteralPath "$spCache.cacheinfo.json" -Raw | ConvertFrom-Json
    Assert-That ($info.sha256 -eq (Get-Sha $spSource)) 'its SHA256 is recorded beside it'
    Assert-That (Test-DATSharedDriverCacheFile -Path $spCache) 'intact: matches the recorded SHA256'
    Remove-Item -LiteralPath $spCache -Force; New-TestFile $spCache 'a damaged SoftPaq'
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $spCache)) 'not intact: the content changed'
    New-TestFile $spCache 'an HP SoftPaq'
    Assert-That (Test-DATSharedDriverCacheFile -Path $spCache) 'intact again with the right content'
    Remove-Item -LiteralPath "$spCache.cacheinfo.json" -Force
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $spCache)) 'not intact: no catalog hash and no recorded hash to compare with'
    Set-Content -LiteralPath $spCache -Value $null
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $spCache)) 'not intact: an empty file'
    # A catalog hash that cannot be computed (MD5 on a FIPS host): the recorded SHA256 is used
    Remove-Item -LiteralPath (Join-Path $cache 'Dell') -Recurse -Force
    New-Item -Path (Split-Path $dupCache -Parent) -ItemType Directory -Force | Out-Null
    $realHash = ${function:Get-DATVerificationHash}
    function Get-DATVerificationHash { param($FilePath, $Algorithm) if ($Algorithm -eq 'MD5') { return $null }; (Get-FileHash -LiteralPath $FilePath -Algorithm $Algorithm).Hash }
    Assert-That (Add-DATSharedDriverCacheFile -SourcePath $dupSource -CachePath $dupCache -Hash $dupMd5 -HashAlgorithm 'MD5') 'MD5 cannot be computed (FIPS): the file is stored with its SHA256'
    Assert-That (Test-DATSharedDriverCacheFile -Path $dupCache -Hash $dupMd5 -HashAlgorithm 'MD5') 'and checked with it'
    Remove-Item -LiteralPath $dupCache -Force; New-TestFile $dupCache 'a damaged DUP'
    Assert-That (-not (Test-DATSharedDriverCacheFile -Path $dupCache -Hash $dupMd5 -HashAlgorithm 'MD5')) 'and damage is still found'
    Set-Item function:Get-DATVerificationHash $realHash
    Remove-Item -LiteralPath $cache -Recurse -Force

    Write-Host 'The models'' lists and the cleanup'
    Assert-That ((Get-DATSharedDriverCacheUnused -Entries @('A/a.exe', 'B/b.exe', 'C/c.exe') -Referenced @('a/A.EXE', 'C/c.exe')) -join ',' -eq 'B/b.exe') 'unused is what no list has (case does not matter)'
    Assert-That (@(Get-DATSharedDriverCacheUnused -Entries @() -Referenced @('A/a.exe')).Count -eq 0) 'an empty cache has nothing unused'
    Assert-That (@(Get-DATSharedDriverCacheUnused -Entries @('A/a.exe') -Referenced @()).Count -eq 1) 'with no list everything is unused'
    foreach ($entry in 'SHAR1/shared.EXE', 'AUD01/audio.EXE', 'CHP01/chipset.EXE', 'OLD01/old.EXE') {
        $key, $fileName = $entry -split '/'
        $path = Get-DATSharedDriverCachePath -Root $cache -OEM 'Dell' -Key $key -FileName $fileName
        $src = Join-Path $root $fileName; New-TestFile $src "content of $fileName"
        New-Item -Path (Split-Path $path -Parent) -ItemType Directory -Force | Out-Null
        $null = Add-DATSharedDriverCacheFile -SourcePath $src -CachePath $path
    }
    New-TestFile (Get-DATSharedDriverCachePath -Root $cache -OEM 'HP' -Key 'sp151234' -FileName 'SP151234.exe') 'another OEM'
    Set-DATSharedDriverCacheReference -Root $cache -OEM 'Dell' -ModelKey 'Dell|Latitude 5550|Windows 11|26H2|x64' -Entries @('SHAR1/shared.EXE', 'OLD01/old.EXE')
    Set-DATSharedDriverCacheReference -Root $cache -OEM 'Dell' -ModelKey 'Dell|Precision 3591|Windows 11|26H2|x64' -Entries @('SHAR1/shared.EXE', 'CHP01/chipset.EXE')
    Assert-That ((Get-DATSharedDriverCacheReferencePath -Root $cache -OEM 'Dell' -ModelKey 'Dell|Latitude 5550|Windows 11|26H2|x64') -eq (Get-DATSharedDriverCacheReferencePath -Root $cache -OEM 'Dell' -ModelKey 'DELL|latitude 5550|Windows 11|26H2|x64')) 'a model''s list has one file, whatever the case of its key'
    Set-DATSharedDriverCacheReference -Root $cache -OEM 'Dell' -ModelKey 'Dell|Latitude 5550|Windows 11|26H2|x64' -Entries @('SHAR1/shared.EXE', 'AUD01/audio.EXE')
    $references = Get-DATSharedDriverCacheReference -Root $cache -OEM 'Dell'
    Assert-That ($references.Readable -and (($references.Entries | Sort-Object -Unique) -join ',') -eq 'AUD01/audio.EXE,CHP01/chipset.EXE,SHAR1/shared.EXE') 'a model''s new list replaces its old one, and the lists of all models are read together'
    Assert-That (((Get-DATSharedDriverCacheEntry -Root $cache -OEM 'Dell') | Sort-Object) -join ',' -eq 'AUD01/audio.EXE,CHP01/chipset.EXE,OLD01/old.EXE,SHAR1/shared.EXE') 'the cache lists its files, without lists, locks and recorded hashes'
    # An entry another build has locked is left alone
    $held = Lock-DATSharedDriverCacheEntry -Directory (Join-Path (Join-Path $cache 'Dell') 'OLD01')
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $cache -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $cache 'Dell') 'OLD01') 'old.EXE'))) 'an unused file whose entry another build has locked is left for the next run'
    Unlock-DATSharedDriverCacheEntry -Lock $held
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $cache -OEM 'Dell')
    Assert-That (($removed -join ',') -eq 'OLD01/old.EXE') 'the cleanup removes the file no model lists'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path $cache 'Dell') 'OLD01'))) 'with its recorded hash and its folder'
    Assert-That (((Get-DATSharedDriverCacheEntry -Root $cache -OEM 'Dell') | Sort-Object) -join ',' -eq 'AUD01/audio.EXE,CHP01/chipset.EXE,SHAR1/shared.EXE') 'and nothing a model lists'
    Assert-That (@(Get-ChildItem -LiteralPath (Join-Path (Join-Path $cache 'Dell') '_References') -Filter '*.json').Count -eq 2) 'the lists themselves are left'
    Assert-That (Test-Path -LiteralPath (Get-DATSharedDriverCachePath -Root $cache -OEM 'HP' -Key 'sp151234' -FileName 'SP151234.exe')) 'another OEM''s files are not touched'
    # A list that cannot be read: nothing is removed
    Set-DATSharedDriverCacheReference -Root $cache -OEM 'Dell' -ModelKey 'Dell|Latitude 5550|Windows 11|26H2|x64' -Entries @('SHAR1/shared.EXE')
    $broken = Join-Path (Join-Path (Join-Path $cache 'Dell') '_References') 'broken.json'
    Set-Content -LiteralPath $broken -Value '{ not json' -Encoding ASCII
    $script:Log.Clear()
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $cache -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $cache 'Dell') 'AUD01') 'audio.EXE'))) 'a list that cannot be read: nothing is removed'
    Assert-That (($script:Log -join "`n") -match 'could not be read -- nothing is removed') 'and the log says why'
    Remove-Item -LiteralPath $broken -Force
    # A temporary file an interrupted run left behind
    $stale = Join-Path (Join-Path (Join-Path $cache 'Dell') 'SHAR1') 'shared.EXE.0123.tmp'
    $fresh = Join-Path (Join-Path (Join-Path $cache 'Dell') 'SHAR1') 'shared.EXE.4567.tmp'
    New-TestFile $stale 'half a file'; New-TestFile $fresh 'being stored now'
    (Get-Item -LiteralPath $stale).LastWriteTime = (Get-Date).AddDays(-2)
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $cache -OEM 'Dell')
    Assert-That (($removed -join ',') -eq 'AUD01/audio.EXE' -and -not (Test-Path -LiteralPath $stale) -and (Test-Path -LiteralPath $fresh)) 'a temporary file from an interrupted run is removed after a day, one from now is not'
    Remove-Item -LiteralPath $fresh -Force

    Write-Host 'The lock'
    $entryDir = Join-Path (Join-Path $cache 'Dell') 'LOCK1'
    $first = Lock-DATSharedDriverCacheEntry -Directory $entryDir
    Assert-That ($null -ne $first -and (Test-Path -LiteralPath $entryDir)) 'the lock is taken, and makes the entry''s folder'
    $started = Get-Date
    $second = Lock-DATSharedDriverCacheEntry -Directory $entryDir -TimeoutSeconds 1
    Assert-That ($null -eq $second -and ((Get-Date) - $started).TotalSeconds -ge 0.9) 'a second lock on the same entry waits, then gives up'
    $other = Lock-DATSharedDriverCacheEntry -Directory (Join-Path (Join-Path $cache 'Dell') 'LOCK2') -TimeoutSeconds 0
    Assert-That ($null -ne $other) 'another entry is not held up'
    Unlock-DATSharedDriverCacheEntry -Lock $other
    Unlock-DATSharedDriverCacheEntry -Lock $first
    $second = Lock-DATSharedDriverCacheEntry -Directory $entryDir -TimeoutSeconds 0
    Assert-That ($null -ne $second) 'once released the lock can be taken again'
    Unlock-DATSharedDriverCacheEntry -Lock $second
    Unlock-DATSharedDriverCacheEntry -Lock $null
    Remove-Item -LiteralPath $cache -Recurse -Force

    Write-Host 'HP SoftPaqs: taken from the cache before the downloads, stored after the checks'
    $global:TempDirectory = $temp
    $hpCache = Join-Path (Join-Path (Join-Path $root 'Data') 'DriverCache') 'HP'
    $hpItems = @('151234', '155555') | ForEach-Object { [pscustomobject]@{ FileName = "SP$_.exe"; Name = "SP$_"; CacheKey = (Get-DATSharedDriverCacheKey -OEM 'HP' -Identifier "$_") } }
    $modelOne = Join-Path (Join-Path $temp 'HP') 'EliteBook 840 G10'; $modelTwo = Join-Path (Join-Path $temp 'HP') 'EliteBook 860 G10'
    New-Item -Path $modelOne, $modelTwo -ItemType Directory -Force | Out-Null
    $restored = @(Restore-DATSharedDriverCacheFile -Items $hpItems -DestinationDirectory $modelOne -OEM 'HP' -ModelKey 'HP|EliteBook 840 G10|Windows 11|24H2|x64' -TempDirectory $temp)
    Assert-That ($restored.Count -eq 0 -and @(Get-ChildItem -LiteralPath $modelOne).Count -eq 0) 'first model: the cache is empty, nothing is put in place'
    New-TestFile (Join-Path $modelOne 'SP151234.exe') 'SoftPaq 151234'; New-TestFile (Join-Path $modelOne 'SP155555.exe') 'SoftPaq 155555'
    $saved = @(Save-DATSharedDriverCacheFile -Items $hpItems -SourceDirectory $modelOne -OEM 'HP' -TempDirectory $temp)
    Assert-That (($saved -join ',') -eq 'SP151234.exe,SP155555.exe') 'first model: its downloaded SoftPaqs are stored'
    Assert-That (Test-Path -LiteralPath (Join-Path (Join-Path $hpCache 'sp151234') 'SP151234.exe')) 'as <cache>\HP\sp<number>\SP<number>.exe'
    $secondItems = @($hpItems[0], [pscustomobject]@{ FileName = 'SP160000.exe'; Name = 'SP160000'; CacheKey = 'sp160000' })
    $script:Log.Clear()
    $restored = @(Restore-DATSharedDriverCacheFile -Items $secondItems -DestinationDirectory $modelTwo -OEM 'HP' -ModelKey 'HP|EliteBook 860 G10|Windows 11|24H2|x64' -TempDirectory $temp)
    Assert-That (($restored -join ',') -eq 'SP151234.exe' -and (Get-Content -LiteralPath (Join-Path $modelTwo 'SP151234.exe') -Raw).Trim() -eq 'SoftPaq 151234') 'second model: the SoftPaq both use is put in its folder, where the build counts it as cached'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $modelTwo 'SP160000.exe'))) 'second model: the SoftPaq the cache does not have is left to be downloaded'
    Assert-That (($script:Log -join "`n") -match 'SP151234.exe taken from the cache') 'the log says what came from the cache'
    $saved = @(Save-DATSharedDriverCacheFile -Items $secondItems -SourceDirectory $modelTwo -OEM 'HP' -TempDirectory $temp)
    Assert-That ($saved.Count -eq 0) 'a file the cache already has is not stored again, and one that was not downloaded is not stored'
    Assert-That (Test-Path -LiteralPath (Join-Path (Join-Path $hpCache 'sp155555') 'SP155555.exe')) 'the first model''s other SoftPaq is still in the cache: that model lists it'
    # Damage in the cache (no catalog hash for HP: the recorded SHA256)
    $cachedSp = Join-Path (Join-Path $hpCache 'sp151234') 'SP151234.exe'
    Remove-Item -LiteralPath $cachedSp -Force; New-TestFile $cachedSp 'damaged'
    Remove-Item -LiteralPath (Join-Path $modelTwo 'SP151234.exe') -Force
    $script:Log.Clear()
    $restored = @(Restore-DATSharedDriverCacheFile -Items $secondItems -DestinationDirectory $modelTwo -OEM 'HP' -ModelKey 'HP|EliteBook 860 G10|Windows 11|24H2|x64' -TempDirectory $temp)
    Assert-That ($restored.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $modelTwo 'SP151234.exe')) -and -not (Test-Path -LiteralPath $cachedSp)) 'a damaged SoftPaq is not put in place, and is removed from the cache, so the build downloads it'
    Assert-That (($script:Log -join "`n") -match 'failed its integrity check') 'the log says so'
    # A SoftPaq the build refuses (not signed by HP) is removed from the cache
    Remove-DATSharedDriverCacheFile -Items @($hpItems[1]) -OEM 'HP' -TempDirectory $temp
    Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path $hpCache 'sp155555') 'SP155555.exe'))) 'a SoftPaq the build refused is removed from the cache'
    # The model's list cannot be saved: the cache is not used
    $blocked = Join-Path $root 'Blocked'; New-TestFile (Join-Path (Join-Path $blocked 'DriverCache') 'HP') 'a file where the folder should be'
    $script:Log.Clear()
    $restored = @(Restore-DATSharedDriverCacheFile -Items $hpItems -DestinationDirectory $modelOne -OEM 'HP' -ModelKey 'm' -TempDirectory (Join-Path $blocked 'Temp'))
    Assert-That ($restored.Count -eq 0 -and ($script:Log -join "`n") -match 'the cache is not used for this model') 'a cache folder that cannot be written: nothing from the cache, the build downloads as before'

    Write-Host 'Dell and Lenovo: the downloader with the cache in front'
    $script:Asked = @()
    function Invoke-DATConcurrentDriverDownload {
        param([object[]]$Items, [string]$DestinationDirectory, [string]$OEM, [string]$Model, [int]$MaxConcurrency, [scriptblock]$OnDownloaded, [object]$OnDownloadedState)
        foreach ($it in $Items) {
            $script:Asked += $it.FileName
            New-TestFile (Join-Path $DestinationDirectory $it.FileName) "package $($it.FileName)"
            if ($OnDownloaded) { $null = & $OnDownloaded $it $OnDownloadedState }
            $it.FileName
        }
    }
    $lnvSource = Join-Path $root 'lnv'; New-TestFile (Join-Path $lnvSource 'n3hku11w.exe') 'package n3hku11w.exe'; New-TestFile (Join-Path $lnvSource 'n3hat05w.exe') 'package n3hat05w.exe'
    $lnvItems = @(
        [pscustomobject]@{ Url = 'https://download.lenovo.com/x/n3hku11w.exe'; FileName = 'n3hku11w.exe'; Name = 'Intel Graphics'; CacheKey = (Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hku11w' -Version '31.0.101') ; Hash = (Get-Sha (Join-Path $lnvSource 'n3hku11w.exe')); HashAlgorithm = 'SHA256' }
        [pscustomobject]@{ Url = 'https://download.lenovo.com/x/n3hat05w.exe'; FileName = 'n3hat05w.exe'; Name = 'Realtek Audio'; CacheKey = (Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hat05w' -Version '6.0.9') ; Hash = (Get-Sha (Join-Path $lnvSource 'n3hat05w.exe')); HashAlgorithm = 'SHA256' }
        [pscustomobject]@{ Url = 'https://download.lenovo.com/x/nokey.exe'; FileName = 'nokey.exe'; Name = 'No package ID'; CacheKey = $null; Hash = $null; HashAlgorithm = $null }
    )
    $t14 = Join-Path (Join-Path $temp 'LenovoLatest') 'T14'; $t16 = Join-Path (Join-Path $temp 'LenovoLatest') 'T16'
    $got = @(Invoke-DATSharedDriverCacheDownload -Items $lnvItems -DestinationDirectory $t14 -OEM 'Lenovo' -Model 'ThinkPad T14' -ModelKey 'Lenovo|T14' -TempDirectory $temp -MaxConcurrency 2)
    Assert-That (($got -join ',') -eq 'n3hku11w.exe,n3hat05w.exe,nokey.exe' -and ($script:Asked -join ',') -eq 'n3hku11w.exe,n3hat05w.exe,nokey.exe') 'first model: everything is downloaded, and the file names come back as from the downloader'
    $null = Save-DATSharedDriverCacheFile -Items $lnvItems -SourceDirectory $t14 -OEM 'Lenovo' -TempDirectory $temp
    $lnvCache = Join-Path (Join-Path (Join-Path $root 'Data') 'DriverCache') 'Lenovo'
    Assert-That (((Get-DATSharedDriverCacheEntry -Root (Split-Path $lnvCache -Parent) -OEM 'Lenovo') | Sort-Object) -join ',' -eq 'n3hat05w_6.0.9/n3hat05w.exe,n3hku11w_31.0.101/n3hku11w.exe') 'the packages are stored as <package ID>_<version>, and a file without a key is not'
    $script:Asked = @(); $script:Called = @()
    $got = @(Invoke-DATSharedDriverCacheDownload -Items $lnvItems -DestinationDirectory $t16 -OEM 'Lenovo' -Model 'ThinkPad T16' -ModelKey 'Lenovo|T16' -TempDirectory $temp `
        -OnDownloaded { param($Item, $State) $script:Called += "$($Item.FileName):$State" } -OnDownloadedState 'state')
    Assert-That (($script:Asked -join ',') -eq 'nokey.exe') 'second model: only the file the cache does not have is downloaded'
    Assert-That ((($got | Sort-Object) -join ',') -eq 'n3hat05w.exe,n3hku11w.exe,nokey.exe') 'second model: all three file names come back'
    Assert-That ((Get-Sha (Join-Path $t16 'n3hku11w.exe')) -eq $lnvItems[0].Hash) 'second model: the cached package is in its folder, intact'
    Assert-That ((($script:Called | Sort-Object) -join ',') -eq 'n3hat05w.exe:state,n3hku11w.exe:state,nokey.exe:state') '-OnDownloaded runs for the files from the cache too (Driver Pack Explorer)'
    # A new version of a package: another key, so the old file is not taken
    $newer = $lnvItems[0].PSObject.Copy(); $newer.CacheKey = Get-DATSharedDriverCacheKey -OEM 'Lenovo' -Identifier 'n3hku11w' -Version '31.0.102'
    $script:Asked = @()
    $null = Invoke-DATSharedDriverCacheDownload -Items @($newer) -DestinationDirectory $t16 -OEM 'Lenovo' -Model 'ThinkPad T16' -ModelKey 'Lenovo|T16' -TempDirectory $temp
    Assert-That (($script:Asked -join ',') -eq 'n3hku11w.exe') 'a new version of a package with the same file name is downloaded, not taken from the cache'

    Write-Host 'The three Latest Drivers builds call the cache, and only behind the setting'
    $dell = $moduleFunctions['Invoke-DATDellLatestDriverPackage']; $lenovo = $moduleFunctions['Invoke-DATLenovoLatestDriverPackage']; $hp = $moduleFunctions['Invoke-DATOEMDownloadModule']
    foreach ($build in @(@{ Name = 'Dell'; Text = $dell; Items = '$dellCacheItems' }, @{ Name = 'Lenovo'; Text = $lenovo; Items = '$lnvCacheItems' }, @{ Name = 'HP'; Text = $hp; Items = '$hpCacheItems' })) {
        $items = [regex]::Escape($build.Items)
        Assert-That ($build.Text -match "$items = \`$null\s+if \(Test-DATSharedDriverCacheEnabled\) \{\s+$items = ") "$($build.Name): the items are only made when the setting is on"
        Assert-That ($build.Text -match "if \($items -and -not \`$global:DATDriverPackExplorerRun\) \{ \`$null = Save-DATSharedDriverCacheFile -Items $items ") "$($build.Name): the downloads are stored after the build's checks, and only with the setting on"
        $uses = @([regex]::Matches($build.Text, '(?m)^.*SharedDriverCache.*$') | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch '^\s*#' })
        $guarded = @($uses | Where-Object { $_ -match "if \($items" -or $_ -match 'if \(Test-DATSharedDriverCacheEnabled\)' -or $_ -match "^\s+(\`$null = Restore-|$items = |CacheKey = |\`$downloadedFileNames = Invoke-DATSharedDriverCacheDownload)" })
        Assert-That ($uses.Count -ge 4 -and $uses.Count -eq $guarded.Count) "$($build.Name): every line that touches the cache is behind the setting ($($uses.Count) lines)"
    }
    Assert-That ($dell -match 'if \(\$dellCacheItems\) \{\s+\$downloadedFileNames = Invoke-DATSharedDriverCacheDownload -Items \$dellCacheItems -DestinationDirectory \$dupDir' -and $dell -match '\} else \{\s+\$downloadedFileNames = Invoke-DATConcurrentDriverDownload -Items \$dellDownloadItems') 'Dell: the cache in front of the downloader with the setting on, the downloader as it was with it off'
    Assert-That ($lenovo -match 'if \(\$lnvCacheItems\) \{\s+\$downloadedFileNames = Invoke-DATSharedDriverCacheDownload -Items \$lnvCacheItems -DestinationDirectory \$pkgDlDir' -and $lenovo -match '\} else \{\s+\$downloadedFileNames = Invoke-DATConcurrentDriverDownload -Items \$lnvDownloadItems') 'Lenovo: the same'
    Assert-That ($hp.IndexOf('Restore-DATSharedDriverCacheFile -Items $hpCacheItems') -gt 0 -and $hp.IndexOf('Restore-DATSharedDriverCacheFile -Items $hpCacheItems') -lt $hp.IndexOf('# Build queue of SoftPaqs to download (skip cached)')) 'HP: cached SoftPaqs are put in place before the download queue is built'
    Assert-That ($hp.IndexOf('Save-DATSharedDriverCacheFile -Items $hpCacheItems') -gt $hp.IndexOf('Step 2c: Scan every SoftPaq with Defender')) 'HP: SoftPaqs are stored after the signature check and the Defender scan'
    Assert-That ($hp -match 'if \(\$hpCacheItems\) \{ Remove-DATSharedDriverCacheFile -Items @\(\$hpCacheItems \| Where-Object \{ \$unsignedSoftPaqs -contains \$_\.Name \}\)') 'HP: a SoftPaq that is not signed by HP is removed from the cache too'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host "$($script:failed) check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
