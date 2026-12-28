<!--
Thank you for the pull request. An automated staged review reads this
description, and maintainers decide from it, so clear facts here save rounds.
Remove HTML comments once filled in.
-->

## Summary

<!-- The concrete problem or need, and what this PR changes. Link the issue if there is one. -->

## Verification

<!--
What you ran and what you observed (e.g. `make all && make tvos`,
`scripts/test-repo-invariants.sh`, relevant `scripts/test-*.sh`,
`./scripts/check-packages.sh`). For on-device behavior changes, include the
device/environment, iOS or tvOS version, bootstrap layout (rootless, RootHide,
or rootful), commands run, and observed output. State plainly what you could
not test.
-->

## AI assistance

<!-- Harness and model, e.g. "Claude Code, Claude Opus"; "unknown" if your session does not tell you; "None" if no AI was used. -->

## Self Agent Review Report

<!--
Required for every pull request (enforced by the PR hygiene check).
Complete a staged self-review following `.github/prompts/auto-code-review.md`
before opening or updating the PR.
-->

### Stage 1: Requirement

<!-- Why this change is needed (fix vs addition), whether existing code already covers it, and why the scope is minimal. -->

### Stage 2: Implementation approach

<!-- Why this mechanism addresses the root cause, key invariants checked (iOS/tvOS 15.0 import floor, target isolation, dynamic JavaScriptCore loading, no process-launch imports, entitlements sync, SwiftPM consumer safety), and what on-device or host test evidence is included or still pending. -->

### Stage 3: Code & Verification

<!-- Result of reviewing the full merge-base diff: edge cases, ARC/memory/error-handling checks, tests run, and known limitations or remaining risks. -->
