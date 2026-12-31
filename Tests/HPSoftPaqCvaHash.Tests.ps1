<#
    Tests for the comparison of an HP SoftPaq with the hash HP publishes in its CVA file
    (SoftPaqSHA256, or SoftPaqMD5): the two functions, where the HP SoftPaqs build calls them, and
    the build's own lines from the signature check to the Defender scan, run as they stand with
    made-up SoftPaqs and a made-up CVA table in place of HPCMSL.
    Plain PowerShell, no Pester needed. Runs in Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -File .\Tests\HPSoftPaqCvaHash.Tests.ps1
    Nothing is downloaded and HPCMSL is not needed: the files are a few made-up bytes.
#>
$ErrorActionPreference = 'Stop'
$psm1 = Join-Path (Join-Path (Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'Driver Automation Tool') 'Modules') 'DriverAutomationToolCore') 'DriverAutomationToolCore.psm1'
$real = @('Get-DATHPSoftPaqCvaHash', 'Test-DATHPSoftPaqCvaHash', 'Get-DATHPMetaValue', 'Get-DATVerificationHash')
$tree = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $psm1), [ref]$null, [ref]$null)
$moduleFunctions = @{}
foreach ($f in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $moduleFunctions[$f.Name] = $f.Extent.Text }
foreach ($name in $real) { . ([scriptblock]::Create($moduleFunctions[$name])) }

$script:failed = 0
function Assert-That([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Host "  ok    $What" } else { Write-Host "  FAIL  $What" -ForegroundColor Red; $script:failed++ }
}

