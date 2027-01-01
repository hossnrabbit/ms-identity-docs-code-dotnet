param(
    [Parameter(Mandatory)][ValidateSet('discover', 'plan', 'fix', 'check', 'judge', 'prepare', 'publish')][string]$Phase,
    [ValidateSet('latest', 'earlier')][string]$Attempt = 'latest',
    [ValidateRange(0, 2)][int]$Round = 0,
    [string]$Project
)
. "$PSScriptRoot/Updater.ps1"

$repo = $env:GITHUB_REPOSITORY
$in = "$env:RUNNER_TEMP/in"
$out = "$env:RUNNER_TEMP/out"
$null = New-Item $out -ItemType Directory -Force
if ((git rev-parse HEAD) -cne $env:GITHUB_SHA) { Block 'the checkout is not the dispatched revision' }

function Read-Json([string]$Path) { Get-Content -Raw -LiteralPath "$in/$Path" | ConvertFrom-Json }
function Write-Json([string]$Path, $Value) { ConvertTo-Json -InputObject $Value -Depth 12 | Set-Content -LiteralPath $Path }
function Set-Output([string]$Name, $Value) { "$Name=$Value".Replace('=True', '=true').Replace('=False', '=false') >> $env:GITHUB_OUTPUT }
function Write-Summary([string]$Text) { Write-Host $Text; $Text >> $env:GITHUB_STEP_SUMMARY }
function Get-SampleName([string]$Path) { ($Path -split '/')[0] }

function Get-Plan {
    $plan = Read-Json "plan-$Attempt/plan.json"
    if ($plan.base -cne $env:GITHUB_SHA) { Block 'the plan is for another base' }
    return $plan
}
function Get-Fix([int]$Number) { if ($Number) { Read-Json "fix-$Attempt-$Number/fix.json" } }
function Get-Checks([int]$Number) {
    foreach ($file in @(Get-ChildItem "$in/check-$Attempt-$Number-*/check.json")) { Get-Content -Raw -LiteralPath $file | ConvertFrom-Json }
}
function Assert-CurrentBase {
    if ((Get-GitHubJson "repos/$repo/git/ref/heads/main").object.sha -cne $env:GITHUB_SHA) { Block 'main moved; run the workflow again' }
}

function Invoke-Discover {
    Assert-CurrentBase
    $evidence = Get-Evidence $repo $env:GITHUB_SHA
    Write-Json "$out/evidence.json" $evidence
    $latest = @(Get-UpgradeTargets $evidence latest)
    Set-Output latest ($latest.Count -gt 0)
    Set-Output earlier (@(Get-UpgradeTargets $evidence earlier).Count -gt 0)
    $lines = @($latest | ForEach-Object { "- $($_.project): $($_.package) $($_.spec) → $($_.options[0]) available" })
    $lines += $evidence.excluded | ForEach-Object { "- $($_.project): skipped, $($_.reason)" }
    if (!$latest.Count) { $lines += '', '**Nothing to update.**' }
    Write-Summary (@("### Identity packages at $env:GITHUB_SHA", '') + $lines -join "`n")
}

function Invoke-Plan {
    $evidence = Read-Json 'evidence/evidence.json'
    if ($evidence.base -cne $env:GITHUB_SHA) { Block 'the evidence is for another base' }
    $context = (New-Item "$env:RUNNER_TEMP/context" -ItemType Directory -Force).FullName
    Write-Json "$context/targets.json" @(Get-UpgradeTargets $evidence $Attempt)
    Write-Json "$context/releases.json" $evidence.releases
    if ($Attempt -eq 'earlier') {
        Write-Json "$context/rejected-latest.json" @(Get-ChildItem "$in/check-latest-*/check.json" | ForEach-Object { Get-Content -Raw $_ | ConvertFrom-Json })
    }
    Install-Copilot
    $task = 'Read targets.json (each direct reference that can be raised, with its verified options), releases.json (release notes) and, if present, rejected-latest.json (why the newest release failed). Propose exactly one update for every entry in targets.json, choosing a version from its options. Prefer the newest suitable option. All Microsoft.Identity.Web packages in one project must use the same version. Format: {"rationale":"one short paragraph","updates":[{"project":"...","package":"...","version":"..."}]}.'
    $plan = Invoke-Agent $context 'dependency planner' $task {
        param($answer)
        [pscustomobject]@{ base = $evidence.base; attempt = $Attempt; rationale = "$($answer.rationale)"
            updates = @(Resolve-Updates $answer.updates $evidence $Attempt) }
    }
    if (!$plan) { Block 'the planner returned no valid proposal' }
    Write-Json "$out/plan.json" $plan
    $names = @($plan.updates.project | Select-Object -Unique)
    $matrix = @($evidence.projects | Where-Object project -cin $names | ForEach-Object {
        @{ project = $_.project; name = (Get-SampleName $_.project); runner = $_.runner; sdk = $_.sdk } })
    Set-Output matrix (ConvertTo-Json @{ include = $matrix } -Compress -Depth 4)
    Write-Summary (@("### Plan ($Attempt)", '', $plan.rationale, '') +
        @($plan.updates | ForEach-Object { "- $($_.project): $($_.package) $($_.from) → $($_.to)" }) -join "`n")
}

