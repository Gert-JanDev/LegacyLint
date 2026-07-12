<#
.SYNOPSIS
  Posts LegacyLint findings as inline comments on an Azure DevOps pull request.

.DESCRIPTION
  Reads the LegacyLint CLI's JSON report (--format json) and, when the build is a PR build,
  creates inline PR threads for each finding plus a single upserted summary thread, then
  optionally fails the task based on severity.

  Uses the Azure DevOps REST API (api-version 7.1) with the build's own OAuth token
  ($(System.AccessToken)). The pipeline must:
    - enable "Allow scripts to access the OAuth token" (or set persistCredentials),
    - map the token into the environment:  env: { SYSTEM_ACCESSTOKEN: $(System.AccessToken) }
    - grant the Build Service identity "Contribute to pull requests" on the repo.

  Severity in the report is numeric: 0 = info, 1 = warning, 2 = error.

.NOTES
  Scope 'changed-files' filters findings to files touched by the PR (Azure DevOps does not expose
  per-line PR diffs as cheaply as GitHub, so scoping is file-level). 'all' reports everything.
#>
[CmdletBinding()]
param(
    [string]$ReportPath = 'legacylint-report.json',
    [ValidateSet('changed-files', 'all')]
    [string]$Scope = 'changed-files',
    [ValidateSet('error', 'warning', 'none')]
    [string]$FailOn = 'error',
    [bool]$Comment = $true,
    [bool]$Annotate = $true,
    [int]$MaxIssuesPerFile = 200
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$MARKER = '<!-- legacylint -->'
$SEV_NAME = @{ 0 = 'info'; 1 = 'warning'; 2 = 'error' }
$SEV_RANK = @{ 'none' = 99; 'error' = 2; 'warning' = 1; 'info' = 0 }

function Get-Env([string]$name) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $null }
    return $v
}

# Normalize a finding path to the repo-relative, forward-slashed, leading-slash form Azure DevOps uses.
function Normalize-Path([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    $n = $p -replace '\\', '/'
    $n = $n -replace '^\./', ''
    if (-not $n.StartsWith('/')) { $n = "/$n" }
    return $n
}

# ---- load findings -----------------------------------------------------------------------------
if (-not (Test-Path $ReportPath)) {
    Write-Host "LegacyLint: report '$ReportPath' not found; nothing to report."
    exit 0
}
# Assign first, then wrap: in Windows PowerShell 5.1, ConvertFrom-Json emits a JSON array as a
# single object, so @(... | ConvertFrom-Json) would collapse to Count 1. Wrapping the variable
# forces enumeration consistently across PowerShell 5.1 and 7+.
$parsed = Get-Content $ReportPath -Raw | ConvertFrom-Json
$findings = @($parsed)
Write-Host "LegacyLint: $($findings.Count) finding(s) in report."

# ---- Azure DevOps PR context -------------------------------------------------------------------
$collectionUri = Get-Env 'SYSTEM_COLLECTIONURI'
$project       = Get-Env 'SYSTEM_TEAMPROJECT'
$repoId        = (Get-Env 'BUILD_REPOSITORY_ID'); if (-not $repoId) { $repoId = Get-Env 'BUILD_REPOSITORY_NAME' }
$prId          = Get-Env 'SYSTEM_PULLREQUEST_PULLREQUESTID'
$token         = Get-Env 'SYSTEM_ACCESSTOKEN'

$isPr = -not [string]::IsNullOrWhiteSpace($prId)
$canPost = $isPr -and $token -and $collectionUri -and $project -and $repoId

if ($isPr -and -not $token) {
    Write-Host "##vso[task.logissue type=warning]LegacyLint: SYSTEM_ACCESSTOKEN is not set. Map it via env SYSTEM_ACCESSTOKEN to `$(System.AccessToken) to post PR comments."
}

$headers = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }
$prBase = if ($canPost) { "$collectionUri$project/_apis/git/repositories/$repoId/pullRequests/$prId" } else { $null }

