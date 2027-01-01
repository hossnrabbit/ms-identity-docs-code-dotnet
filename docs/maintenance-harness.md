# Maintaining the documentation samples

The [Update identity packages](../.github/workflows/maintenance-update.yml) workflow keeps the samples on current stable releases of Microsoft Authentication Library (MSAL, `Microsoft.Identity.Client*`) and Microsoft.Identity.Web (`Microsoft.Identity.Web*`). It runs every Monday and on demand from `main`, and opens at most one pull request. It never merges. [Sample CI](sample-ci.md) supplies the checks on that pull request.

## What a run does

1. **Discover.** Lists the direct references in tracked sample projects and the stable, listed NuGet.org releases newer than each. A release counts only if it has a published GitHub release and its package was built from the tagged commit or an ancestor of it. No AI is used. The run ends here, green, if nothing is eligible.
2. **Plan.** An AI planner proposes one version for every eligible reference. A script accepts only verified, newer versions, with all Microsoft.Identity.Web packages in a project on the same version.
3. **Check the dependency change alone.** Each affected sample builds and runs its tests with the runner and SDK from the Sample CI matrix. Its production advisories are compared with the same audit of the exact base. A new or more severe advisory, or an incomplete audit, rejects the candidate.
4. **Fix, if needed.** An AI planner diagnoses the actual failures. For build and test failures it also gets the library source before and after the update. A separate AI implementer then writes the edits, and every check runs again. One repair attempt is allowed.
5. **Try one earlier release, if needed.** If the newest release is rejected, steps 2 to 4 repeat with earlier verified releases that are still newer than the current one.
6. **Publish.** An isolated job rebuilds the passing candidate from data, confirms it is identical to the checked one, and opens the pull request with a GitHub App token.

If every candidate is rejected, the run fails and the job summaries show why. An environment failure, such as an unreachable feed, also fails the run and is not treated as a library problem.

## Limits on generated changes

- Edits are limited to the updated project files and the `.cs`, `.cshtml`, and `.razor` files of those samples. Tests, workflows, and target frameworks cannot change.
- An extra dependency is allowed only at the version that an advisory lists as patched, or that NuGet names in a downgrade error.
- Edits that remove authentication or authorization calls, add `AllowAnonymous`, suppress warnings, or turn off validation are rejected.
- AI jobs have read-only repository access and no publishing credentials. Jobs that run package code have no secrets.

These rules narrow what a reviewer must check but do not replace the review. Passing builds and tests do not prove that an interactive sign-in works.

## Projects that are skipped

The pull request and the run summary name each skipped project with the reason:

- An open pull request to `main` already changes the project file.
- The newest release has no target that is compatible with the project.
- The project has a `packages.lock.json` file, a conditional reference, or a version format that the updater does not support.
- The project is missing from the Sample CI matrix, as `xplat-maui` is.

Floating references such as `4.*` change only when a new major version is released. All eligible projects are updated together, so one project that cannot be fixed blocks the others until someone resolves it.

## Setup

1. Create the environment `maintenance-publisher` and restrict its deployment branches to `main`.
2. Install a GitHub App on this repository only, with **Contents: write** and **Pull requests: write**.
3. Add the App's private key to the environment as the secret `MAINTENANCE_APP_PRIVATE_KEY`, and its client ID as the variable `MAINTENANCE_APP_CLIENT_ID`.
4. The expected App is `id4s-sample-maintenance-automation`. In a fork, set the variable `FORK_MAINTENANCE_APP_SLUG` to the fork's own App.
5. Allow Copilot CLI to use the workflow token. The AI jobs request `copilot-requests: write` and need no stored credential.

The workflow runs only in the repositories named in its first job.

## Test the updater

```powershell
pwsh -NoProfile -File maintenance/Test-Updater.ps1
```

The tests need PowerShell 7 and a .NET SDK of the same processor architecture. They use no network or credentials. To test the whole flow, run the workflow in a fork. Run it again while its pull request is open to confirm that it skips those projects.
