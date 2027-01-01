. "$PSScriptRoot/Updater.ps1"

$passed = 0
function Case([string]$Name, [scriptblock]$Test) {
    & $Test
    $script:passed++
    Write-Output "PASS $Name"
}
function Equal($Actual, $Expected) { if ($Actual -cne $Expected) { throw "Expected [$Expected], got [$Actual]" } }
function Blocked([scriptblock]$Action) {
    try { $null = & $Action } catch { if ($_.Exception.Message -like 'BLOCKED:*') { return }; throw }
    throw 'Expected a blocked result'
}

$web = 'Microsoft.Identity.Web'
$commit = '1' * 40
$xml = "<Project Sdk=`"Microsoft.NET.Sdk`">`n  <PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup>`n  <ItemGroup>`n    <PackageReference Include=`"$web`" Version=`"3.1.0`" />`n  </ItemGroup>`n</Project>`n"

function New-Evidence([string]$Spec = '3.1.0', [string]$Current = '3.1.0') {
    $option = { param($v) [pscustomobject]@{ version = $v; frameworks = @('net8.0') } }
    [pscustomobject]@{
        projects = @([pscustomobject]@{ project = 'app/a.csproj'; frameworks = @('net8.0'); refs = @(
            [pscustomobject]@{ id = $web; spec = $Spec; current = $Current }
            [pscustomobject]@{ id = "$web.UI"; spec = $Spec; current = $Current }) })
        releases = @($web, "$web.UI" | ForEach-Object { [pscustomobject]@{ id = $_; options = @((& $option '4.2.0'), (& $option '4.1.5'), (& $option '3.9.0')) } })
    }
}
function New-Updates([string]$First, [string]$Second = $First) {
    [pscustomobject]@{ project = 'app/a.csproj'; package = $web; version = $First }
    [pscustomobject]@{ project = 'app/a.csproj'; package = "$web.UI"; version = $Second }
}

