[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Sdk,
    # Local file for failing tool output. Callers decide whether it is safe to publish.
    [string]$DiagnosticsPath
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$scenario = Split-Path (Split-Path $Project -Parent) -Leaf
$resultDir = 'build/ci/obj/results'
$null = New-Item $resultDir -ItemType Directory -Force
$result = [ordered]@{
    scenario = $scenario; sdk = $Sdk; commit = $env:SAMPLE_SHA
    phase = 'sdk-selection'; status = 'failed'; exitCode = $null
    diagnosticCodes = @(); tests = $null
}
$codes = [Collections.Generic.SortedSet[string]]::new()

function Save-Diagnostics([string[]]$Output) {
    $lines = @($Output | Where-Object { $_ -match '\berror [A-Z]+\d+\b' } | ForEach-Object Trim | Select-Object -Unique)
    if (!$lines.Count) {
        # Test failures have no error code; keep the text from the first failed case onward.
        $first = [Array]::FindIndex($Output, [Predicate[string]] { $args[0] -match '^\s*Failed ' })
        $lines = @(if ($first -ge 0) { $Output[$first..($Output.Count - 1)] } else { $Output | Select-Object -Last 60 })
    }
    $lines | Select-Object -First 60 | ForEach-Object {
        $line = $_.Replace("$PWD", '.')
        $line.Substring(0, [Math]::Min(500, $line.Length))
    } | Set-Content -LiteralPath $DiagnosticsPath
}

function Invoke-Tool([string]$Tool, [string[]]$Arguments) {
    Write-Host "[$scenario] $($result.phase)"
    $output = [Collections.Generic.List[string]]::new()
    & $Tool @Arguments 2>&1 | ForEach-Object {
        $output.Add("$_")
        # Publish only known diagnostic-code formats, never free-form build/test output.
        if ("$_" -match '\berror ((?:CS|MSB|NETSDK|NU|XA|APT|WMC|APPX|XFC|XLS)\d{3,5})\b') {
            [void]$codes.Add($Matches[1])
        }
    }
    $result.exitCode = $LASTEXITCODE
    if ($LASTEXITCODE -ne 0) {
        if ($DiagnosticsPath) { Save-Diagnostics $output }
        throw 'Tool failed'
    }
}

try {
    if ((dotnet --version) -ne $Sdk) { throw 'Wrong SDK' }
    $source = '-p:RestoreSources=https://api.nuget.org/v3/index.json'
    if ($scenario -eq 'desktop-winui') {
        $result.phase = 'locate-vs2022'
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
        $msbuild = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.Component.MSBuild -find 'MSBuild\Current\Bin\amd64\MSBuild.exe'
        if (!$msbuild) { throw 'VS2022 MSBuild not found' }
        $result.phase = 'build-winui'
        Invoke-Tool $msbuild @($Project, '-restore', '-t:Build', '-p:Platform=x64',
            '-p:Configuration=Release', '-p:UseRidGraph=true', '-p:AppxPackageSigningEnabled=false', $source)
    } elseif ($scenario -eq 'xplat-maui') {
        $result.phase = 'maui-workload'
        Invoke-Tool dotnet @('workload', 'install', 'maui-android',
            '--source', 'https://api.nuget.org/v3/index.json')
        $result.phase = 'android-sdk'
        $sdkmanager = Join-Path $env:ANDROID_HOME 'cmdline-tools/latest/bin/sdkmanager.bat'
        Invoke-Tool $sdkmanager @('platforms;android-31', 'platforms;android-33', 'build-tools;30.0.3', 'build-tools;32.0.0', 'build-tools;33.0.2')
        $result.phase = 'build-maui-android'
        if (!(Test-Path "$env:JAVA_HOME_11_X64/bin/javac.exe")) { throw 'JDK 11 missing' }
        Invoke-Tool dotnet @('build', $Project, '-f', 'net6.0-android', '-c', 'Debug',
            "-p:JavaSdkDirectory=$env:JAVA_HOME_11_X64", "-p:AndroidSdkDirectory=$env:ANDROID_HOME", $source)
    } else {
        $result.phase = 'build'
        Invoke-Tool dotnet @('build', $Project, '-c', 'Release', $source)
    }
    $suite = switch ($scenario) {
        'web-api' { @{name = 'Forecast'; cases = 3} }
        'web-api-azure-function' { @{name = 'Greeting'; cases = 4} }
    }
    if ($suite) {
        $result.phase = 'native-tests'
        $directory = "TestResults/$scenario"
        $trx = "$directory/results.trx"
        if (Test-Path $trx) { Remove-Item -LiteralPath $trx }
        try {
            Invoke-Tool dotnet @('test', "tests/$($suite.name)/$($suite.name).Tests.csproj", '-c', 'Release',
                '--results-directory', $directory, '--logger', 'trx;LogFileName=results.trx', $source)
        } finally {
            if (Test-Path $trx) {
                [xml]$xml = Get-Content -Raw -LiteralPath $trx
                $counts = $xml.TestRun.ResultSummary.Counters
                $result.tests = @{ total = [int]$counts.total; passed = [int]$counts.passed; failed = [int]$counts.failed }
            }
        }
        $result.phase = 'required-test-count'
        if (!$result.tests -or $result.tests.passed -lt $suite.cases -or $result.tests.total -ne $result.tests.passed) {
            throw 'Required native cases missing or not passing'
        }
    }
    $result.phase = 'complete'
    $result.status = 'passed'
} catch {
    throw "Scenario '$scenario' failed during '$($result.phase)'. Reproduce locally using docs/sample-ci.md."
} finally {
    $result.diagnosticCodes = @($codes)
    $json = $result | ConvertTo-Json
    $json | Set-Content -LiteralPath "$resultDir/$scenario.json"
    Write-Host $json
}
