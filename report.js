// LegacyLint PR reporter — run inside actions/github-script.
// Reads the CLI's JSON report, filters by scope, emits inline annotations, writes a job
// summary, and upserts a single PR comment. Severity in the report is numeric: 0=info, 1=warning,
// 2=error.
const fs = require('fs')

const COMMENT_MARKER = '<!-- legacylint-report -->'
const SEV = { 0: 'notice', 1: 'warning', 2: 'error' }
const SEV_RANK = { none: 99, error: 2, warning: 1, notice: 0, info: 0 }

const norm = (p) => (p || '').replace(/\\/g, '/').replace(/^\.\//, '')

module.exports = async ({ github, context, core }, opts) => {
  const { reportPath, scope, failOn, comment, annotate } = opts

  let findings = []
  try {
    findings = JSON.parse(fs.readFileSync(reportPath, 'utf8')) || []
  } catch (e) {
    core.warning(`Could not read ${reportPath}: ${e.message}`)
  }

  const pr = context.payload.pull_request
  let selected = findings

  if (pr && (scope === 'changed-lines' || scope === 'new-vs-base')) {
    if (scope === 'new-vs-base') {
      core.notice("report-scope 'new-vs-base' is not available yet; using 'changed-lines'.")
    }
    const changed = await getChangedLines(github, context, pr)
    selected = findings.filter((f) => {
      const lines = changed.get(norm(f.filePath))
      if (!lines) return false
      const start = f.startLine || 1
      const end = f.endLine && f.endLine >= start ? f.endLine : start
      for (let l = start; l <= end; l++) if (lines.has(l)) return true
      return false
    })
  } else if (!pr && scope !== 'all') {
    core.info('Not a pull request; reporting all findings.')
  }

  // Inline annotations.
  if (annotate) {
    for (const f of selected) {
      const level = SEV[f.severity] ?? 'notice'
      const props = {
        title: `${f.ruleId}${f.ruleName ? ': ' + f.ruleName : ''}`,
        file: norm(f.filePath),
        startLine: f.startLine || 1,
        endLine: f.endLine && f.endLine >= (f.startLine || 1) ? f.endLine : f.startLine || 1,
      }
      core[level](f.message || f.ruleId, props)
    }
  }

  const counts = tally(selected)
  const totalCounts = tally(findings)

  // Job summary.
  await core.summary
    .addHeading('LegacyLint — Delphi static analysis')
    .addRaw(
      `Reported **${selected.length}** finding(s) (scope: \`${scope}\`) — ` +
        `🔴 ${counts.error} error · 🟡 ${counts.warning} warning · 🔵 ${counts.notice} info. ` +
        `Scanned total: ${findings.length}.`
    )
    .addTable([
      [
        { data: 'Severity', header: true },
        { data: 'Rule', header: true },
        { data: 'File', header: true },
        { data: 'Line', header: true },
        { data: 'Message', header: true },
      ],
      ...selected.slice(0, 50).map((f) => [
        SEV[f.severity] || 'note',
        f.ruleId,
        norm(f.filePath),
        String(f.startLine || 1),
        (f.message || '').slice(0, 160),
      ]),
    ])
    .write()

  // PR comment (upsert).
  if (comment && pr) {
    const body = buildComment(selected, counts, totalCounts, findings.length, scope)
    await upsertComment(github, context, pr.number, body)
  }

  // Pass/fail.
  const threshold = SEV_RANK[failOn] ?? 2
  const worst = selected.reduce((m, f) => Math.max(m, f.severity ?? 0), -1)
  const atOrAbove = selected.filter((f) => (f.severity ?? 0) >= threshold).length
  if (failOn !== 'none' && worst >= threshold) {
    core.setFailed(
      `LegacyLint: ${atOrAbove} finding(s) at or above '${failOn}' severity (of ${selected.length} reported).`
    )
  } else {
    core.info(`LegacyLint: ${selected.length} finding(s) reported; not failing (fail-on=${failOn}).`)
  }
}

function tally(items) {
  const c = { error: 0, warning: 0, notice: 0 }
  for (const f of items) c[SEV[f.severity] || 'notice']++
  return c
}

// Map of changed file path -> Set of added/modified line numbers (new side of the diff).
async function getChangedLines(github, context, pr) {
  const map = new Map()
  const files = await github.paginate(github.rest.pulls.listFiles, {
    owner: context.repo.owner,
    repo: context.repo.repo,
    pull_number: pr.number,
    per_page: 100,
  })
  for (const file of files) {
    if (!file.patch) continue
    const lines = new Set()
    let newLine = 0
    for (const raw of file.patch.split('\n')) {
      const hunk = raw.match(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/)
      if (hunk) {
        newLine = parseInt(hunk[1], 10)
        continue
      }
      if (raw.startsWith('+')) {
        lines.add(newLine)
        newLine++
      } else if (raw.startsWith('-')) {
        // removed line — does not advance the new-side counter
      } else {
        newLine++
      }
    }
    map.set(norm(file.filename), lines)
  }
  return map
}

function buildComment(selected, counts, totalCounts, scannedTotal, scope) {
  const lines = []
  lines.push(COMMENT_MARKER)
  lines.push('## 🔍 LegacyLint — Delphi static analysis')
  if (selected.length === 0) {
    lines.push('')
    lines.push(`✅ No findings on this PR (scope: \`${scope}\`). Scanned ${scannedTotal} total finding(s) across the codebase.`)
    return lines.join('\n')
  }
  lines.push('')
  lines.push(
    `**${selected.length}** finding(s) on this PR (scope: \`${scope}\`) — ` +
      `🔴 ${counts.error} error · 🟡 ${counts.warning} warning · 🔵 ${counts.notice} info.`
  )
  lines.push('')
  lines.push('| Severity | Rule | File:Line | Message |')
  lines.push('| --- | --- | --- | --- |')
  const icon = { error: '🔴', warning: '🟡', notice: '🔵' }
  for (const f of selected.slice(0, 30)) {
    const sev = SEV[f.severity] || 'notice'
    const msg = (f.message || '').replace(/\|/g, '\\|').slice(0, 140)
    lines.push(`| ${icon[sev]} ${sev} | ${f.ruleId} | \`${norm(f.filePath)}:${f.startLine || 1}\` | ${msg} |`)
  }
  if (selected.length > 30) lines.push('')
  if (selected.length > 30) lines.push(`_…and ${selected.length - 30} more. See the full report in your LegacyLint dashboard._`)
  return lines.join('\n')
}

async function upsertComment(github, context, prNumber, body) {
  const { owner, repo } = context.repo
  const comments = await github.paginate(github.rest.issues.listComments, {
    owner,
    repo,
    issue_number: prNumber,
    per_page: 100,
  })
  const existing = comments.find((c) => c.body && c.body.includes(COMMENT_MARKER))
  if (existing) {
    await github.rest.issues.updateComment({ owner, repo, comment_id: existing.id, body })
  } else {
    await github.rest.issues.createComment({ owner, repo, issue_number: prNumber, body })
  }
}