Case 'references: only MSAL and IdWeb families, and only understood version forms' {
    $refs = @(Get-IdentityReferences $xml.Replace('</ItemGroup>', '<PackageReference Include="Microsoft.IdentityModel.Tokens" Version="[8.0]" /></ItemGroup>'))
    Equal $refs.Count 1
    Equal $refs[0].spec '3.1.0'
    Equal @(Get-IdentityReferences $xml.Replace('3.1.0', '4.*'))[0].spec '4.*'
    foreach ($bad in '[3.1.0]', '*', '$(V)') { Blocked { Get-IdentityReferences $xml.Replace('3.1.0', $bad) } }
    Blocked { Get-IdentityReferences $xml.Replace('<ItemGroup>', '<ItemGroup Condition="false">') }
}
Case 'versions: numeric order, no previews, fallback to earlier minor and major lines' {
    $stable = @(Select-StableVersions '4.9.9', '4.10.0', '4.10.1', '3.16.1', '5.0.0-rc.1')
    Equal (@(Select-UpgradeOptions $stable) -join ' ') '4.10.1 4.9.9 3.16.1'
    Blocked { Select-StableVersions '5.0.0-rc.1' }
    Blocked { Select-StableVersions '4.0.0', '4.0.0.1' }
}
Case 'releases: the package commit is the tagged commit or an ancestor of it' {
    function Get-PackageMetadata { [pscustomobject]@{ source = 'o/r'; commit = $commit } }
    function Get-GitHubJson($Endpoint) {
        switch -Wildcard ($Endpoint) {
            '*/releases/*' { return @{ tag_name = '4.2.0'; draft = $false; prerelease = $false; body = 'notes' } }
            '*/git/ref/*' { return @{ object = @{ type = 'commit'; sha = '2' * 40 } } }
            '*/compare/*' { return @{ status = $status } }
        }
    }
    $status = 'ahead'
    Equal (Get-ReleaseEvidence $web '4.2.0').commit $commit
    foreach ($status in 'behind', 'diverged') { Blocked { Get-ReleaseEvidence $web '4.2.0' } }
}
Case 'frameworks: declared groups decide, and mobile needs a platform asset' {
    Equal (Test-PackageFramework 'net8.0' @('.NETStandard2.0', 'net9.0')) $true
    Equal (Test-PackageFramework 'net8.0' @('net9.0')) $false
    Equal (Test-PackageFramework 'net6.0-android' @('net6.0')) $false
    Equal (Test-PackageFramework 'net8.0' @()) $false
}
Case 'overlap: any open PR touching the file, including by rename' {
    function Get-GitHubJson($Endpoint, [switch]$All) {
        if ($Endpoint -like '*/files?*') { return @{ filename = 'new'; status = 'renamed'; previous_filename = 'app/a.csproj' } }
        @{ number = 7; html_url = 'url' }
    }
    Equal (Get-OverlapMap fixture)['app/a.csproj'] 'url'
    Equal (Get-OverlapMap fixture).ContainsKey('other') $false
}
Case 'proposals: complete, verified, aligned and never a downgrade' {
    $evidence = New-Evidence
    $accepted = @(Resolve-Updates @(New-Updates '4.2.0') $evidence latest)
    Equal $accepted.Count 2
    Equal $accepted[0].to '4.2.0'
    Equal @(Resolve-Updates @(New-Updates '3.9.0') $evidence earlier)[0].to '3.9.0'
    Blocked { Resolve-Updates @(New-Updates '4.1.5') $evidence latest }
    Blocked { Resolve-Updates @(New-Updates '4.1.5' '3.9.0') $evidence earlier }
    Blocked { Resolve-Updates @(New-Updates '4.2.0')[0] $evidence latest }
    Blocked { Resolve-Updates @(@(New-Updates '4.2.0') + @{ project = 'app/a.csproj'; package = 'Other'; version = '1.0.0' }) $evidence latest }
    Equal @(Get-UpgradeTargets (New-Evidence '4.1.9' '4.1.9') earlier).Count 0
    Equal @(Get-UpgradeTargets (New-Evidence '4.2.0' '4.2.0') latest).Count 0
}
Case 'proposals: floating ranges keep their style and cannot select an earlier release' {
    $evidence = New-Evidence '3.*' '3.9.0'
    Equal @(Resolve-Updates @(New-Updates '4.2.0') $evidence latest)[0].to '4.*'
    Equal @(Get-UpgradeTargets $evidence earlier).Count 0
}
Case 'edits: unique, non-overlapping spans applied in any order' {
    $edit = { param($b, $a) @{ path = 'f'; before = $b; after = $a } }
    Equal (Set-Spans 'one two three' @((& $edit 'one' '1'), (& $edit 'three' '3'))) '1 two 3'
    Blocked { Set-Spans 'aa' @(& $edit 'a' 'b') }
    Blocked { Set-Spans 'abc' @((& $edit 'ab' '1'), (& $edit 'bc' '2')) }
    Blocked { Set-Spans 'abc' @(& $edit '' 'x') }
}
Case 'project edits: only dependency versions supported by failure evidence' {
    $permitted = @([pscustomobject]@{ project = 'app/a.csproj'; package = 'Dep'; version = '1.0.2' })
    $add = { param($line) $xml.Replace('  </ItemGroup>', "    $line`n  </ItemGroup>") }
    Assert-ProjectEdit 'app/a.csproj' $xml (& $add '<PackageReference Include="Dep" Version="1.0.2" />') $permitted
    Blocked { Assert-ProjectEdit 'app/a.csproj' $xml (& $add '<PackageReference Include="Dep" Version="1.0.1" />') $permitted }
    Blocked { Assert-ProjectEdit 'app/a.csproj' $xml (& $add '<PackageReference Include="Dep" Version="1.0.2" NoWarn="NU1903" />') $permitted }
    Blocked { Assert-ProjectEdit 'other/b.csproj' $xml (& $add '<PackageReference Include="Dep" Version="1.0.2" />') $permitted }
    Blocked { Assert-ProjectEdit 'app/a.csproj' $xml $xml.Replace('net8.0', 'net9.0') $permitted }
    Blocked { Assert-ProjectEdit 'app/a.csproj' $xml $xml.Replace('3.1.0', '3.2.0') $permitted }
}
Case 'source edits: security checks stay and nothing is suppressed' {
    Assert-SourceEdit f '[Authorize] Old();' '[Authorize] New();'
    Blocked { Assert-SourceEdit f '[Authorize] Old();' 'New();' }
    Blocked { Assert-SourceEdit f 'Old();' '[AllowAnonymous] New();' }
    Blocked { Assert-SourceEdit f 'Old();' 'ValidateIssuer = false;' }
}
Case 'audit: incomplete reports block, and only new or worse findings are regressions' {
    $report = '{"version":1,"sources":["https://api.nuget.org/v3/index.json"],"projects":[{"path":"a","frameworks":[{"framework":"net8.0","transitivePackages":[{"id":"Dep","resolvedVersion":"1.0.0","vulnerabilities":[{"severity":"High","advisoryurl":"https://github.com/advisories/GHSA-aaaa-bbbb-cccc"}]}]}]}]}'
    $found = @(Get-AuditFindings $report)
    Equal $found[0].advisory 'GHSA-aaaa-bbbb-cccc'
    Equal @(Get-AuditFindings '{"version":1,"sources":["https://api.nuget.org/v3/index.json"],"projects":[{"path":"a"}]}').Count 0
    Blocked { Get-AuditFindings $report.Replace('api.nuget.org', 'example.org') }
    Blocked { Get-AuditFindings $report.Replace('"version":1,', '"version":1,"problems":[],') }
    Equal @(Get-Regressions $found $found).Count 0
    Equal @(Get-Regressions @() $found).Count 1
    Equal @(Get-Regressions @(Get-AuditFindings $report.Replace('High', 'Low')) $found).Count 1
}
Case 'permitted dependencies come from advisories and downgrade errors, never identity packages' {
    function Get-GitHubJson($Endpoint) {
        @{ vulnerabilities = @(
            @{ package = @{ ecosystem = 'nuget'; name = 'Dep' }; vulnerable_version_range = '>= 2.0.0, < 2.0.5'; first_patched_version = '2.0.5' }
            @{ package = @{ ecosystem = 'nuget'; name = 'Dep' }; vulnerable_version_range = '>= 1.0.0, <= 1.0.15'; first_patched_version = '1.0.16' }) }
    }
    function Invoke-RestMethod { @{ listed = $true } }
    $checks = @([pscustomobject]@{ project = 'app/a.csproj'
        regressions = @([pscustomobject]@{ package = 'Dep'; resolved = '1.0.2'; advisory = 'GHSA-aaaa-bbbb-cccc'; severity = 'High' })
        diagnostics = @('app/a.csproj : error NU1605: Warning As Error: Detected package downgrade: Json from 9.0.4 to 9.0.0. Reference the package directly'
            "app/a.csproj : error NU1605: Detected package downgrade: $web from 4.2.0 to 3.1.0. Reference") })
    $earlier = @([pscustomobject]@{ project = 'app/a.csproj'; package = 'Json'; version = '9.0.3'; reason = 'x' })
    $found = @(Get-PermittedDependencies $checks $earlier)
    Equal (@($found | Sort-Object package | ForEach-Object { "$($_.package) $($_.version)" }) -join ', ') 'Dep 1.0.16, Json 9.0.4'
}
Case 'results: every project, one exact tree, built, audited and without regressions' {
    $plan = @{ base = $commit; updates = @([pscustomobject]@{ project = 'a' }, [pscustomobject]@{ project = 'b' }) }
    $check = { param($p, $t = 't', $ok = $true, $audit = $true, $r = @()) [pscustomobject]@{ project = $p; base = $commit; tree = $t; passed = $ok; audited = $audit; regressions = $r } }
    Equal (Test-Results $plan @((& $check a), (& $check b))) $true
    Equal (Test-Results $plan @((& $check a), (& $check b t $false))) $false
    Equal (Test-Results $plan @((& $check a), (& $check b t $true $false))) $false
    Equal (Test-Results $plan @((& $check a), (& $check b t $true $true @('x')))) $false
    Blocked { Test-Results $plan @(& $check a) }
    Blocked { Test-Results $plan @((& $check a), (& $check b other)) }
}
Case 'end to end: discovery to a rebuilt publication, rejecting stale or altered candidates' {
    $updater = "$PSScriptRoot/Invoke-Updater.ps1"
    $template = [IO.File]::ReadAllText("$PSScriptRoot/../.github/PULL_REQUEST_TEMPLATE.md")
    $fixture = Join-Path ([IO.Path]::GetTempPath()) "identity-updater-$([guid]::NewGuid())"
    $vars = 'GITHUB_REPOSITORY', 'GITHUB_SHA', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'GITHUB_SERVER_URL', 'GITHUB_RUN_ID', 'RUNNER_TEMP', 'PROPOSED'
    $saved = @{}
    foreach ($key in $vars) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
    $null = New-Item "$fixture/repo/app", "$fixture/repo/busy", "$fixture/repo/.github/workflows" -ItemType Directory -Force
    Push-Location "$fixture/repo"
    try {
        $source = $xml.Replace("`n", "`r`n")
        [IO.File]::WriteAllText("$PWD/app/a.csproj", $source)
        [IO.File]::WriteAllText("$PWD/app/Program.cs", "Old();`n")
        [IO.File]::WriteAllText("$PWD/busy/b.csproj", $source)
        [IO.File]::WriteAllText("$PWD/.github/PULL_REQUEST_TEMPLATE.md", $template)
        [IO.File]::WriteAllText("$PWD/.github/workflows/sample-ci.yml", "- { project: app/a.csproj, runner: ubuntu-22.04, sdk: '8.0.428' }`n- { project: busy/b.csproj, runner: ubuntu-22.04, sdk: '8.0.428' }`n")
        git init -q
        git config core.autocrlf false
        git add .
        git -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
        $env:GITHUB_REPOSITORY = 'owner/repo'; $env:GITHUB_SERVER_URL = 'https://github.com'; $env:GITHUB_RUN_ID = '1'
        $env:GITHUB_SHA = git rev-parse HEAD
        $env:RUNNER_TEMP = $fixture; $env:GITHUB_OUTPUT = "$fixture/output"; $env:GITHUB_STEP_SUMMARY = "$fixture/summary"
        $env:PROPOSED = ''
        $mainSha = $env:GITHUB_SHA
        function gh {
            $endpoint = $args[1]
            $global:LASTEXITCODE = 0
            switch -Wildcard ($endpoint) {
                '*/git/ref/heads/main' { return "{`"object`":{`"sha`":`"$mainSha`"}}" }
                '*/pulls[?]*' { return '[[{"number":7,"html_url":"https://github.com/owner/repo/pull/7"}]]' }
                '*/files[?]*' { return '[[{"filename":"busy/b.csproj","status":"modified"}]]' }
                '*/releases/tags/*' { return "{`"tag_name`":`"$(Split-Path $endpoint -Leaf)`",`"draft`":false,`"prerelease`":false,`"body`":`"notes`"}" }
                '*/git/ref/tags/*' { return "{`"object`":{`"sha`":`"$commit`",`"type`":`"commit`"}}" }
            }
            throw "unexpected endpoint $endpoint"
        }
        function Invoke-RestMethod($Uri) { if ($Uri.EndsWith('/index.json')) { @{ versions = @('3.1.0', '4.2.0') } } else { @{ listed = $true } } }
        function Invoke-WebRequest($Uri) {
            $version = ($Uri -split '/')[-2]
            @{ Content = "<package><metadata><id>$web</id><version>$version</version><repository url='https://github.com/AzureAD/microsoft-identity-web' commit='$commit'/><dependencies><group targetFramework='net8.0'/></dependencies></metadata></package>" }
        }
        $save = { param($path, $value) $null = New-Item (Split-Path "$fixture/in/$path") -ItemType Directory -Force; ConvertTo-Json -InputObject $value -Depth 12 | Set-Content "$fixture/in/$path" }

        $null = & $updater -Phase discover
        $output = Get-Content $env:GITHUB_OUTPUT -Raw
        Equal ($output -match 'latest=true' -and $output -match 'earlier=false') $true
        $evidence = Get-Content "$fixture/out/evidence.json" -Raw | ConvertFrom-Json
        Equal (@($evidence.projects.project) -join ' ') 'app/a.csproj'
        Equal $evidence.excluded[0].reason 'overlapping PR https://github.com/owner/repo/pull/7'
        & $save 'evidence/evidence.json' $evidence

        $updates = @(Resolve-Updates @([pscustomobject]@{ project = 'app/a.csproj'; package = $web; version = '4.2.0' }) $evidence latest)
        $plan = [pscustomobject]@{ base = $env:GITHUB_SHA; attempt = 'latest'; rationale = 'r'; updates = $updates }
        $fix = [pscustomobject]@{ diagnosis = 'Ask @someone'; permitted = @(
                [pscustomobject]@{ project = 'app/a.csproj'; package = 'Dep'; version = '1.0.2'; reason = 'GHSA' })
            edits = @([pscustomobject]@{ path = 'app/Program.cs'; before = 'Old();'; after = 'New();' }
                [pscustomobject]@{ path = 'app/a.csproj'; before = '  </ItemGroup>'; after = "    <PackageReference Include=`"Dep`" Version=`"1.0.2`" />`n  </ItemGroup>" }) }
        & $save 'plan-latest/plan.json' $plan
        & $save 'fix-latest-1/fix.json' $fix
        $tree = Set-Candidate $plan $fix
        $text = [IO.File]::ReadAllText("$PWD/app/a.csproj")
        Equal $text $source.Replace('3.1.0', '4.2.0').Replace('  </ItemGroup>', "    <PackageReference Include=`"Dep`" Version=`"1.0.2`" />`r`n  </ItemGroup>")
        Blocked { Get-Candidate $plan ([pscustomobject]@{ permitted = @(); edits = @([pscustomobject]@{ path = 'busy/b.csproj'; before = '3.1.0'; after = '4.2.0' }) }) }
        git reset -q --hard HEAD

        $check = [ordered]@{ project = 'app/a.csproj'; base = $env:GITHUB_SHA; tree = $tree; passed = $true; audited = $true
            diagnostics = @(); regressions = @(); remaining = @(); resolved = @('x') }
        & $save 'check-latest-1-app/check.json' $check
        Set-Content $env:GITHUB_OUTPUT ''
        $null = & $updater -Phase judge -Round 1
        Equal ((Get-Content $env:GITHUB_OUTPUT -Raw).Trim()) 'passed=true'
        $null = & $updater -Phase prepare -Round 1
        Equal (git write-tree) $tree
        $body = [IO.File]::ReadAllText("$fixture/body.md")
        foreach ($part in '[x] Yes', '| app/a.csproj | Microsoft.Identity.Web | 3.1.0 | 4.2.0 |', 'now requires Dep 1.0.2', 'Invoke-Sample.ps1 -Project app/a.csproj -Sdk 8.0.428', 'busy/b.csproj: overlapping PR') {
            if (!$body.Contains($part)) { throw "PR body lacks [$part]`n$body" } }
        if ($body -match '@someone|\[branch-name\]|npm install|\* \.\.\.') { throw "PR body keeps unsafe or placeholder text`n$body" }

        git reset -q --hard HEAD
        $mainSha = '2' * 40
        Blocked { & $updater -Phase prepare -Round 1 }
        $mainSha = $env:GITHUB_SHA
        git reset -q --hard HEAD
        $fix.edits[0].after = 'Altered();'
        & $save 'fix-latest-1/fix.json' $fix
        Blocked { & $updater -Phase prepare -Round 1 }
    } finally {
        Pop-Location
        foreach ($key in $vars) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
if ($passed -ne 14) { throw "Expected 14 scenarios, got $passed" }
Write-Output "$passed offline updater scenarios passed."