# Public source for the old and new package commits is the API evidence for compile and test failures.
function Save-ApiEvidence([string]$Context, $Plan, $Evidence) {
    foreach ($group in ($Plan.updates | Group-Object { if ($_.package -match '^Microsoft\.Identity\.Client') { 'msal' } else { 'idweb' } })) {
        $update = $group.Group | Sort-Object { [version]($_.from -replace '\*', '0') } | Select-Object -First 1
        $ref = ($Evidence.projects | Where-Object project -ceq $update.project).refs | Where-Object id -eq $update.package
        $old = Get-PackageMetadata $update.package $ref.current
        $new = ($Evidence.releases | Where-Object id -eq $update.package).options | Where-Object version -eq $update.version
        $clone = "$env:RUNNER_TEMP/source-$($group.Name)"
        git init -q $clone
        git -C $clone fetch -q --depth 1 "https://github.com/$($new.source).git" $old.commit $new.commit
        if ($LASTEXITCODE) { Block "cannot fetch $($new.source) source" }
        foreach ($side in @{ name = 'old'; commit = $old.commit }, @{ name = 'new'; commit = $new.commit }) {
            $target = (New-Item "$Context/api/$($group.Name)/$($side.name)" -ItemType Directory -Force).FullName
            git -C $clone archive --format=tar -o "$clone/$($side.name).tar" $side.commit src
            if ($LASTEXITCODE) { Block "cannot export $($new.source) source" }
            tar -xf "$clone/$($side.name).tar" -C $target
        }
        git -C $clone diff --no-color $old.commit $new.commit -- 'src/*.cs' 'src/*.txt' ':!*[Tt]est*' > "$Context/api/$($group.Name)/changes.diff"
    }
}