# ---- scope filter ------------------------------------------------------------------------------
$selected = $findings
if ($canPost -and $Scope -eq 'changed-files') {
    try {
        $iterations = (Invoke-RestMethod -Uri "$prBase/iterations?api-version=7.1" -Headers $headers -Method Get).value
        $lastIter = ($iterations | Select-Object -Last 1).id
        $changes = (Invoke-RestMethod -Uri "$prBase/iterations/$lastIter/changes?api-version=7.1" -Headers $headers -Method Get).changeEntries
        $changedFiles = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($c in $changes) {
            if ($c.item -and $c.item.path) { [void]$changedFiles.Add(($c.item.path -replace '\\', '/')) }
        }
        $selected = @($findings | Where-Object { $changedFiles.Contains((Normalize-Path $_.filePath)) })
        Write-Host "LegacyLint: $($selected.Count)/$($findings.Count) finding(s) fall in the $($changedFiles.Count) changed file(s)."
    }
    catch {
        Write-Host "##vso[task.logissue type=warning]LegacyLint: could not read PR changes ($($_.Exception.Message)); reporting all findings."
    }
}

# cap per file
if ($MaxIssuesPerFile -gt 0) {
    $selected = @($selected | Group-Object { Normalize-Path $_.filePath } | ForEach-Object { $_.Group | Select-Object -First $MaxIssuesPerFile })
}

# ---- existing threads (idempotency) ------------------------------------------------------------
$existingKeys = [System.Collections.Generic.HashSet[string]]::new()
$summaryThreadId = $null
if ($canPost) {
    try {
        $threads = (Invoke-RestMethod -Uri "$prBase/threads?api-version=7.1" -Headers $headers -Method Get).value
        foreach ($t in $threads) {
            $first = $t.comments | Select-Object -First 1
            if (-not $first -or -not $first.content) { continue }
            if ($first.content -notmatch [regex]::Escape($MARKER)) { continue }
            if ($first.content -match 'legacylint-summary') { $summaryThreadId = $t.id; continue }
            if ($t.threadContext -and $t.threadContext.filePath) {
                $line = if ($t.threadContext.rightFileStart) { $t.threadContext.rightFileStart.line } else { 0 }
                $secondLine = ($first.content -split "\r?\n")[1]
                [void]$existingKeys.Add("$($t.threadContext.filePath)|$line|$secondLine")
            }
        }
    }
    catch { Write-Host "##vso[task.logissue type=warning]LegacyLint: could not list existing threads: $($_.Exception.Message)" }
}

# ---- inline threads ----------------------------------------------------------------------------
$counts = @{ error = 0; warning = 0; info = 0 }
$posted = 0
foreach ($f in $selected) {
    $sev = [int]$f.severity
    $counts[$SEV_NAME[$sev]]++

    # also emit an Azure Pipelines log annotation (shows on the build, file-linked)
    $logType = if ($sev -eq 2) { 'error' } else { 'warning' }
    $srcPath = ($f.filePath -replace '\\', '/') -replace '^/', ''
    Write-Host "##vso[task.logissue type=$logType;sourcepath=$srcPath;linenumber=$($f.startLine);columnnumber=1;code=$($f.ruleId)]$($f.message)"

    if (-not ($Annotate -and $canPost)) { continue }

    $path = Normalize-Path $f.filePath
    $line = [int]$f.startLine; if ($line -lt 1) { $line = 1 }
    $endLine = if ($f.endLine -and [int]$f.endLine -ge $line) { [int]$f.endLine } else { $line }
    $ruleSuffix = if ($f.ruleName) { ": $($f.ruleName)" } else { '' }
    $title = "$($f.ruleId)$ruleSuffix"
    $content = "$MARKER`n$title`n`n**$($SEV_NAME[$sev])** - $($f.message)"

    $key = "$path|$line|$title"
    if ($existingKeys.Contains($key)) { continue }  # already commented on a previous run

    $body = @{
        comments      = @(@{ parentCommentId = 0; content = $content; commentType = 1 })
        status        = 'active'
        threadContext = @{
            filePath       = $path
            rightFileStart = @{ line = $line; offset = 1 }
            rightFileEnd   = @{ line = $endLine; offset = 1 }
        }
    } | ConvertTo-Json -Depth 6

    try {
        Invoke-RestMethod -Uri "$prBase/threads?api-version=7.1" -Headers $headers -Method Post -Body $body | Out-Null
        $posted++
    }
    catch { Write-Host "##vso[task.logissue type=warning]LegacyLint: failed to post thread for ${path}:${line} - $($_.Exception.Message)" }
}
if ($canPost -and $Annotate) { Write-Host "LegacyLint: posted $posted new inline comment(s)." }

