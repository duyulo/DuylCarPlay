---
name: git-commit
description: Prepare and create Conventional Commits for CarWithin. Use when a contributor asks to commit changes, split a diff into commits, or invokes /commit.
license: MIT
allowed-tools: Bash
---

# Git Commit

Read the [contribution guide](../../../CONTRIBUTING.md) before preparing commits. Keep each commit focused on one independently reviewable change and choose the type and scope from the actual diff.

## Conventional Commit Format

```text
<type>(<scope>): <summary>
```

For repository-wide changes, use `<type>: <summary>`. Write a plain-text title without emoji. After the colon and one space, describe the change directly. Use the body for context or a footer for an associated issue when helpful.

## Commit Types

| Type | Purpose |
| --- | --- |
| `feat` | New feature |
| `fix` | Bug fix |
| `docs` | Documentation only |
| `style` | Formatting/style (no logic) |
| `refactor` | Code refactor (no feature/fix) |
| `perf` | Performance improvement |
| `test` | Add/update tests |
| `build` | Build system/dependencies |
| `ci` | CI/config changes |
| `chore` | Maintenance/misc |
| `revert` | Revert commit |

## Breaking Changes

```
# Exclamation mark after type/scope
feat!: remove deprecated endpoint

# BREAKING CHANGE footer
feat(config): allow config to extend other configs

BREAKING CHANGE: `extends` key behavior changed
```

## Workflow

### 1. Analyze Diff

```bash
# If files are staged, use staged diff
git diff --staged

# If nothing staged, use working tree diff
git diff

# Also check status
git status --porcelain
```

### 2. Stage Files (if needed)

If nothing is staged or you want to group changes differently:

```bash
# Stage specific files
git add path/to/file1 path/to/file2

# Stage by pattern
git add *.test.*
git add src/components/*

# Interactive staging
git add -p
```

**Never commit secrets** (.env, credentials.json, private keys).

### 3. Determine Commit Message Language

Choose the natural language for the description and body before drafting the message. Use this priority order:

1. An explicit language request in the current conversation (for example, “commit 用中文”) wins.
2. Repository instructions and contribution documents (`AGENTS.md`, `CONTRIBUTING*`, release guides, or commit message templates) take precedence over inference.
3. Inspect recent commit subjects with `git log -20 --pretty=%s` and use the language used by the clear majority. Count the descriptive text, not the Conventional Commit type or scope; Chinese characters are strong evidence for Chinese, while consistently English prose is strong evidence for English.
4. If history is mixed, inspect the main README and maintainer-facing documentation for the dominant project language. If there is still no clear signal, use English.

Keep Conventional Commit keywords such as `feat`, `fix`, `docs`, and the scope in their standard form. Translate the descriptive text and body, not the parseable header grammar.

Examples:

```text
# Chinese project or explicit Chinese request
feat(ios): 支持扫描仪表二维码填入 Wi-Fi 参数

# English project with no contrary instruction
feat(auth): add passkey sign-in
```

### 4. Generate Commit Message

Analyze the diff to determine:

- **Type**: What kind of change is staged?
- **Scope**: What area/module is affected?
- **Language**: Use the language selected in the previous step for the description and body.
- **Description**: One-line summary of what changed (present tense, imperative mood, <72 chars)

Examples:

```text
feat(auth): add passkey sign-in
fix(parser): handle empty input
docs: clarify release workflow
refactor(core)!: remove legacy adapter
```

### 5. Execute Commit

```bash
# Single line
git commit -m "<type>(<scope>): <summary>"

# Multi-line with body/footer
git commit -m "$(cat <<'EOF'
<type>(<scope>): <summary>

<optional body>

<optional footer>
EOF
)"
```

## Best Practices

- One logical change per commit
- Present tense: "add" not "added"
- Imperative mood: "fix bug" not "fixes bug"
- Reference issues: `Closes #123`, `Refs #456`
- Keep description under 72 characters

## Git Safety Protocol

- NEVER update git config
- NEVER run destructive commands (--force, hard reset) without explicit request
- NEVER skip hooks (--no-verify) unless user asks
- NEVER force push to main/master
- If commit fails due to hooks, fix and create NEW commit (don't amend)
