const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
    stripHtmlComments,
    extractSection,
    validatePullBody,
    shouldSkipPull,
    checkPullHygiene,
} = require('./pr-hygiene.cjs');

const VALID_EN_BODY = `
## Summary

Fix a crash when reading launchd plist paths on RootHide layouts.

## Verification

Ran \`./scripts/test-launchd-plist-paths.sh\` and \`./scripts/test-repo-invariants.sh\` locally.

## AI assistance

Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: Requirement

Fixes a reproducible path-resolution failure on RootHide installations; minimal scope with no new public API.

### Stage 2: Implementation approach

Normalizes the root prefix inside the existing plist helper without adding entitlements or private strong imports.

### Stage 3: Code & Verification

Reviewed full merge-base diff: checked nil/empty path guards, ARC ownership, and added unit coverage for RootHide roots.
`;

const VALID_ZH_BODY = `
## Summary

修复进程列表查询在短生命周期进程退出时的边界错误处理。

## AI 辅助

Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: 需求合理性

修复已复现的进程枚举瞬态失败问题，改动范围最小且不引入额外配置项。

### Stage 2: 实现方向

沿用 proc_listpids 既有封装并忽略竞态退出的 ESRCH，保持 iOS 15.0 符号下限与目标隔离约束。

### Stage 3: 代码实现

已通读完整 merge-base diff，核查缓冲释放与错误分支，补充单测并运行仓库不变量检查通过。
`;

test('valid English PR body with all three staged self-review sections passes', () => {
    const res = validatePullBody(VALID_EN_BODY);
    assert.equal(res.ok, true);
    assert.deepEqual(res.errors, []);
});

test('valid Chinese PR body passes', () => {
    const res = validatePullBody(VALID_ZH_BODY);
    assert.equal(res.ok, true);
    assert.deepEqual(res.errors, []);
});

test('compact inline bullet stage format inside Self Agent Review Report passes', () => {
    const body = `
## AI assistance
None

## Self Agent Review Report
- **Stage 1 (Requirement):** Fixes a concrete crash on empty input with minimal diff.
- **Stage 2 (Approach):** Handles empty slices at the existing boundary without changing JSON envelope output.
- **Stage 3 (Code):** Audited merge-base diff, verified bounds checks, and ran unit tests cleanly.
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, true);
});

test('rejects missing Self Agent Review Report section', () => {
    const body = `
## Summary
Some fix.

## AI assistance
None
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Self Agent Review Report')));
});

test('rejects unfilled template where only HTML comments remain', () => {
    const templateLike = `
## AI assistance
<!-- Harness and model -->

## Self Agent Review Report
### Stage 1: Requirement
<!-- Why this change is needed -->
### Stage 2: Implementation approach
<!-- Approach notes -->
### Stage 3: Code & Verification
<!-- Code review notes -->
`;
    const res = validatePullBody(templateLike);
    assert.equal(res.ok, false);
    assert.equal(res.errors.length, 4);
});

test('rejects placeholder-only or overly terse stage entries', () => {
    const body = `
## AI assistance
None

## Self Agent Review Report

### Stage 1: Requirement
TBD

### Stage 2: Implementation approach
LGTM

### Stage 3: Code & Verification
looks good
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.equal(res.errors.length, 3);
});

test('rejects missing Stage 2 when Stage 1 and Stage 3 are present', () => {
    const body = `
## AI assistance
Claude Code, Claude Opus

## Self Agent Review Report

### Stage 1: Requirement
Fixes an off-by-one boundary check in archive entry name validation under the C locale.

### Stage 3: Code & Verification
Checked all error paths, buffer cleanup, and ran scripts/test-archive-locale.sh.
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Stage 2')));
});

test('ignores headings inside fenced code blocks when extracting sections', () => {
    const body = `
## Summary
Example:
\`\`\`markdown
## Self Agent Review Report
### Stage 1: Requirement
Fake text inside a code block that must not satisfy the real check.
### Stage 2: Implementation approach
Fake text inside a code block that must not satisfy the real check.
### Stage 3: Code & Verification
Fake text inside a code block that must not satisfy the real check.
\`\`\`

## AI assistance
None
`;
    const res = validatePullBody(body);
    assert.equal(res.ok, false);
    assert.ok(res.errors.some(err => err.includes('Missing `## Self Agent Review Report`')));
});

test('stripHtmlComments removes multiline comments cleanly', () => {
    assert.equal(stripHtmlComments('a<!-- hidden\nblock -->b').trim(), 'ab');
    assert.equal(extractSection('## AI assistance\n<!-- comment -->\nNone\n', /^##\s+AI assistance$/i), 'None');
});

test('shouldSkipPull exempts bots and bot-skip label only', () => {
    assert.ok(shouldSkipPull({ user: { type: 'Bot', login: 'dependabot[bot]' }, labels: [] }));
    assert.ok(shouldSkipPull({ user: { type: 'User', login: 'dev' }, labels: [{ name: 'bot-skip' }] }));
    assert.equal(shouldSkipPull({ user: { type: 'User', login: 'dev' }, labels: [] }), null);
});

test('checkPullHygiene fails core when PR body lacks Self Agent Review Report and succeeds when valid', async () => {
    const makeCore = () => {
        const errors = [];
        let failed = null;
        return {
            errors,
            get failed() { return failed; },
            info() {},
            error(msg) { errors.push(msg); },
            setFailed(msg) { failed = msg; },
        };
    };

    const failCore = makeCore();
    const failRes = await checkPullHygiene({
        github: {
            rest: {
                pulls: {
                    async get() {
                        return { data: { number: 42, body: 'No template used', user: { login: 'alice' }, labels: [] } };
                    },
                },
            },
        },
        context: { repo: { owner: 'owngoal-dev', repo: 'icli' }, payload: { pull_request: { number: 42 } } },
        core: failCore,
    });
    assert.equal(failRes.ok, false);
    assert.ok(failCore.failed);
    assert.ok(failCore.errors.length >= 2);

    const passCore = makeCore();
    const passRes = await checkPullHygiene({
        github: {
            rest: {
                pulls: {
                    async get() {
                        return { data: { number: 43, body: VALID_EN_BODY, user: { login: 'alice' }, labels: [] } };
                    },
                },
            },
        },
        context: { repo: { owner: 'owngoal-dev', repo: 'icli' }, payload: { pull_request: { number: 43 } } },
        core: passCore,
    });
    assert.equal(passRes.ok, true);
    assert.equal(passCore.failed, null);
});