# ---- summary thread (upsert) -------------------------------------------------------------------
if ($Comment -and $canPost) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add($MARKER)
    $lines.Add('<!-- legacylint-summary -->')
    $lines.Add('## LegacyLint - Delphi static analysis')
    $lines.Add('')
    if ($selected.Count -eq 0) {
        $lines.Add("No findings on this PR (scope: ``$Scope``). Scanned $($findings.Count) total finding(s).")
    }
    else {
        $lines.Add("**$($selected.Count)** finding(s) on this PR (scope: ``$Scope``) - $($counts.error) error, $($counts.warning) warning, $($counts.info) info.")
        $lines.Add('')
        $lines.Add('| Severity | Rule | File:Line | Message |')
        $lines.Add('| --- | --- | --- | --- |')
        foreach ($f in ($selected | Select-Object -First 30)) {
            $sev = [int]$f.severity
            $msg = ($f.message -replace '\|', '\|')
            if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) }
            $fileLine = "$((Normalize-Path $f.filePath).TrimStart('/')):$($f.startLine)"
            $lines.Add("| $($SEV_NAME[$sev]) | $($f.ruleId) | ``$fileLine`` | $msg |")
        }
        if ($selected.Count -gt 30) {
            $lines.Add('')
            $lines.Add("_...and $($selected.Count - 30) more. See the full report in your LegacyLint dashboard._")
        }
    }
    $summaryContent = ($lines -join "`n")
    try {
        if ($summaryThreadId) {
            $patch = @{ content = $summaryContent } | ConvertTo-Json
            Invoke-RestMethod -Uri "$prBase/threads/$summaryThreadId/comments/1?api-version=7.1" -Headers $headers -Method Patch -Body $patch | Out-Null
        }
        else {
            $summaryBody = @{ comments = @(@{ parentCommentId = 0; content = $summaryContent; commentType = 1 }); status = 'closed' } | ConvertTo-Json -Depth 6
            Invoke-RestMethod -Uri "$prBase/threads?api-version=7.1" -Headers $headers -Method Post -Body $summaryBody | Out-Null
        }
    }
    catch { Write-Host "##vso[task.logissue type=warning]LegacyLint: failed to upsert summary thread: $($_.Exception.Message)" }
}

# ---- pass/fail ---------------------------------------------------------------------------------
$threshold = $SEV_RANK[$FailOn]
$worst = -1
foreach ($f in $selected) { if ([int]$f.severity -gt $worst) { $worst = [int]$f.severity } }
$atOrAbove = @($selected | Where-Object { [int]$_.severity -ge $threshold }).Count

if ($FailOn -ne 'none' -and $worst -ge $threshold) {
    Write-Host "##vso[task.logissue type=error]LegacyLint: $atOrAbove finding(s) at or above '$FailOn' severity (of $($selected.Count) reported)."
    Write-Host "##vso[task.complete result=Failed;]LegacyLint gate failed."
    exit 1
}

Write-Host "LegacyLint: $($selected.Count) finding(s) reported; not failing (fail-on=$FailOn)."
exit 0