function Invoke-Fix {
    $plan = Get-Plan
    $previous = Get-Fix ($Round - 1)
    $checks = @(Get-Checks ($Round - 1))
    if (!$checks.Count) { Block 'no failure evidence to repair' }
    $permitted = @(Get-PermittedDependencies $checks $(if ($previous) { $previous.permitted }))
    $broken = @($checks | Where-Object { !$_.passed })
    Set-Output proposed $false
    if (!$broken.Count -and !$permitted.Count) { Write-Summary 'No patched dependency exists for the new advisories.'; return }

    $context = (New-Item "$env:RUNNER_TEMP/context" -ItemType Directory -Force).FullName
    $editable = @(Get-EditablePaths $plan)
    $candidate = Get-Candidate $plan $null
    $tests = @(git ls-files -- 'tests/' | Where-Object { $_ -match '\.(cs|csproj)$' })
    foreach ($path in $editable + $tests) {
        $file = if ($candidate.Contains($path)) { $candidate[$path] } else { Read-SourceFile $path }
        $target = "$context/files/$path"
        $null = New-Item (Split-Path $target) -ItemType Directory -Force
        [IO.File]::WriteAllText($target, $file.text)
    }
    Write-Json "$context/updates.json" $plan.updates
    Write-Json "$context/failures.json" @($checks | Select-Object project, passed, diagnostics, regressions)
    Write-Json "$context/permitted-dependencies.json" $permitted
    Write-Json "$context/editable.json" $editable
    if ($previous) { Write-Json "$context/previous-attempt.json" ($previous | Select-Object diagnosis, edits) }
    if ($broken.Count) { Save-ApiEvidence $context $plan (Read-Json 'evidence/evidence.json') }

    Install-Copilot
    $shared = 'files/ holds the samples after the version update, without any earlier fix. failures.json holds the actual build, test and advisory failures. permitted-dependencies.json lists the only extra package versions allowed. editable.json lists the only files that may change; tests/ is read-only. If present, api/ holds the library source before and after the update with changes.diff, and previous-attempt.json holds a fix that was not sufficient and will be replaced entirely.'
    $planned = Invoke-Agent $context 'fix planner' "$shared Find the cause of every failure and plan the smallest complete fix. Keep sample behavior, authentication, authorization and validation intact. Do not plan refactoring. Format: {`"diagnosis`":`"cause and evidence in one short paragraph`",`"changes`":[{`"path`":`"path from editable.json`",`"reason`":`"exact change needed`"}]}. Return an empty changes list only if no permitted edit can fix the failures." {
        param($answer)
        foreach ($change in $answer.changes) { if ($change.path -cnotin $editable) { Block "$($change.path) is not editable" } }
        [pscustomobject]@{ diagnosis = "$($answer.diagnosis)"; changes = @($answer.changes) }
    }
    if (!$planned -or !$planned.changes.Count) { Write-Summary "No fix proposed. $(if ($planned) { $planned.diagnosis })"; return }

    Write-Json "$context/fix-plan.json" $planned
    $fix = Invoke-Agent $context 'implementer' "$shared Implement fix-plan.json, changing only the files it names. Each edit replaces 'before', copied exactly from files/<path> and occurring exactly once there, with 'after'. Paths omit the files/ prefix. Edits must not overlap. A dependency must be one line in the exact form <PackageReference Include=`"ID`" Version=`"VERSION`" /> using permitted-dependencies.json. Format: {`"edits`":[{`"path`":`"...`",`"before`":`"...`",`"after`":`"...`"}]}." {
        param($answer)
        $edits = @($answer.edits | ForEach-Object { [pscustomobject]@{ path = "$($_.path)"; before = "$($_.before)"; after = "$($_.after)" } })
        if (!$edits.Count) { Block 'no edits' }
        foreach ($edit in $edits) { if ($edit.path -cnotin $planned.changes.path) { Block "$($edit.path) is not in the fix plan" } }
        $proposal = [pscustomobject]@{ diagnosis = $planned.diagnosis; permitted = $permitted; edits = $edits }
        $null = Get-Candidate $plan $proposal
        $proposal
    }
    if (!$fix) { Write-Summary 'The implementer returned no valid fix.'; return }
    Write-Json "$out/fix.json" $fix
    Set-Output proposed $true
    Write-Summary "### Fix ($Attempt, round $Round)`n`n$($fix.diagnosis)`n`nFiles: $(@($fix.edits.path | Select-Object -Unique) -join ', ')"
}

function Get-Audit([string]$Path) {
    $json = dotnet list $Path package --vulnerable --include-transitive --format json
    if ($LASTEXITCODE) { Block "advisory audit failed for $Path" }
    Get-AuditFindings ($json -join "`n")
}

# Failures of the candidate are results. Failures of the environment or the base stop the run instead.
function Invoke-Check {
    $plan = Get-Plan
    if ($Project -cnotin $plan.updates.project) { Block "$Project is not in the plan" }
    $name = Get-SampleName $Project
    $tree = Set-Candidate $plan (Get-Fix $Round)
    $log = "$env:RUNNER_TEMP/diagnostics.txt"
    $passed = $true
    try { & "$PSScriptRoot/../build/ci/Invoke-Sample.ps1" -Project $Project -Sdk $env:SDK -DiagnosticsPath $log }
    catch { $passed = $false; Write-Host $_.Exception.Message }
    $diagnostics = @(if (Test-Path $log) { Get-Content $log })
    $phase = (Get-Content -Raw "build/ci/obj/results/$name.json" | ConvertFrom-Json).phase
    if (!$passed -and ($phase -in 'sdk-selection', 'locate-vs2022', 'maui-workload', 'android-sdk' -or $diagnostics -match '\bNU1301\b')) {
        Block "the environment failed during $phase" }

    $audited = $true
    $findings = @()
    try { $findings = @(Get-Audit $Project) } catch { if ($passed) { throw }; $audited = $false }

    git reset -q --hard HEAD
    Get-ChildItem $name -Recurse -Directory -Filter obj | Remove-Item -Recurse -Force
    dotnet restore $Project '-p:RestoreSources=https://api.nuget.org/v3/index.json'
    if ($LASTEXITCODE) { Block "cannot restore the base of $Project" }
    $base = @(Get-Audit $Project)

    $regressions = @(Get-Regressions $base $findings)
    Write-Json "$out/check.json" ([ordered]@{
        project = $Project; base = $env:GITHUB_SHA; tree = $tree; passed = $passed; audited = $audited
        diagnostics = $diagnostics; regressions = $regressions; remaining = $findings
        resolved = @($base | Where-Object { $old = $_; !@($findings | Where-Object { $_.package -eq $old.package -and $_.advisory -eq $old.advisory }).Count })
    })
    $lines = @("### $name ($Attempt, round $Round)", '', "Build and tests: $(if ($passed) { 'passed' } else { "failed in $phase" }). Advisories: $($base.Count) before, $(if ($audited) { $findings.Count } else { 'not available' }) after, $($regressions.Count) new or worse.")
    $lines += $regressions | ForEach-Object { "- $($_.package) $($_.resolved): $($_.advisory) ($($_.severity))" }
    Write-Summary ($lines -join "`n")
}