# Stand-ins: the log, HPCMSL's metadata call and the signature check
$script:Log = [System.Collections.Generic.List[string]]::new()
function Write-DATLogEntry { param($Value, $Severity, [switch]$UpdateUI) $script:Log.Add("$Severity $Value") }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Get-Md5([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash }
function Get-HPSoftpaqMetadata { param($Number, $MaxRetries) if (-not $script:Cva.ContainsKey("$Number")) { throw 'the CVA file was not found' }; $script:Cva["$Number"] }

$root = Join-Path ([IO.Path]::GetTempPath()) ("dat-hpcvahash-" + [guid]::NewGuid())
New-Item -Path $root -ItemType Directory -Force | Out-Null

# What HPCMSL returns for a CVA file: a table of sections, each a table of keys
function New-SoftPaqFolder([string]$Folder) {
    New-Item -Path $Folder -ItemType Directory -Force | Out-Null
    foreach ($n in '170001', '170002', '170003', '170004', '170005', '170006') { Set-Content -LiteralPath (Join-Path $Folder "SP$n.exe") -Value "SoftPaq $n" -Encoding ASCII }
    $script:Cva = @{
        '170001' = @{ 'Software Title' = @{ US = 'Graphics' }; 'Softpaq' = @{ SoftpaqNumber = 'SP170001'; SoftPaqMD5 = (Get-Md5 (Join-Path $Folder 'SP170001.exe')); SoftPaqSHA256 = (Get-Sha (Join-Path $Folder 'SP170001.exe')).ToLower() } }
        '170002' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170002'; SoftPaqMD5 = (Get-Md5 (Join-Path $Folder 'SP170002.exe')) } }
        '170003' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170003'; SoftPaqSHA256 = ('0' * 64) } }
        '170004' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170004' }; 'General' = @{ Version = '1.0' } }
        '170006' = @{ 'Softpaq' = @{ SoftpaqNumber = 'SP170006'; SoftPaqMD5 = ('f' * 32); SoftPaqSHA256 = (Get-Sha (Join-Path $Folder 'SP170006.exe')) } }
    }
}

try {
    Write-Host 'The hash in the CVA file'
    $cvaDir = Join-Path $root 'Cva'
    New-SoftPaqFolder $cvaDir
    $found = Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170001']
    Assert-That ($found.Algorithm -eq 'SHA256' -and $found.Hash -eq (Get-Sha (Join-Path $cvaDir 'SP170001.exe'))) 'SHA256 is taken before MD5, from the Softpaq section'
    $found = Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170002']
    Assert-That ($found.Algorithm -eq 'MD5' -and $found.Hash -eq (Get-Md5 (Join-Path $cvaDir 'SP170002.exe'))) 'MD5 when the CVA file has no SHA256'
    Assert-That ($null -eq (Get-DATHPSoftPaqCvaHash -Meta $script:Cva['170004']) -and $null -eq (Get-DATHPSoftPaqCvaHash -Meta $null)) 'no hash in the CVA file, or no CVA file: nothing'
    Assert-That ($null -eq (Get-DATHPSoftPaqCvaHash -Meta @{ 'Softpaq' = @{ SoftPaqSHA256 = 'not a hash'; SoftPaqMD5 = '1234' } })) 'a value that is not a hash of the right length is not used'
    $spaced = Get-DATHPSoftPaqCvaHash -Meta @{ 'Softpaq' = @{ SoftPaqMD5 = 'AB:CD:EF:01:23:45:67:89:ab:cd:ef:01:23:45:67:89' } }
    Assert-That ($spaced.Algorithm -eq 'MD5' -and $spaced.Hash -eq 'ABCDEF0123456789ABCDEF0123456789') 'separators in the value are ignored, and the case'

    Write-Host 'Comparing the downloaded SoftPaqs'
    $script:Log.Clear()
    $bad = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs @('170001', '170002', '170003', '170004', '170005', '170006', '179999') -Directory $cvaDir)
    Assert-That (($bad -join ',') -eq 'SP170003') 'only the SoftPaq whose hash differs from its CVA file is refused'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $cvaDir 'SP170003.exe'))) 'and it is deleted, so it is never run'
    Assert-That (@('170001', '170002', '170004', '170005', '170006' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $cvaDir "SP$_.exe")) }).Count -eq 0) 'the others are left in place'
    $logText = $script:Log -join "`n"
    Assert-That ($logText -match '3 \[HP\] SP170003 does not match the hash in its CVA file \(SHA256 ') 'the log says which SoftPaq failed, as an error'
    Assert-That ($logText -match '2 \[HP\] SP170004 CVA file has no hash -- only HP''s signature is checked') 'a CVA file without a hash: a warning, the signature is the check'
    Assert-That ($logText -match '2 \[HP\] SP170005 CVA file could not be read \(the CVA file was not found\)') 'a CVA file that cannot be read: a warning'
    Assert-That ($logText -match '1 \[HP\] CVA hash verified for 3 of 7 SoftPaq\(s\)') 'the log says how many were verified'
    Assert-That ($logText -notmatch 'SP179999') 'a SoftPaq that is not in the folder is not looked up'
    Assert-That (@(Test-DATHPSoftPaqCvaHash -SoftPaqIDs @() -Directory $cvaDir).Count -eq 0) 'no SoftPaqs: nothing to refuse'
    # A hash that cannot be computed (MD5 on a FIPS host): the signature stays the only check
    $realHash = ${function:Get-DATVerificationHash}
    function Get-DATVerificationHash { param($FilePath, $Algorithm) $null }
    $script:Log.Clear()
    $bad = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs @('170002') -Directory $cvaDir)
    Assert-That ($bad.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $cvaDir 'SP170002.exe')) -and (($script:Log -join "`n") -match '2 \[HP\] SP170002 MD5 hash could not be computed -- only HP''s signature is checked')) 'a hash that cannot be computed: a warning, the SoftPaq is kept'
    Set-Item -Path function:Get-DATVerificationHash -Value $realHash

    Write-Host 'Where the HP SoftPaqs build compares it'
    $hp = $moduleFunctions['Invoke-DATOEMDownloadModule']
    $callLine = '$hpHashFailed = @(Test-DATHPSoftPaqCvaHash -SoftPaqIDs $successfulIDs -Directory $HPTempDirectory)'
    $hashAt = $hp.IndexOf($callLine)
    Assert-That ($hashAt -gt 0 -and $hp.IndexOf($callLine, $hashAt + 1) -lt 0) 'the build compares the hash in one place'
    Assert-That ($hashAt -gt $hp.IndexOf('HP SoftPaq signature check failed for $Model') -and $hashAt -lt $hp.IndexOf('Step 2c: Scan every SoftPaq with Defender') -and $hashAt -lt $hp.IndexOf('Step 3: Extract and copy INF-targeted drivers')) 'after the signature check, before the Defender scan and before any SoftPaq is run'
    Assert-That ($hp -match '(?m)^            \$hpHashFailed = @\(Test-DATHPSoftPaqCvaHash [^\n]+\s+if \(\$hpHashFailed\.Count -gt 0\) \{\s+(?:[^\n]*SharedDriverCache[^\n]*\s+)?Write-DATLogEntry [^\n]+ -Severity 3\s+throw "HP SoftPaq hash check failed for \$Model') 'for every HP SoftPaqs build (behind no setting), and a SoftPaq that fails stops the model'

    Write-Host 'The build''s own lines, from the signature check to the Defender scan'
    $from = $hp.IndexOf('$unsignedSoftPaqs = @()'); $to = $hp.IndexOf('# -- Step 2c: Scan every SoftPaq with Defender')
    $step = [scriptblock]::Create($hp.Substring($from, $to - $from))
    function Test-DATFileSignature { param($FilePath, $AllowedPublishers, $Context) $script:Unsigned -notcontains (Split-Path $FilePath -Leaf) }
    # The shared driver cache, on the branch that has it, is off here
    function Test-DATSharedDriverCacheEnabled { $false }
    function Invoke-Step([string[]]$Ids, [string]$Folder) {
        $successfulIDs = $Ids; $HPTempDirectory = $Folder; $Model = 'HP EliteBook 840 G11'; $hpCacheItems = $null
        $script:Log.Clear()
        try { . $step; return '' } catch { return $_.Exception.Message }
    }
    $buildDir = Join-Path $root 'Build1'; New-SoftPaqFolder $buildDir; $script:Unsigned = @()
    $thrown = Invoke-Step @('170001', '170002', '170004', '170005', '170006') $buildDir
    Assert-That ($thrown -eq '' -and @(Get-ChildItem -LiteralPath $buildDir -Filter 'SP*.exe').Count -eq 6) 'SoftPaqs that match (or have no hash to compare with): the build goes on and every file is kept'
    Assert-That (($script:Log -join "`n") -match '1 \[HP\] CVA hash verified for 3 of 5 SoftPaq\(s\)') 'and the log says how many were verified'
    $thrown = Invoke-Step @('170001', '170002', '170003', '170004') $buildDir
    Assert-That ($thrown -eq 'HP SoftPaq hash check failed for HP EliteBook 840 G11 -- SP170003 do not match HP''s CVA file') 'a SoftPaq that differs from its CVA file stops the model'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $buildDir 'SP170003.exe')) -and (Test-Path -LiteralPath (Join-Path $buildDir 'SP170001.exe'))) 'it is deleted before anything is run, the others stay for the next build'
    Assert-That (($script:Log -join "`n") -match '3 \[HP\] Refusing to run 1 SoftPaq\(s\) that do not match the hash in HP''s CVA file: SP170003\. They were deleted without being run; the next build downloads them again\.') 'the log says why, as an error'
    $buildDir = Join-Path $root 'Build2'; New-SoftPaqFolder $buildDir; $script:Unsigned = @('SP170001.exe')
    $thrown = Invoke-Step @('170001', '170003') $buildDir
    Assert-That ($thrown -match '^HP SoftPaq signature check failed' -and (Test-Path -LiteralPath (Join-Path $buildDir 'SP170003.exe')) -and (($script:Log -join "`n") -notmatch 'CVA')) 'a SoftPaq that is not signed by HP stops the model first, as before: the hash is not looked up'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host "$($script:failed) check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
