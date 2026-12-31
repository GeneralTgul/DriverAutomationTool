<#
    Tests for the functions of the shared driver cache: the setting, where the cache is, the key of
    a file per OEM, the integrity check, hard link or copy, storing a file, the models' lists of
    files, the cleanup and the lock. Then the two calls an HP SoftPaqs build makes (take from the
    cache before the downloads, store after the checks), the call a Dell or Lenovo build makes, the
    list of a model that is no longer built (it stops counting after the retention time, any
    number of days), the largest size of the cache (above it the files used longest ago are
    removed), that a SoftPaq refused by the HP build's comparison with its CVA file leaves the
    cache, that the three builds call them, and the three settings in the window (Common Settings).
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\SharedDriverCache.Tests.ps1
    Nothing is downloaded: the files are a few made-up bytes.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Test-DATSharedDriverCacheEnabled', 'Get-DATSharedDriverCacheRoot', 'Get-DATSharedDriverCacheKey', 'Get-DATSharedDriverCachePath', 'Test-DATSharedDriverCacheFile',
    'Lock-DATSharedDriverCacheEntry', 'Unlock-DATSharedDriverCacheEntry', 'Copy-DATSharedDriverCacheFile', 'Add-DATSharedDriverCacheFile', 'Get-DATSharedDriverCacheReferencePath',
    'Set-DATSharedDriverCacheReference', 'Get-DATSharedDriverCacheReference', 'Get-DATSharedDriverCacheEntry', 'Get-DATSharedDriverCacheUnused', 'Remove-DATSharedDriverCacheUnused',
    'Restore-DATSharedDriverCacheFile', 'Save-DATSharedDriverCacheFile', 'Remove-DATSharedDriverCacheFile', 'Invoke-DATSharedDriverCacheDownload', 'Get-DATVerificationHash',
    'Get-DATSharedDriverCacheRetentionDays', 'Update-DATSharedDriverCacheReference', 'Get-DATHPSoftPaqCvaHash', 'Test-DATHPSoftPaqCvaHash', 'Get-DATHPMetaValue',
    'Get-DATSharedDriverCacheMaxSizeGB', 'Remove-DATSharedDriverCacheOversize')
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

    Write-Host 'The retention setting: 90 days by default'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    Assert-That ((Get-DATSharedDriverCacheRetentionDays) -eq 90) 'no value: 90 days'
    foreach ($case in @(@{ Value = 30; Want = 30 }, @{ Value = '180'; Want = 180 }, @{ Value = 0; Want = 0 }, @{ Value = -5; Want = 90 }, @{ Value = 'soon'; Want = 90 }, @{ Value = ''; Want = 90 },
        @{ Value = 1; Want = 1 }, @{ Value = 45; Want = 45 }, @{ Value = '7'; Want = 7 }, @{ Value = 3650; Want = 3650 }, @{ Value = '4.5'; Want = 90 })) {
        $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheRetentionDays = $case.Value }
        Assert-That ((Get-DATSharedDriverCacheRetentionDays) -eq $case.Want) "value '$($case.Value)': $($case.Want)$(if ($case.Want -eq 0) { ' (lists never expire)' })"
    }
    $global:RegPath = ''
    Assert-That ((Get-DATSharedDriverCacheRetentionDays) -eq 90) 'no registry path: 90 days'
    $global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationTool'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }

    Write-Host 'A model that has not been built for the retention time no longer counts'
    $old = Join-Path $root 'Retention'
    $oldDell = Join-Path $old 'Dell'
    function Set-ListAge([string]$ModelKey, [double]$Days, [switch]$NoDate) {
        $path = Get-DATSharedDriverCacheReferencePath -Root $old -OEM 'Dell' -ModelKey $ModelKey
        $list = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $content = [ordered]@{ model = "$($list.model)"; updated = (Get-Date).AddDays(-$Days).ToString('o'); files = @($list.files | ForEach-Object { "$_" }) }
        if ($NoDate) { $content.Remove('updated') }
        Set-Content -LiteralPath $path -Value ($content | ConvertTo-Json -Depth 4) -Encoding UTF8
    }
    function New-RetentionCache {
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Recurse -Force }
        foreach ($key in 'SHARED', 'ONLYOLD', 'ONLYNEW') { New-TestFile (Join-Path (Join-Path $oldDell $key) "$key.EXE") "DUP $key" }
        Set-DATSharedDriverCacheReference -Root $old -OEM 'Dell' -ModelKey 'Dell|Old model' -Entries @('SHARED/SHARED.EXE', 'ONLYOLD/ONLYOLD.EXE')
        Set-DATSharedDriverCacheReference -Root $old -OEM 'Dell' -ModelKey 'Dell|New model' -Entries @('SHARED/SHARED.EXE', 'ONLYNEW/ONLYNEW.EXE')
    }
    $oldList = Get-DATSharedDriverCacheReferencePath -Root $old -OEM 'Dell' -ModelKey 'Dell|Old model'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 100
    $references = Get-DATSharedDriverCacheReference -Root $old -OEM 'Dell'
    Assert-That ($references.Entries.Count -eq 4 -and @($references.Expired).Count -eq 0) 'without a retention time every list counts, however old'
    $references = Get-DATSharedDriverCacheReference -Root $old -OEM 'Dell' -RetentionDays 90
    Assert-That ((($references.Entries | Sort-Object) -join ',') -eq 'ONLYNEW/ONLYNEW.EXE,SHARED/SHARED.EXE') '90 days: the files of a list that is 100 days old are not counted'
    Assert-That (@($references.Expired).Count -eq 1 -and $references.Expired[0].Model -eq 'Dell|Old model' -and $references.Expired[0].Days -eq 100 -and $references.Expired[0].Path -eq $oldList) 'and the list is reported as expired, with the model and its age'
    Assert-That ($references.Readable) 'the lists are still readable'
    $script:Log.Clear()
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That (($removed -join ',') -eq 'ONLYOLD/ONLYOLD.EXE') 'the cleanup removes the file only the old model used (the setting, 90 days by default)'
    Assert-That ((Test-Path -LiteralPath (Join-Path (Join-Path $oldDell 'SHARED') 'SHARED.EXE')) -and (Test-Path -LiteralPath (Join-Path (Join-Path $oldDell 'ONLYNEW') 'ONLYNEW.EXE'))) 'the file both models used and the other model''s file are still there'
    Assert-That (-not (Test-Path -LiteralPath $oldList)) 'the expired list is removed'
    Assert-That (($script:Log -join "`n") -match 'Dell\|Old model has not been built for 100 days \(the limit is 90\)') 'the log says which model and why'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 89
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath $oldList)) '89 days old: nothing is removed'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 40
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheRetentionDays = 30 }
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That (($removed -join ',') -eq 'ONLYOLD/ONLYOLD.EXE') 'the setting 30 days: a list that is 40 days old no longer counts'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 4000
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheRetentionDays = 0 }
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath $oldList)) 'the setting 0: a list never expires'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    New-RetentionCache; Set-ListAge 'Dell|Old model' 100 -NoDate
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath $oldList)) 'a list without a date counts: nothing is removed'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 100; Set-ListAge 'Dell|New model' 100
    Set-Content -LiteralPath (Join-Path (Join-Path $oldDell '_References') 'broken.json') -Value '{ not json' -Encoding ASCII
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That ($removed.Count -eq 0 -and (Test-Path -LiteralPath $oldList)) 'a list that cannot be read: nothing is removed, and no expired list either'

    Write-Host 'A build that starts marks the model''s list as used'
    New-RetentionCache; Set-ListAge 'Dell|Old model' 100
    $global:TempDirectory = Join-Path $old 'Temp'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCachePath = $old }
    Update-DATSharedDriverCacheReference -OEM 'Dell' -ModelKey 'Dell|Old model'
    $references = Get-DATSharedDriverCacheReference -Root $old -OEM 'Dell' -RetentionDays 90
    Assert-That (@($references.Expired).Count -eq 0 -and $references.Entries.Count -eq 4) 'a list that was 100 days old counts again'
    $touched = Get-Content -LiteralPath $oldList -Raw | ConvertFrom-Json
    Assert-That ((@($touched.files) -join ',') -eq 'ONLYOLD/ONLYOLD.EXE,SHARED/SHARED.EXE' -and "$($touched.model)" -eq 'Dell|Old model') 'with the same files and model as before'
    $removed = @(Remove-DATSharedDriverCacheUnused -Root $old -OEM 'Dell')
    Assert-That ($removed.Count -eq 0) 'so the cleanup leaves its files'
    $listsBefore = @(Get-ChildItem -LiteralPath (Join-Path $oldDell '_References') -File).Count
    Update-DATSharedDriverCacheReference -OEM 'Dell' -ModelKey 'Dell|Never built'
    Assert-That (@(Get-ChildItem -LiteralPath (Join-Path $oldDell '_References') -File).Count -eq $listsBefore) 'a model without a list gets none'
    Set-Content -LiteralPath $oldList -Value '{ not json' -Encoding ASCII
    $script:Log.Clear()
    Update-DATSharedDriverCacheReference -OEM 'Dell' -ModelKey 'Dell|Old model'
    Assert-That (($script:Log -join "`n") -match 'could not be marked as used') 'a list that cannot be read is left, with a warning, and the build goes on'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    $global:TempDirectory = $temp

    Write-Host 'The size limit: none by default'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    Assert-That ((Get-DATSharedDriverCacheMaxSizeGB) -eq 0) 'no value: 0, no limit'
    foreach ($case in @(@{ Value = 20; Want = 20 }, @{ Value = '250'; Want = 250 }, @{ Value = 0; Want = 0 }, @{ Value = -1; Want = 0 }, @{ Value = 'big'; Want = 0 }, @{ Value = '1.5'; Want = 0 }, @{ Value = ''; Want = 0 })) {
        $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheMaxSizeGB = $case.Value }
        Assert-That ((Get-DATSharedDriverCacheMaxSizeGB) -eq $case.Want) "value '$($case.Value)': $($case.Want)$(if ($case.Want -eq 0) { ' (no limit)' } else { ' GB' })"
    }
    $global:RegPath = ''
    Assert-That ((Get-DATSharedDriverCacheMaxSizeGB) -eq 0) 'no registry path: no limit'
    $global:RegPath = 'HKLM:\SOFTWARE\DriverAutomationTool'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }

    Write-Host 'The size limit: the files used longest ago are removed first'
    $big = Join-Path $root 'Size'
    function New-SizedFile([string]$OEM, [string]$Key, [int]$Bytes) {
        $path = Get-DATSharedDriverCachePath -Root $big -OEM $OEM -Key $Key -FileName "$Key.EXE"
        New-Item -Path (Split-Path $path -Parent) -ItemType Directory -Force | Out-Null
        [System.IO.File]::WriteAllBytes($path, [byte[]]::new($Bytes))
        Set-Content -LiteralPath "$path.cacheinfo.json" -Value '{}' -Encoding ASCII
    }
    function Set-SizeListAge([string]$OEM, [string]$ModelKey, [double]$Days) {
        $path = Get-DATSharedDriverCacheReferencePath -Root $big -OEM $OEM -ModelKey $ModelKey
        $list = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        Set-Content -LiteralPath $path -Encoding UTF8 -Value ([ordered]@{ model = "$($list.model)"; updated = (Get-Date).AddDays(-$Days).ToString('o'); files = @($list.files | ForEach-Object { "$_" }) } | ConvertTo-Json -Depth 4)
    }
    # 2100 bytes: model A (built 30 days ago) has A1 and SH, model B (10 days ago) has SH and B1, model C (being
    # built) has C1, an HP model (20 days ago) has sp1, and UNUSED is in no list
    function New-SizeCache {
        if (Test-Path -LiteralPath $big) { Remove-Item -LiteralPath $big -Recurse -Force }
        New-SizedFile 'Dell' 'A1' 400; New-SizedFile 'Dell' 'SH' 300; New-SizedFile 'Dell' 'B1' 500; New-SizedFile 'Dell' 'C1' 600; New-SizedFile 'Dell' 'UNUSED' 100; New-SizedFile 'HP' 'sp1' 200
        Set-DATSharedDriverCacheReference -Root $big -OEM 'Dell' -ModelKey 'Dell|A' -Entries @('A1/A1.EXE', 'SH/SH.EXE'); Set-SizeListAge 'Dell' 'Dell|A' 30
        Set-DATSharedDriverCacheReference -Root $big -OEM 'Dell' -ModelKey 'Dell|B' -Entries @('SH/SH.EXE', 'B1/B1.EXE'); Set-SizeListAge 'Dell' 'Dell|B' 10
        Set-DATSharedDriverCacheReference -Root $big -OEM 'Dell' -ModelKey 'Dell|C' -Entries @('C1/C1.EXE')
        Set-DATSharedDriverCacheReference -Root $big -OEM 'HP' -ModelKey 'HP|H' -Entries @('sp1/sp1.EXE'); Set-SizeListAge 'HP' 'HP|H' 20
        $script:Log.Clear()
    }
    function Get-SizeCache { @(Get-CacheFiles $big | Where-Object { $_ -like '*.EXE' } | ForEach-Object { ($_ -split '/')[1] }) -join ',' }
    New-SizeCache
    $used = (Get-DATSharedDriverCacheReference -Root $big -OEM 'Dell').LastUsed
    Assert-That ([math]::Abs(((Get-Date).ToUniversalTime() - $used['SH/SH.EXE']).TotalDays - 10) -lt 0.01 -and [math]::Abs(((Get-Date).ToUniversalTime() - $used['A1/A1.EXE']).TotalDays - 30) -lt 0.01) 'a file was last used when a build of a model that has it last started: the newest of the lists that have it'
    Assert-That (-not $used.ContainsKey('UNUSED/UNUSED.EXE') -and $used.ContainsKey('sh/sh.exe')) 'a file in no list has no date (case does not matter)'
    Assert-That (@(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 0).Count -eq 0 -and @(Remove-DATSharedDriverCacheOversize -Root $big).Count -eq 0 -and (Get-SizeCache) -eq 'A1,B1,C1,SH,UNUSED,sp1') 'no limit (0, or no setting): nothing is removed'
    Assert-That (@(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 2100).Count -eq 0 -and $script:Log.Count -eq 0) 'a cache that is exactly as large as the limit is left alone, and nothing is logged'
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1500)
    Assert-That (($gone -join ',') -eq 'Dell/UNUSED/UNUSED.EXE,Dell/A1/A1.EXE,HP/sp1/sp1.EXE') '2100 bytes and a limit of 1500: the file in no list goes first, then the one used 30 days ago, then the one used 20 days ago (another OEM), and no more'
    Assert-That ((Get-SizeCache) -eq 'B1,C1,SH') 'the file the old model shares with a newer one stays: it was used 10 days ago'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $big 'Dell') 'A1') 'A1.EXE.cacheinfo.json'))) 'the note beside a removed file is removed too'
    Assert-That (($script:Log -join "`n") -match '1 \[Cache\] Shared driver cache: above the size limit of 0[.,]00 GB -- removed the 3 file\(s\) used longest ago, 0[.,]00 GB \(Dell/UNUSED/UNUSED\.EXE, Dell/A1/A1\.EXE, HP/sp1/sp1\.EXE\)\. A model that still uses one downloads it again at its next build\.') 'the log says what was removed and why'
    Assert-That (-not ($script:Log -match 'hard links') -and -not ($script:Log -match 'is left, above')) 'nothing about hard links or a cache still above the limit when neither applies'
    Assert-That ((Test-Path -LiteralPath (Get-DATSharedDriverCacheReferencePath -Root $big -OEM 'Dell' -ModelKey 'Dell|A'))) 'the model''s list stays: it still counts, and downloads the file again at its next build'
    New-SizeCache
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 700 -KeepOEM 'Dell' -Keep @('C1/C1.EXE'))
    Assert-That ((Get-SizeCache) -eq 'C1' -and $gone.Count -eq 5 -and $gone[3] -eq 'Dell/B1/B1.EXE' -and $gone[4] -eq 'Dell/SH/SH.EXE') 'a limit of 700: everything older goes, oldest first (two used at the same time go in name order), and the file of the build that is running stays'
    New-SizeCache
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1000 -KeepOEM 'Dell' -Keep @('C1/C1.EXE', 'B1/B1.EXE', 'SH/SH.EXE'))
    Assert-That ((Get-SizeCache) -eq 'B1,C1,SH' -and $gone.Count -eq 3) 'the files of the build that is running are larger than the limit together (1400 over 1000): they all stay, the rest goes'
    Assert-That (($script:Log -join "`n") -match '2 \[Cache\] Shared driver cache: 0[.,]00 GB is left, above the size limit of 0[.,]00 GB -- 0[.,]00 GB belongs to the model being built and is kept') 'and the log warns that the cache is still above the limit, and why'
    New-SizeCache
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1900 -KeepOEM 'Dell' -Keep @('A1/A1.EXE'))
    Assert-That (($gone -join ',') -eq 'Dell/UNUSED/UNUSED.EXE,HP/sp1/sp1.EXE' -and (Get-SizeCache) -eq 'A1,B1,C1,SH') 'the oldest file is passed over when the running build uses it, and the next oldest goes instead'
    New-SizeCache
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1900 -KeepOEM 'HP' -Keep @('A1/A1.EXE'))
    Assert-That (($gone -join ',') -eq 'Dell/UNUSED/UNUSED.EXE,Dell/A1/A1.EXE') 'the files to keep are those of the OEM that is being built: the same name under another OEM is not kept'
    New-SizeCache
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 500 -KeepOEM 'Dell' -Keep @('C1/C1.EXE'))
    Assert-That ((Get-SizeCache) -eq '' -and $gone -contains 'Dell/C1/C1.EXE') 'one file larger than the whole limit (600 over 500) is removed even when the running build uses it'
    New-SizeCache
    $held = Lock-DATSharedDriverCacheEntry -Directory (Join-Path (Join-Path $big 'Dell') 'A1')
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1500)
    Unlock-DATSharedDriverCacheEntry -Lock $held
    Assert-That (($gone -join ',') -eq 'Dell/UNUSED/UNUSED.EXE,HP/sp1/sp1.EXE,Dell/B1/B1.EXE' -and (Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $big 'Dell') 'A1') 'A1.EXE'))) 'a file another build holds the lock of is left alone, and the next oldest goes instead'
    New-SizeCache
    Set-Content -LiteralPath (Get-DATSharedDriverCacheReferencePath -Root $big -OEM 'HP' -ModelKey 'HP|H') -Value '{ not json' -Encoding ASCII
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 100)
    Assert-That ($gone.Count -eq 0 -and (Get-SizeCache) -eq 'A1,B1,C1,SH,UNUSED,sp1' -and (($script:Log -join "`n") -match '2 \[Cache\] Shared driver cache: a model''s list of files could not be read -- the size limit is not applied this run')) 'a list that cannot be read (any OEM): nothing is removed, with a warning'
    New-SizeCache
    Set-Content -LiteralPath (Get-DATSharedDriverCacheReferencePath -Root $big -OEM 'Dell' -ModelKey 'Dell|A') -Encoding UTF8 -Value '{ "model": "Dell|A", "files": [ "A1/A1.EXE" ] }'
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1000)
    Assert-That ((Get-SizeCache) -eq 'A1,C1' -and $gone -notcontains 'Dell/A1/A1.EXE' -and $gone[0] -eq 'Dell/UNUSED/UNUSED.EXE') 'a list without a date counts as used now: its file stays while older files are enough'
    # A file a model's download folder still links to: removing it from the cache frees nothing yet
    New-SizeCache
    $modelDups = Join-Path (Join-Path $root 'SizeTemp') 'DUPs'
    $how = Copy-DATSharedDriverCacheFile -SourcePath (Join-Path (Join-Path (Join-Path $big 'Dell') 'A1') 'A1.EXE') -Destination (Join-Path $modelDups 'A1.EXE')
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 1500)
    Assert-That (($gone -join ',') -eq 'Dell/UNUSED/UNUSED.EXE,Dell/A1/A1.EXE,HP/sp1/sp1.EXE' -and (Get-Item -LiteralPath (Join-Path $modelDups 'A1.EXE')).Length -eq 400) 'a file that is linked into a model''s download folder is removed from the cache like any other, and the model''s own file is untouched'
    if ($canLink) {
        Assert-That ($how -eq 'HardLink' -and (($script:Log -join "`n") -match '1 \[Cache\] Shared driver cache: 0[.,]00 GB of that is still on the disk through hard links in the models'' download folders, and is freed when those folders are cleaned')) 'the log says that its disk space is not freed until the hard link in the model''s folder is gone'
        Assert-That ("$((Get-Item -LiteralPath (Join-Path $modelDups 'A1.EXE')).LinkType)" -ne 'HardLink') 'the model''s file is then the only name of the file'
    } else {
        Assert-That (-not ($script:Log -match 'hard links')) 'a copy in the model''s folder: nothing is said about hard links'
    }
    # The numbers in the log, with files large enough to show: 3 MB removed of which 2 MB still linked
    if (Test-Path -LiteralPath $big) { Remove-Item -LiteralPath $big -Recurse -Force }
    New-SizedFile 'Dell' 'M1' 2MB; New-SizedFile 'Dell' 'M2' 1MB; New-SizedFile 'Dell' 'M3' 11MB
    Set-DATSharedDriverCacheReference -Root $big -OEM 'Dell' -ModelKey 'Dell|A' -Entries @('M1/M1.EXE', 'M2/M2.EXE'); Set-SizeListAge 'Dell' 'Dell|A' 30
    Set-DATSharedDriverCacheReference -Root $big -OEM 'Dell' -ModelKey 'Dell|C' -Entries @('M3/M3.EXE')
    $how = Copy-DATSharedDriverCacheFile -SourcePath (Join-Path (Join-Path (Join-Path $big 'Dell') 'M1') 'M1.EXE') -Destination (Join-Path $modelDups 'M1.EXE')
    $script:Log.Clear()
    $gone = @(Remove-DATSharedDriverCacheOversize -Root $big -MaxBytes 11MB)
    $logText = $script:Log -join "`n"
    Assert-That ($gone.Count -eq 2 -and $logText -match 'above the size limit of 0[.,]01 GB -- removed the 2 file\(s\) used longest ago, 0[.,]00 GB') 'the sizes in the log are in GB with two decimals'
    if ($canLink) { Assert-That ($logText -match 'Shared driver cache: 0[.,]00 GB of that is still on the disk through hard links') 'only the linked file is counted as still on the disk' }

    Write-Host 'The size limit when a build stores its files'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
    $sizeData = Join-Path $root 'SizeData'; $sizeTemp = Join-Path $sizeData 'Temp'; $sizeCache = Join-Path $sizeData 'DriverCache'
    $realMaxSize = ${function:Get-DATSharedDriverCacheMaxSizeGB}
    # The setting is in whole GB; the test's files are a few hundred bytes, so the limit is given in bytes here
    function Get-DATSharedDriverCacheMaxSizeGB { $script:TestMaxBytes / 1GB }
    function New-BuildItems([string]$Model, [hashtable]$Sizes) {
        $folder = Join-Path (Join-Path $sizeTemp $Model) 'DUPs'
        New-Item -Path $folder -ItemType Directory -Force | Out-Null
        foreach ($key in $Sizes.Keys) { if (-not (Test-Path -LiteralPath (Join-Path $folder "$key.EXE"))) { [System.IO.File]::WriteAllBytes((Join-Path $folder "$key.EXE"), [byte[]]::new($Sizes[$key])) } }
        @($Sizes.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ FileName = "$_.EXE"; Name = $_; CacheKey = $_ } })
    }
    function Invoke-SizeBuild([string]$Model, [hashtable]$Sizes) {
        $items = New-BuildItems $Model $Sizes
        $folder = Join-Path (Join-Path $sizeTemp $Model) 'DUPs'
        $script:Log.Clear()
        $null = Restore-DATSharedDriverCacheFile -Items $items -DestinationDirectory $folder -OEM 'Dell' -ModelKey "Dell|$Model" -TempDirectory $sizeTemp
        $null = Save-DATSharedDriverCacheFile -Items $items -SourceDirectory $folder -OEM 'Dell' -TempDirectory $sizeTemp
    }
    function Get-BuildCache { @(Get-CacheFiles $sizeCache | Where-Object { $_ -like '*.EXE' } | ForEach-Object { ($_ -split '/')[1] }) -join ',' }
    $script:TestMaxBytes = 0
    Invoke-SizeBuild 'One' @{ P1 = 400; SH = 300 }
    Invoke-SizeBuild 'Two' @{ SH = 300; P2 = 500 }
    Assert-That ((Get-BuildCache) -eq 'P1,P2,SH' -and -not ($script:Log -match 'size limit')) 'no limit: two models'' files are all stored (1200 bytes), and the log does not mention a limit'
    $listOne = Get-DATSharedDriverCacheReferencePath -Root $sizeCache -OEM 'Dell' -ModelKey 'Dell|One'
    $script:TestMaxBytes = 1000
    Invoke-SizeBuild 'Two' @{ SH = 300; P2 = 500 }
    Assert-That ((Get-BuildCache) -eq 'P2,SH' -and (($script:Log -join "`n") -match 'above the size limit of .* removed the 1 file\(s\) used longest ago, .* \(Dell/P1/P1\.EXE\)')) 'a limit of 1000: the next build removes the other model''s own file, which was used longest ago'
    Assert-That ((Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $sizeTemp 'One') 'DUPs') 'P1.EXE')) -and (Test-Path -LiteralPath $listOne)) 'the file in that model''s own folder and its list are untouched'
    if ($canLink) { Assert-That (($script:Log -join "`n") -match 'still on the disk through hard links in the models'' download folders') 'and the log says its space is still held by the hard link there' }
    Invoke-SizeBuild 'One' @{ P1 = 400; SH = 300 }
    Assert-That ((Get-BuildCache) -eq 'P1,SH' -and (($script:Log -join "`n") -match 'stored 1 downloaded file\(s\)') -and (($script:Log -join "`n") -match 'removed the 1 file\(s\) used longest ago, .* \(Dell/P2/P2\.EXE\)')) 'when the first model is built again its file is stored again, and now the other model''s own file is the oldest and goes: the file both use stays throughout'
    Invoke-SizeBuild 'Three' @{ P3 = 1200; P4 = 100 }
    Assert-That ((Get-BuildCache) -notmatch 'P3' -and (Get-BuildCache) -match 'P4' -and (($script:Log -join "`n") -match '2 \[Dell\] Shared driver cache: P3\.EXE \(0[.,]00 GB\) is larger than the size limit of the cache \(0[.,]00 GB\) -- it is not stored')) 'a file that is larger than the whole limit (1200 over 1000) is not stored, with a warning; the model''s other file is'
    Assert-That ((Get-Item -LiteralPath (Join-Path (Join-Path (Join-Path $sizeTemp 'Three') 'DUPs') 'P3.EXE')).Length -eq 1200) 'the build keeps its own copy of the large file and goes on'
    $script:TestMaxBytes = 600
    Invoke-SizeBuild 'One' @{ P1 = 400; SH = 300 }
    Assert-That ((Get-BuildCache) -eq 'P1,SH' -and (($script:Log -join "`n") -match '2 \[Cache\] Shared driver cache: .* is left, above the size limit of .* belongs to the model being built and is kept')) 'a limit below what the model being built needs (700 over 600): its files stay during the build, everything else goes, and the log warns'
    $script:TestMaxBytes = 0
    Invoke-SizeBuild 'Two' @{ SH = 300; P2 = 500 }
    Assert-That ((Get-BuildCache) -eq 'P1,P2,SH') 'the limit taken away again: nothing more is removed'
    Set-Item -Path function:Get-DATSharedDriverCacheMaxSizeGB -Value $realMaxSize

    Write-Host 'HP SoftPaqs: the hash in the CVA file'
    $cvaDir = Join-Path $root 'Cva'
    foreach ($n in '170001', '170002', '170003', '170004', '170005', '170006') { New-TestFile (Join-Path $cvaDir "SP$n.exe") "SoftPaq $n" }
    $md5 = { param($n) (Get-FileHash -LiteralPath (Join-Path $cvaDir "SP$n.exe") -Algorithm MD5).Hash }
    # What HPCMSL returns for a CVA file: a table of sections, each a table of keys
    $script:Cva = @{
        '170001' = @{ 'Software Title' = @{ US = 'Graphics' }; 'Softpaq' = @{ SoftpaqNumber = 'SP170001'; SoftPaqMD5 = (& $md5 '170001'); SoftPaqSHA256 = (Get-Sha (Join-Path $cvaDir 'SP170001.exe')).ToLower() } }
        '170002' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170002'; SoftPaqMD5 = (& $md5 '170002') } }
        '170003' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170003'; SoftPaqSHA256 = ('0' * 64) } }
        '170004' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170004' }; 'General' = @{ Version = '1.0' } }
        '170006' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170006'; SoftPaqMD5 = ('f' * 32); SoftPaqSHA256 = (Get-Sha (Join-Path $cvaDir 'SP170006.exe')) } }
    }
    function Get-HPSoftpaqMetadata { param($Number, $MaxRetries) if (-not $script:Cva.ContainsKey("$Number")) { throw 'the CVA file was not found' }; $script:Cva["$Number"] }
    $found = Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170001']
    Assert-That ($found.Algorithm -eq 'SHA256' -and $found.Hash -eq (Get-Sha (Join-Path $cvaDir 'SP170001.exe'))) 'SHA256 is taken before MD5, from the Softpaq section'
    $found = Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170002']
    Assert-That ($found.Algorithm -eq 'MD5' -and $found.Hash -eq (& $md5 '170002')) 'MD5 when the CVA file has no SHA256'
    Assert-That ($null -eq (Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170004']) -and $null -eq (Get-DATHPSoftPaqCvaHash -Meta $null)) 'no hash in the CVA file, or no CVA file: nothing'
    Assert-That ($null -eq (Get-DATHPSoftPaqCvaHash -Meta @{ 'Softpaq' = @{ SoftPaqSHA256 = 'not a hash'; SoftPaqMD5 = '1234' } })) 'a value that is not a hash of the right length is not used'
    $script:Log.Clear()
    $bad = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs @('170001', '170002', '170003', '170004', '170005', '170006', '179999') -Directory $cvaDir)
    Assert-That (($bad -join ',') -eq 'SP170003') 'only the SoftPaq whose hash differs from its CVA file is refused'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $cvaDir 'SP170003.exe'))) 'and it is deleted, so it is neither run nor stored'
    Assert-That (@('170001', '170002', '170004', '170005', '170006' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $cvaDir "SP$_.exe")) }).Count -eq 0) 'the others are left in place'
    $logText = $script:Log -join "`n"
    Assert-That ($logText -match '3 \[HP\] SP170003 does not match the hash in its CVA file \(SHA256 ') 'the log says which SoftPaq failed, as an error'
    Assert-That ($logText -match '2 \[HP\] SP170004 CVA file has no hash -- only HP''s signature is checked') 'a CVA file without a hash: a warning, the signature is the check'
    Assert-That ($logText -match '2 \[HP\] SP170005 CVA file could not be read \(the CVA file was not found\)') 'a CVA file that cannot be read: a warning'
    Assert-That ($logText -match '1 \[HP\] CVA hash verified for 3 of 7 SoftPaq\(s\)') 'the log says how many were verified (a SoftPaq that was not downloaded is not looked up)'
    Assert-That ($logText -notmatch 'SP179999') 'a SoftPaq that is not in the folder is left alone'
    $bad = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs @() -Directory $cvaDir)
    Assert-That ($bad.Count -eq 0) 'no SoftPaqs: nothing to refuse'
    # A refused SoftPaq also leaves the cache, with the call the build makes
    $hpRefused = [pscustomobject]@{ FileName = 'SP170003.exe'; Name = 'SP170003'; CacheKey = (Get-DATSharedDriverCacheKey -OEM 'HP' -Identifier '170003') }
    New-TestFile (Join-Path (Join-Path $hpCache 'sp170003') 'SP170003.exe') 'SoftPaq 170003, wrong from the start'
    Remove-DATSharedDriverCacheFile -Items @(@($hpRefused) | Where-Object { @('SP170003') -contains $_.Name }) -OEM 'HP' -TempDirectory $temp
    Assert-That (-not (Test-Path -LiteralPath (Join-Path (Join-Path $hpCache 'sp170003') 'SP170003.exe'))) 'a SoftPaq that was wrong when it was stored is removed from the cache'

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
    foreach ($build in @(@{ Name = 'Dell'; Text = $dell; Key = '$manifestKeyEarly'; Gate = '$entryEarly = ' }, @{ Name = 'Lenovo'; Text = $lenovo; Key = '$manifestKey'; Gate = '$manifest = Get-DATLenovoLatestManifest' }, @{ Name = 'HP'; Text = $hp; Key = '$spCadenceKey'; Gate = '$spCadenceEntry = ' })) {
        $line = "if (Test-DATSharedDriverCacheEnabled) { Update-DATSharedDriverCacheReference -OEM '$($build.Name)' -ModelKey $($build.Key) -TempDirectory `$TempDirectory }"
        $at = $build.Text.IndexOf($line)
        Assert-That ($at -gt 0 -and $at -lt $build.Text.IndexOf($build.Gate) -and $at -lt $build.Text.IndexOf('update cadence for $Model')) "$($build.Name): the model's list is marked as used before the build can end early, and only with the setting on"
    }
    $hashAt = $hp.IndexOf('$hpHashFailed = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs $successfulIDs -Directory $HPTempDirectory)')
    Assert-That ($hashAt -gt $hp.IndexOf('HP SoftPaq signature check failed for $Model') -and $hashAt -lt $hp.IndexOf('Step 2c: Scan every SoftPaq with Defender') -and $hashAt -lt $hp.IndexOf('Save-DATSharedDriverCacheFile -Items $hpCacheItems')) 'HP: the CVA hash is compared after the signature check, before the Defender scan and before anything is stored or run'
    Assert-That ($hp -match '(?m)^            \$hpHashFailed = @\(Test-DATHPSoftPaqCvaHash [^\n]+\s+if \(\$hpHashFailed\.Count -gt 0\) \{\s+if \(\$hpCacheItems\) \{ Remove-DATSharedDriverCacheFile -Items @\(\$hpCacheItems \| Where-Object \{ \$hpHashFailed -contains \$_\.Name \}\)[^\n]+\s+Write-DATLogEntry [^\n]+\s+throw "HP SoftPaq hash check failed for \$Model') 'HP: the comparison is the build''s own (with the cache on or off), and with the cache on a SoftPaq that fails is removed from the cache before the model stops'

    Write-Host 'The window: the setting, the days and the largest size in Common Settings'
    $uiDir = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'UI'
    $xamlText = Get-Content -LiteralPath (Join-Path $uiDir 'MainWindow.xaml') -Raw
    $xaml = [xml]$xamlText
    $named = @{}
    foreach ($node in $xaml.SelectNodes('//*')) { $n = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml'); if ($n) { $named[$n] = 1 + [int]$named[$n] } }
    Assert-That (@('chk_SharedDriverCache', 'txt_SharedDriverCacheRetentionDays', 'txt_SharedDriverCacheMaxSizeGB', 'grid_SharedDriverCacheLimits', 'lbl_SharedDriverCacheHint' | Where-Object { $named[$_] -ne 1 }).Count -eq 0) 'the window has the toggle, the two number fields, their rows and the hint, each once'
    Assert-That (@($named.Keys | Where-Object { $_ -like 'cmb_SharedDriverCache*' -or $_ -eq 'grid_SharedDriverCacheRetention' -or $_ -eq 'lbl_SharedDriverCacheRetentionHint' }).Count -eq 0) 'the list of fixed choices is gone'
    $toggle = $xaml.SelectSingleNode("//*[@*[local-name()='Name']='chk_SharedDriverCache']")
    $daysBox = $xaml.SelectSingleNode("//*[@*[local-name()='Name']='txt_SharedDriverCacheRetentionDays']")
    $sizeBox = $xaml.SelectSingleNode("//*[@*[local-name()='Name']='txt_SharedDriverCacheMaxSizeGB']")
    Assert-That ($toggle.IsChecked -eq 'False' -and $daysBox.IsEnabled -eq 'False' -and $sizeBox.IsEnabled -eq 'False') 'off by default, and the two fields are disabled while it is off'
    Assert-That ($daysBox.LocalName -eq 'TextBox' -and $daysBox.Text -eq '90' -and $daysBox.MaxLength -eq '4') 'the days are a text field: 90 by default, four digits at most'
    Assert-That ($sizeBox.LocalName -eq 'TextBox' -and $sizeBox.Text -eq '0' -and $sizeBox.MaxLength -eq '5') 'the largest size is a text field: 0 (no limit) by default, five digits at most'
    Assert-That ($xamlText.IndexOf('x:Name="chk_SharedDriverCache"') -gt $xamlText.IndexOf('x:Name="chk_CleanTempOnExit"') -and $xamlText.IndexOf('x:Name="txt_SharedDriverCacheMaxSizeGB"') -lt $xamlText.IndexOf('<!-- DAT API Catalog Source -->') -and
        $xamlText.IndexOf('x:Name="txt_SharedDriverCacheMaxSizeGB"') -gt $xamlText.IndexOf('x:Name="txt_SharedDriverCacheRetentionDays"')) 'they are in the storage card, below Clean temporary storage on exit, the size next to the days'
    # The block of the window's code that loads and saves the three values, run with stand-ins for the controls
    $uiText = Get-Content -LiteralPath (Join-Path $uiDir 'MainApplication.ps1') -Raw
    $blockStart = $uiText.IndexOf("`$chk_SharedDriverCache = `$Window.FindName('chk_SharedDriverCache')")
    $blockEnd = $uiText.IndexOf("    Update-DATSharedDriverCacheState`n}", $blockStart)
    if ($blockEnd -lt 0) { $blockEnd = $uiText.IndexOf("    Update-DATSharedDriverCacheState`r`n}", $blockStart) }
    Assert-That ($blockStart -gt 0 -and $blockEnd -gt $blockStart) 'the window''s code has the block for the controls'
    $block = $uiText.Substring($blockStart, $uiText.IndexOf('}', $blockEnd) + 1 - $blockStart)
    $script:Saved = [System.Collections.Generic.List[string]]::new()
    function Set-DATRegistryValue { param($Name, $Value, $Type) $script:Saved.Add("$Name=$Value ($Type)"); $global:TestRegistry | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }
    function Write-DATActivityLog { param($Message, $Level) $script:Log.Add("activity $Message") }
    function New-TestControl([string]$Text = '') {
        $control = [pscustomobject]@{ IsChecked = $false; IsEnabled = $false; Opacity = 0.4; Text = $Text; Handler = $null; Typing = $null }
        $control | Add-Member -MemberType ScriptMethod -Name Add_Click -Value { param($h) $this.Handler = $h }
        $control | Add-Member -MemberType ScriptMethod -Name Add_LostFocus -Value { param($h) $this.Handler = $h }
        $control | Add-Member -MemberType ScriptMethod -Name Add_PreviewTextInput -Value { param($h) $this.Typing = $h }
        $control
    }
    function Open-TestWindow($Registry) {
        $global:TestRegistry = $Registry
        $script:Saved.Clear()
        $script:Controls = @{ chk_SharedDriverCache = (New-TestControl); txt_SharedDriverCacheRetentionDays = (New-TestControl '90'); txt_SharedDriverCacheMaxSizeGB = (New-TestControl '0')
            grid_SharedDriverCacheLimits = (New-TestControl); lbl_SharedDriverCacheHint = (New-TestControl) }
        $Window = [pscustomobject]@{ }
        $Window | Add-Member -MemberType ScriptMethod -Name FindName -Value { param($n) $script:Controls[$n] }
        . ([scriptblock]::Create($block))
    }
    function Set-TestText($Control, [string]$Text) { $Control.Text = $Text; & $Control.Handler }
    . Open-TestWindow ([pscustomobject]@{ })
    $c = $script:Controls; $days = $c.txt_SharedDriverCacheRetentionDays; $size = $c.txt_SharedDriverCacheMaxSizeGB
    Assert-That ($c.chk_SharedDriverCache.IsChecked -eq $false -and $days.IsEnabled -eq $false -and $size.IsEnabled -eq $false -and $c.grid_SharedDriverCacheLimits.Opacity -eq 0.4) 'no saved values: the toggle is off and the two fields are disabled and dimmed'
    Assert-That ($days.Text -eq '90' -and $size.Text -eq '0' -and $script:Saved.Count -eq 0) 'the fields show 90 days and no size limit, and opening the window saves nothing'
    $c.chk_SharedDriverCache.IsChecked = $true; & $c.chk_SharedDriverCache.Handler
    Assert-That (($script:Saved -join ';') -eq 'SharedDriverCache=1 (DWord)' -and $days.IsEnabled -eq $true -and $size.IsEnabled -eq $true -and $c.grid_SharedDriverCacheLimits.Opacity -eq 1.0) 'switching it on saves SharedDriverCache = 1 and enables the fields'
    & $days.Handler; & $size.Handler
    Assert-That ($script:Saved.Count -eq 1) 'leaving a field without changing it saves nothing'
    Set-TestText $days '45'
    Assert-That ($script:Saved[-1] -eq 'SharedDriverCacheRetentionDays=45 (DWord)' -and $c.lbl_SharedDriverCacheHint.Text -eq '') 'any number of days can be typed: 45 saves SharedDriverCacheRetentionDays = 45'
    foreach ($typed in '1', '400', '9999', '0') {
        Set-TestText $days $typed
        Assert-That ($script:Saved[-1] -eq "SharedDriverCacheRetentionDays=$typed (DWord)") "$typed days is saved$(if ($typed -eq '0') { ' (never)' })"
    }
    Set-TestText $days ' 0030 '
    Assert-That ($script:Saved[-1] -eq 'SharedDriverCacheRetentionDays=30 (DWord)' -and $days.Text -eq '30') 'spaces and leading zeros are tidied: 0030 is saved and shown as 30'
    $before = $script:Saved.Count
    foreach ($typed in '', 'soon', '-5', '4.5', '10000', '12 days', '99999999999') {
        Set-TestText $days $typed
        Assert-That ($script:Saved.Count -eq $before -and $days.Text -eq '30' -and $c.lbl_SharedDriverCacheHint.Text -match "^The number of days must be a whole number from 0 to 9999\. '.*' was not saved; the value is still 30\.$") "'$typed' is not saved: the field goes back to 30 and the hint says why"
    }
    Set-TestText $days '60'
    Assert-That ($c.lbl_SharedDriverCacheHint.Text -eq '' -and $script:Saved[-1] -eq 'SharedDriverCacheRetentionDays=60 (DWord)') 'a valid number clears the hint'
    Set-TestText $size '20'
    Assert-That ($script:Saved[-1] -eq 'SharedDriverCacheMaxSizeGB=20 (DWord)' -and (($script:Log -join "`n") -match 'activity Shared driver cache: the size limit is 20 GB')) 'typing 20 saves SharedDriverCacheMaxSizeGB = 20'
    $before = $script:Saved.Count
    foreach ($typed in 'big', '1.5', '100000', '-1') {
        Set-TestText $size $typed
        Assert-That ($script:Saved.Count -eq $before -and $size.Text -eq '20' -and $c.lbl_SharedDriverCacheHint.Text -match '^The largest size in GB must be a whole number from 0 to 99999\.') "size '$typed' is not saved: the field goes back to 20 and the hint says why"
    }
    Set-TestText $size '0'
    Assert-That ($script:Saved[-1] -eq 'SharedDriverCacheMaxSizeGB=0 (DWord)' -and (($script:Log -join "`n") -match 'activity Shared driver cache: no size limit')) '0 takes the size limit away'
    $typing = { param($control, $text) $e = [pscustomobject]@{ Text = $text; Handled = $false }; & $control.Typing $null $e; $e.Handled }
    Assert-That ((& $typing $days 'a') -and (& $typing $size '-') -and (& $typing $size '.') -and -not (& $typing $days '7') -and -not (& $typing $size '0')) 'only digits can be typed in the two fields'
    $c.chk_SharedDriverCache.IsChecked = $false; & $c.chk_SharedDriverCache.Handler
    Assert-That ($script:Saved[-1] -eq 'SharedDriverCache=0 (DWord)' -and $days.IsEnabled -eq $false -and $size.IsEnabled -eq $false) 'switching it off saves 0 and disables the fields'
    . Open-TestWindow ([pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheRetentionDays = 45; SharedDriverCacheMaxSizeGB = 250 })
    $c = $script:Controls
    Assert-That ($c.chk_SharedDriverCache.IsChecked -eq $true -and $c.txt_SharedDriverCacheRetentionDays.IsEnabled -eq $true -and $c.txt_SharedDriverCacheRetentionDays.Text -eq '45' -and $c.txt_SharedDriverCacheMaxSizeGB.Text -eq '250' -and $script:Saved.Count -eq 0) 'saved values are shown when the window opens (on, 45 days, 250 GB), and nothing is saved again'
    Assert-That ((Get-DATSharedDriverCacheRetentionDays) -eq 45 -and (Get-DATSharedDriverCacheMaxSizeGB) -eq 250) 'the build reads the same two values'
    . Open-TestWindow ([pscustomobject]@{ SharedDriverCache = 1; SharedDriverCacheRetentionDays = 'soon'; SharedDriverCacheMaxSizeGB = -4 })
    $c = $script:Controls
    Assert-That ($c.txt_SharedDriverCacheRetentionDays.Text -eq '90' -and $c.txt_SharedDriverCacheMaxSizeGB.Text -eq '0' -and (Get-DATSharedDriverCacheRetentionDays) -eq 90 -and (Get-DATSharedDriverCacheMaxSizeGB) -eq 0 -and $script:Saved.Count -eq 0) 'values in the registry that are not numbers from 0: the window shows the defaults the build uses, and does not overwrite them'
    $global:TestRegistry = [pscustomobject]@{ SharedDriverCache = 1 }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host "$($script:failed) check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