function Invoke-Judge {
    $passed = ($env:PROPOSED -ne 'false') -and (Test-Results (Get-Plan) @(Get-Checks $Round))
    Set-Output passed $passed
    Write-Summary "Candidate $Attempt, round ${Round}: $(if ($passed) { 'passed' } else { 'rejected' })"
}

function Assert-Publishable([string[]]$Paths) {
    Assert-CurrentBase
    $overlap = Get-OverlapMap $repo
    foreach ($path in $Paths) { if ($overlap.ContainsKey($path)) { Block "$path is already changed by $($overlap[$path])" } }
}

# Rebuilds the checked candidate from data. No candidate code runs in the publisher.
function Invoke-Prepare {
    $plan = Get-Plan
    $fix = Get-Fix $Round
    $checks = @(Get-Checks $Round)
    if (!(Test-Results $plan $checks)) { Block 'the candidate did not pass' }
    $tree = Set-Candidate $plan $fix
    if ($tree -cne $checks[0].tree) { Block 'the rebuilt candidate differs from the checked one' }
    Assert-Publishable @(git diff --cached --name-only)

    $clean = { param($text) "$text".Replace('@', "@$([char]0x200B)").Replace('<', '&lt;') }
    $projects = @($plan.updates.project | Select-Object -Unique)
    $evidence = Read-Json 'evidence/evidence.json'
    $major = @($plan.updates | Where-Object {
        $item = $_
        $ref = ($evidence.projects | Where-Object project -ceq $item.project).refs | Where-Object id -eq $item.package
        ([version]$ref.current).Major -ne ([version]$item.version).Major })
    $updates = @($plan.updates | ForEach-Object { "| $($_.project) | $($_.package) | $($_.from) | $($_.to) |" })
    $details = [Collections.Generic.List[string]]::new()
    $details.AddRange([string[]](@('### Updates', '', '| Project | Package | From | To |', '|---|---|---|---|') + $updates))
    $details.Add("`nSource releases:")
    foreach ($group in ($plan.updates | Group-Object package, version)) {
        $item = $group.Group[0]
        $release = ($evidence.releases | Where-Object id -eq $item.package).options | Where-Object version -eq $item.version
        $details.Add("- [$($item.package) $($item.version)]($($release.release)), commit ``$($release.commit)``")
    }
    $details.Add("`n### Required fixes`n")
    if ($fix) {
        $details.Add("The dependency-only change failed its checks. Diagnosis by the AI planner: $(& $clean $fix.diagnosis)`n")
        foreach ($path in @($fix.edits.path | Select-Object -Unique)) { $details.Add("- ``$path``") }
        foreach ($item in $fix.permitted) {
            $line = 'Include="{0}" Version="{1}"' -f $item.package, $item.version
            if (@($fix.edits | Where-Object { $_.path -ceq $item.project -and $_.after.Contains($line) }).Count) {
                $details.Add("- $($item.project) now requires $($item.package) $($item.version): $($item.reason)") }
        }
    } else { $details.Add('None. The dependency-only change passed every check.') }
    $details.Add("`n### Advisories`n`n| Project | Resolved | Remaining (already in the base) | New or worse |`n|---|---|---|---|")
    foreach ($check in $checks) { $details.Add("| $($check.project) | $(@($check.resolved).Count) | $(@($check.remaining).Count) | 0 |") }
    if ($evidence.excluded.Count) {
        $details.Add("`n### Not updated`n")
        foreach ($item in $evidence.excluded) { $details.Add("- $($item.project): $(& $clean $item.reason)") }
    }
    $details.Add("`n### Provenance`n`nBase ``$env:GITHUB_SHA``, tree ``$tree``, [workflow run]($env:GITHUB_SERVER_URL/$repo/actions/runs/$env:GITHUB_RUN_ID). Builds and tests do not prove an interactive sign-in. This PR is never merged automatically.")

    $branch = "maintenance/identity-$($tree.Substring(0, 12))"
    $tests = @($projects | ForEach-Object { "./build/ci/Invoke-Sample.ps1 -Project $_ -Sdk $(($evidence.projects | Where-Object project -ceq $_).sdk)   # passed" })
    $check = if ($major.Count) { "Major version changes: $(@($major | ForEach-Object { "$($_.project) $($_.package)" }) -join ', '). Review the release notes and sign in to these samples." }
        else { 'The samples still sign in and call their APIs.' }
    $body = [IO.File]::ReadAllText("$PWD/.github/PULL_REQUEST_TEMPLATE.md").Replace("`r`n", "`n")
    $purpose = "* Update the Microsoft identity packages used by $($projects.Count) sample(s) to verified stable releases, with any changes needed to keep them building, passing tests and free of new advisories."
    $fence = '```'
    $slots = [regex]'\* \.\.\.'
    $body = $slots.Replace($body, $purpose.Replace('$', '$$'), 1)
    $body = $slots.Replace($body, "* $check".Replace('$', '$$'), 1)
    $body = if ($major.Count) { $body.Replace('[ ] Yes', '[x] Yes') } else { $body.Replace('[ ] No', '[x] No') }
    $body = $body.Replace('[ ] Other... Please describe:', '[x] Other... Please describe: dependency update')
    $body = $body.Replace('[repo-address]', "https://github.com/$repo.git").Replace('[repo-name]', $repo.Split('/')[1]).Replace('[branch-name]', $branch)
    $body = $body.Replace("npm install`n", '').Replace("$fence`n$fence", "$fence`n$($tests -join "`n")`n$fence")
    $body = $body.TrimEnd() + "`n`n" + ($details -join "`n") + "`n"
    [IO.File]::WriteAllText("$env:RUNNER_TEMP/body.md", $body)
    $versions = @($plan.updates | ForEach-Object { if ($_.package -match '^Microsoft\.Identity\.Client') { "MSAL $($_.to)" } else { "Microsoft.Identity.Web $($_.to)" } } | Select-Object -Unique)
    Write-Json "$env:RUNNER_TEMP/publication.json" @{ tree = $tree; branch = $branch; title = "Update identity packages to $($versions -join ' and ')" }
}

function Invoke-Publish {
    $publication = Get-Content -Raw "$env:RUNNER_TEMP/publication.json" | ConvertFrom-Json
    if (!$env:EXPECTED_SLUG -or $env:APP_SLUG -cne $env:EXPECTED_SLUG) { Block 'unexpected publisher App' }
    if ((git write-tree) -cne $publication.tree) { Block 'the staged candidate changed' }
    Assert-Publishable @(git diff --cached --name-only)
    $bot = "$env:APP_SLUG[bot]"
    $id = (Get-GitHubJson "users/$([uri]::EscapeDataString($bot))").id
    git switch -q -c $publication.branch
    git -c "user.name=$bot" -c "user.email=$id+$bot@users.noreply.github.com" commit -q -m $publication.title
    if ($LASTEXITCODE -or (git rev-parse 'HEAD^{tree}') -cne $publication.tree) { Block 'cannot commit the checked candidate' }
    git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push -q "--force-with-lease=refs/heads/$($publication.branch):" "https://github.com/$repo.git" "HEAD:refs/heads/$($publication.branch)"
    if ($LASTEXITCODE) { Block 'cannot push the candidate branch' }
    $url = gh pr create --repo $repo --base main --head $publication.branch --title $publication.title --body-file "$env:RUNNER_TEMP/body.md"
    if ($LASTEXITCODE) { Block 'cannot open the pull request' }
    Write-Summary "Opened $url at $(git rev-parse HEAD)"
}

& "Invoke-$Phase"
