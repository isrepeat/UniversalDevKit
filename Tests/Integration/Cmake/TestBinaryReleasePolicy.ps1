param([string]$CMake)

$env:DOTNET_CLI_UI_LANGUAGE = 'en-US'
$env:VSLANG = '1033'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$ErrorActionPreference = 'Stop'
$repository = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
if (-not $CMake) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    $CMake = @(& $vswhere -latest -products '*' -find 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe')[0]
}
. (Join-Path $repository 'Scripts/PowerShell/ArtifactDirectories.ps1')
$run = Reset-UdkArtifactDirectory -Root (Join-Path $repository '!artifacts/tests') -Path (Join-Path $repository '!artifacts/tests/TestBinaryReleasePolicy')
$fixture = Join-Path $repository 'Tests/Fixtures/BinaryReleasePolicy/Check.cmake'
function CheckCase([string[]]$Options, [string]$ExpectedError) {
    $ErrorActionPreference = 'Continue'
    $output = & $CMake "-DREPOSITORY=$repository" "-DWORKSPACE=$run" '-DRUNTIME=Dynamic' @Options -P $fixture 2>&1
    $code = $LASTEXITCODE
    if ($ExpectedError) {
        if ($code -eq 0 -or ($output -join "`n") -notmatch $ExpectedError) { throw "Expected rejection: $ExpectedError; $output" }
    }
    elseif ($code -ne 0) { throw "Unexpected failure: $output" }
}
# Both CRTs and reuse of the same identity should succeed.
CheckCase @() ''
CheckCase @() ''
CheckCase @('-DRUNTIME=Static') ''
$rules = '-DTEST_RULES=19.48.1.0|19.49.4.0 - 19.49.6.3|19.50.7.*|19.51.*|19.52.37029.0-19.52.*'
foreach ($version in '19.48.1.0','19.49.4.0','19.49.5.9','19.49.6.3','19.50.7.2','19.51.15.0','19.52.37029.0','19.52.37032.0') {
    CheckCase @($rules, "-DACTUAL_VERSION=$version") ''
}
foreach ($version in '19.48.1.1','19.49.3.9','19.49.6.4','19.50.8.0','19.52.37028.9','19.53.0.0','19.510.0.0') {
    CheckCase @($rules, "-DACTUAL_VERSION=$version") 'release compilerVersions mismatch'
}
CheckCase @('-DTEST_RULES=19.52.37029.0') 'release compilerVersions mismatch'
$guardFile = Join-Path $run 'CompilerGuard.g.cpp'
CheckCase @($rules, "-DGUARD_FILE=$guardFile") ''
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
$compiler = @(& $vswhere -latest -products '*' -find 'VC/Tools/MSVC/*/bin/Hostx64/x64/cl.exe')[0]
if (!$compiler) { throw 'MSVC is required to verify the generated guard.' }
# Compare the generated preprocessor guard with the CMake matcher at each boundary.
foreach ($case in @(
    @('1948','194800001','1',$false), @('1949','194900006','3',$true),
    @('1949','194900006','4',$false), @('1950','195000007','9',$true),
    @('1951','195100000','0',$true), @('1952','195237028','9',$false),
    @('1952','195237029','0',$true), @('1952','195237032','0',$true),
    @('1953','195300000','0',$false)
)) {
    try {
        $ErrorActionPreference = 'Continue'
        $diagnostic = & $compiler /nologo /EP "/D_MSC_VER=$($case[0])" "/D_MSC_FULL_VER=$($case[1])" "/D_MSC_BUILD=$($case[2])" $guardFile 2>&1
    } finally {
        $ErrorActionPreference = 'Stop'
    }
    if (($LASTEXITCODE -eq 0) -ne $case[3] -or (!$case[3] -and ($diagnostic -join "`n") -notmatch 'compiler outside test range')) {
        throw "Unexpected native guard result for $case : $diagnostic"
    }
}
CheckCase @('-DTEST_RULES=19.52.*|19.52.37029.0 - 19.52.*') ''
foreach ($invalid in '', '19.5*', '19.*.37029', '19.53.0.0 - 19.52.*') {
    CheckCase @("-DTEST_RULES=$invalid") 'compilerVersions'
}
foreach ($field in @('platforms', 'architectures', 'compilerIds', 'compilerVersions', 'toolsets', 'runtimes', 'configurations', 'variants')) {
    CheckCase @("-DREJECT_FIELD=$field") "release $field mismatch"
}
# Change each parameter at the same guard that UDK uses.
foreach ($case in @('Compiler', 'CompilerVersion', 'Architecture', 'Runtime')) {
    CheckCase @("-DIDENTITY_CASE=$case") 'compiler/architecture/runtime changed'
}
Write-Output 'Binary release policy and build identity checks passed.'