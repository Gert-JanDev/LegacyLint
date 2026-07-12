# LegacyLint — Delphi static analysis for CI

[**LegacyLint**](https://legacylint.com) finds bugs, code smells, and modernization opportunities in
**Delphi / Object Pascal** codebases — and comments them **directly on your pull requests**.

This repo is the official **GitHub Action**. Add it to any repo to get inline PR annotations plus a
summary comment on every pull request.

- 📚 [Rule catalog](https://legacylint.com/rules) · 🔧 [CI docs](https://legacylint.com/docs/ci) · 💬 [FAQ](https://legacylint.com/docs/faq)
- ✅ Works on **private and public** repos — no GitHub Advanced Security required
- ✅ Inline annotations on the PR diff **+** a single, auto-updating summary comment
- ✅ Reports only what the PR changed by default (`changed-lines`), configurable to `all`

## Quick start

```yaml
name: LegacyLint
on:
  pull_request:
    paths: ['**/*.pas', '**/*.dpr', '**/*.inc']

permissions:
  contents: read
  pull-requests: write   # needed to post the PR comment

jobs:
  legacylint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Gert-JanDev/LegacyLint@v1
        with:
          api-key: ${{ secrets.LEGACYLINT_API_KEY }}
          project-key: my-app
```

1. Create a project at [legacylint.com](https://legacylint.com) and copy its **project key** and
   **API key** from the project's **CI Integration** page.
2. Add the API key as the `LEGACYLINT_API_KEY` repository secret.
3. Open a PR touching `.pas` files — findings appear inline and in a summary comment.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `api-key` | _(required)_ | LegacyLint project API key. Pass via a secret. |
| `project-key` | _(required)_ | LegacyLint project key. |
| `path` | `.` | Path to scan. |
| `report-scope` | `changed-lines` | `changed-lines`, `all`, or `new-vs-base`. |
| `fail-on` | `error` | Fail the job at this severity or higher: `error`, `warning`, `none`. |
| `comment` | `true` | Post/update a summary comment on the PR. |
| `annotate` | `true` | Emit inline annotations on the PR diff. |
| `max-issues-per-file` | `200` | Cap issues reported per file. |
| `server-url` | `https://api.legacylint.com` | LegacyLint API base URL. |
| `github-token` | `${{ github.token }}` | Token for annotations/comment. |

## Report scope

- **`changed-lines`** (default) — only findings on lines this PR added/modified. Lowest noise, best
  for legacy codebases.
- **`all`** — every finding in the scanned files, including pre-existing issues.
- **`new-vs-base`** — _coming soon_; currently falls back to `changed-lines`.

## How it works

1. Downloads the native (AOT) LegacyLint CLI.
2. Scans your code and uploads results to your [LegacyLint dashboard](https://legacylint.com).
3. Filters findings by `report-scope`, emits inline annotations, writes a job summary, and upserts
   one PR comment.
4. Fails the job per `fail-on`.

## Permissions

The PR summary comment needs `pull-requests: write`. For annotations-only, set `comment: false`.

---

**LegacyLint** — ship better Delphi code. [legacylint.com](https://legacylint.com) ·
[Rules](https://legacylint.com/rules) · [Pricing](https://legacylint.com/pricing) ·
[Docs](https://legacylint.com/docs)
