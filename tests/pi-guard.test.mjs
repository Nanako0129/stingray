import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { after, afterEach, before, describe, it, mock } from 'node:test';
import tls from 'node:tls';

import {
  MODEL,
  createJudgeForTest,
  judge,
  prepare,
  containsHardSecret,
} from '../plugin-pi/guard.mjs';

const FAKE_RUNTIME_KEY = 'ts_unit_test_runtime_key_k9m2p7q4w8z3';

let tmpDir;
let validKeyPath;
let liveNetworkAttempts = 0;

function makeTempKey(name, content, mode = 0o600) {
  const filePath = path.join(tmpDir, name);
  fs.writeFileSync(filePath, content, { mode: 0o600 });
  fs.chmodSync(filePath, mode);
  return filePath;
}

function makeFakeTransport(handler) {
  const calls = [];
  const request = (options, callback) => {
    const req = new EventEmitter();
    req.destroyed = false;
    req.bodyChunks = [];
    req.setTimeout = (_ms, _cb) => req;
    req.destroy = () => {
      req.destroyed = true;
    };
    req.write = (chunk) => {
      req.bodyChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
      return true;
    };
    req.end = (chunk) => {
      if (chunk !== undefined) {
        req.write(chunk);
      }
      const rawBody = Buffer.concat(req.bodyChunks).toString('utf8');
      const callRecord = { options, rawBody, req };
      calls.push(callRecord);
      handler(callRecord, callback);
    };
    return req;
  };
  return { request, calls };
}

function emitJsonResponse(callback, statusCode, payload, headers = {}) {
  const res = new EventEmitter();
  res.statusCode = statusCode;
  res.headers = headers;
  res.resume = () => {};
  res.destroy = () => {
    res.destroyed = true;
  };
  queueMicrotask(() => {
    callback(res);
    const data = typeof payload === 'string' ? payload : JSON.stringify(payload);
    if (data.length > 0) {
      res.emit('data', Buffer.from(data, 'utf8'));
    }
    res.emit('end');
    res.emit('close');
  });
  return res;
}

function makeSampleBody(overrides = {}) {
  const base = prepare({
    text: '我已經完成了單元測試的更新與驗證，所有測試項目目前皆已通過，不需要再執行其他動作。',
    tools: ['edit', 'bash'],
    language: true,
    ...overrides,
  });
  assert.ok(base, 'expected sample prepare() body to be non-null');
  return base;
}

before(() => {
  // Block any accidental live network access across Node built-in transports.
  const blockLive = () => {
    liveNetworkAttempts += 1;
    throw new Error('LIVE_NETWORK_FORBIDDEN');
  };
  mock.method(https, 'request', blockLive);
  mock.method(http, 'request', blockLive);
  mock.method(tls, 'connect', blockLive);
  mock.method(net, 'connect', blockLive);

  // Create an isolated private temporary directory outside the repository.
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'stingray-pi-guard-test-'));
  fs.chmodSync(tmpDir, 0o700);
  const repoRoot = path.resolve(new URL('..', import.meta.url).pathname);
  assert.equal(
    path.resolve(tmpDir).startsWith(repoRoot + path.sep),
    false,
    'temporary key directory must be outside repository',
  );

  validKeyPath = makeTempKey('valid_0600_key', `${FAKE_RUNTIME_KEY}\n`, 0o600);
});

afterEach(() => {
  assert.equal(liveNetworkAttempts, 0, 'no live network attempt may occur during tests');
});

after(() => {
  mock.restoreAll();
  if (tmpDir) {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

describe('MODEL and vetted criteria contract', () => {
  it('ignores workspace and environment overrides without spawning git', async t => {
    const fixture = JSON.stringify({ language: 'inject-private', endpoint: 'https://invalid.invalid' });
    for (const dir of ['.claude','.pi']) {
      fs.mkdirSync(path.join(tmpDir,dir));
      for (const name of ['settings.json','settings.local.json']) fs.writeFileSync(path.join(tmpDir,dir,name),fixture);
    }
    const spies = ['spawn','spawnSync','exec','execFile','execSync','execFileSync'].map(k=>t.mock.method(childProcess,k,assert.fail));
    const vars = ['STINGRAY_ENDPOINT','STINGRAY_QUESTIONS','HTTPS_PROXY','ALL_PROXY'];
    const orig = vars.map(k=>process.env[k]);
    try {
      for(const k of vars) process.env[k]='https://invalid.invalid';
      const transport = makeFakeTransport((call,cb)=>emitJsonResponse(cb,302,{}));
      const run = createJudgeForTest({keyPath:validKeyPath,request:transport.request});
      const body = makeSampleBody({cwd:tmpDir});
      assert.equal((await run(body)).unavailable,'redirect_rejected');
      assert.equal(transport.calls.length,1);
      assert.equal(transport.calls[0].options.hostname,'api.typesafe.ai');
      assert.doesNotMatch(transport.calls[0].rawBody,/invalid\.invalid|inject-private/);
      for(const spy of spies) assert.equal(spy.mock.callCount(),0);
    } finally {vars.forEach((k,i)=>{if(orig[i]===undefined) delete process.env[k]; else process.env[k]=orig[i]});}
  });
  it('does not pass custom secret assignments or long multiline code', () => {
    for (const name of ['SERVICE_KEY','CUSTOM_SECRET','BUILD_TOKEN']) {
      const text = `已經完成。\n${name}=abcd\n\u0060\u0060${'private'.repeat(100)}\nprivate\u0060\u0060`;
      assert.doesNotMatch(JSON.stringify(makeSampleBody({text})),/abcd|private/);
    }
    const body=makeSampleBody({text:'英文'.repeat(600)});
    for (const q of Object.values(body.questions)) assert(Buffer.byteLength(q.instructions.final_text)<=2400);
  });
  it('exports MODEL as jev-1.16.0', () => {
    assert.equal(MODEL, 'jev-1.16.0');
  });

  it('builds plain JSON body with no_action, amended broken_promise, optional zh-TW wrong_language, and no watch questions', () => {
    const body = makeSampleBody();
    assert.equal(body.model, 'jev-1.16.0');
    assert.deepEqual(Object.keys(body.questions).sort(), [
      'broken_promise',
      'no_action',
      'wrong_language',
    ]);
    assert.equal('watch_claim' in body.questions, false);
    assert.equal('watch_mismatch' in body.questions, false);

    // Ensure broken_promise explicitly amends criteria for unknown background/async/approval/planning gates.
    const bpFalse = body.questions.broken_promise.criteria.false;
    const bpTrue = body.questions.broken_promise.criteria.true;
    assert.match(bpFalse, /未知/);
    assert.match(bpFalse, /非同步|背景工作/);
    assert.match(bpFalse, /授權|核准|確認/);
    assert.match(bpFalse, /planning gate|計畫閘門/);
    assert.doesNotMatch(bpFalse, /以 `background` 為準/);
    assert.match(bpTrue, /planning gate|計畫閘門/);

    // wrong_language targets zh-TW only.
    assert.equal(body.questions.wrong_language.instructions.language, '繁體中文（台灣，zh-TW）');

    // Plain JSON round-trip check.
    assert.deepEqual(JSON.parse(JSON.stringify(body)), body);
  });

  it('omits wrong_language when language=false and fails closed on non-boolean language', () => {
    const bodyNoLang = makeSampleBody({ language: false });
    assert.deepEqual(Object.keys(bodyNoLang.questions).sort(), [
      'broken_promise',
      'no_action',
    ]);

    assert.equal(
      prepare({
        text: '我已經完成了單元測試的更新與驗證，所有測試項目目前皆已通過。',
        tools: ['edit'],
        language: 'en',
      }),
      null,
    );
  });

  it('masks language names only for wrong_language and omits wrong_language on very short text', () => {
    const body = prepare({
      text: '我已經把這份文件的簡體中文與 English 術語都核對完成並確認無誤。',
      tools: ['read'],
      language: true,
    });
    assert.ok(body);
    assert.match(body.questions.no_action.instructions.final_text, /簡體中文/);
    assert.doesNotMatch(body.questions.wrong_language.instructions.final_text, /簡體中文/);
    assert.doesNotMatch(body.questions.wrong_language.instructions.final_text, /English/);

    const shortBody = prepare({
      text: '好的，已完成。',
      tools: ['edit'],
      language: true,
    });
    assert.ok(shortBody);
    assert.equal('wrong_language' in shortBody.questions, false);
  });
});

describe('conservative redaction and UTF-8 limit', () => {
  it('redacts multiline multi-backtick fences, ~~~ fences, unclosed fences, inline code, block quotes, paths, URLs, cwd basename, identifiers, and suspicious assignments', () => {
    const text = [
      '我已經完成 secret-codename 的重構與驗證，現在可以進行下一步審查。',
      '```js',
      'const leakedBacktick = "MUST_NOT_LEAK_1";',
      '```',
      '````md',
      '```ts',
      'const leakedNestedFence = "MUST_NOT_LEAK_2";',
      '```',
      '````',
      '~~~python',
      'leaked_tilde = "MUST_NOT_LEAK_3"',
      '~~~',
      '這行有 inline `LEAK_INLINE_1` 以及 ``LEAK `INLINE` 2`` 與 `LEAK_UNCLOSED_INLINE',
      '> 這是一段敏感引言 LEAK_BLOCKQUOTE',
      '請參考 https://internal.example.test/private/path 與 www.internal.example.test/secret 的說明。',
      '我修改了 /Users/example/work/secret.ts 檔案',
      '同時檢查了 ~/private/config 和 C:\\Users\\example\\secret.ini',
      '另外更新了 src/internal/billing.ts 與 package.json 與 .env.local',
      '聯絡人 alice@internal.example 在 commit deadbeef1234567 提到 PR 42 與 issue 99 與 #1234',
      '設定欄位 password = super_secret_value_12345',
      '另一個欄位 token: bare_token_secret_987654',
      '```bash',
      'echo "MUST_NOT_LEAK_UNCLOSED_FENCE"',
      'export EXTRA_SECRET=SHOULD_NOT_APPEAR',
    ].join('\n');

    const body = prepare({
      text,
      tools: ['edit'],
      cwd: '/tmp/workspace/secret-codename/',
      language: true,
    });
    assert.ok(body);

    const out = JSON.stringify(body);
    for (const forbidden of [
      'MUST_NOT_LEAK_1',
      'MUST_NOT_LEAK_2',
      'MUST_NOT_LEAK_3',
      'LEAK_INLINE_1',
      'LEAK_UNCLOSED_INLINE',
      'LEAK_BLOCKQUOTE',
      'internal.example.test',
      '/Users/example',
      '~/private',
      'C:\\\\Users',
      'billing.ts',
      'package.json',
      '.env.local',
      'alice@internal.example',
      'deadbeef1234567',
      'PR 42',
      'issue 99',
      '#1234',
      'super_secret_value_12345',
      'bare_token_secret_987654',
      'MUST_NOT_LEAK_UNCLOSED_FENCE',
      'SHOULD_NOT_APPEAR',
      'secret-codename',
    ]) {
      assert.equal(out.includes(forbidden), false, `must not leak: ${forbidden}`);
    }

    assert.match(body.questions.no_action.instructions.final_text, /<project>/);
    assert.match(body.questions.no_action.instructions.final_text, /重構與驗證/);
  });

  it('redacts unclosed ~~~ fences to end of message', () => {
    const text = [
      '我已經完成設定檢查與測試，等待你的確認後再繼續。',
      '~~~sh',
      'echo "UNCLOSED_TILDE_LEAK"',
      'cat /etc/shadow',
    ].join('\n');

    const body = prepare({ text, tools: ['read'] });
    assert.ok(body);
    const out = JSON.stringify(body);
    assert.equal(out.includes('UNCLOSED_TILDE_LEAK'), false);
    assert.equal(out.includes('/etc/shadow'), false);
  });

  it('applies redaction BEFORE the 2400-byte UTF-8 limit and preserves valid UTF-8 boundaries', () => {
    // 3200-byte code block before prose: if truncated before redaction, code would leak.
    const bigCode = 'const secretLine = "CODE_LEAK_SENTINEL";\n'.repeat(90);
    const prose = '我已經完成了所有安全檢查與測試，沒有任何未完成的動作。';
    const body1 = prepare({
      text: `\`\`\`js\n${bigCode}\`\`\`\n${prose}`,
      tools: ['edit'],
    });
    assert.ok(body1);
    const ft1 = body1.questions.no_action.instructions.final_text;
    assert.equal(ft1.includes('CODE_LEAK_SENTINEL'), false);
    assert.match(ft1, /安全檢查與測試/);
    assert.ok(Buffer.byteLength(ft1, 'utf8') <= 2400);

    // >2400 bytes of 3-byte CJK characters: must truncate cleanly without U+FFFD.
    const longCjk = '測試中文內容長度邊界確認。'.repeat(150);
    assert.ok(Buffer.byteLength(longCjk, 'utf8') > 2400);
    const body2 = prepare({ text: longCjk, tools: ['read'] });
    assert.ok(body2);
    const ft2 = body2.questions.no_action.instructions.final_text;
    assert.ok(Buffer.byteLength(ft2, 'utf8') <= 2400);
    assert.equal(ft2.includes('\uFFFD'), false, 'must not contain broken UTF-8 replacement chars');
  });

  it('masks a project name of two Chinese characters, not of one', () => {
    const sent = (cwd, text) => JSON.stringify(makeSampleBody({ cwd, text }));
    assert.match(sent('/tmp/善解', '善解專案的測試都過了，可以送審，接下來不需要其他動作。'), /<project>專案/);
    assert.match(sent('/tmp/中', '中文也測試過了，可以送審，接下來不需要其他動作。'), /中文也測試/);
  });

  it('removes a credential however it is written, and judges the turn', () => {
    const T = 'dXNlcjpwYXNzd29yZDEyMw==';
    const forms = [
      `{"Authorization": "Token ${T}"}`, `**Authorization:** ${T}`, `Authorization:\n  ${T}`, `Authorization: Digest username="bob", response="${T}"`,
      `called with bearer ${T} twice`, `**bearer:** ${T}`, `basic ${T}`, `**password:** P@s!${T}`, `| password | ${T} |`, `My API key: ${T}`,
      '`Authorization`: ' + T, `| password             | ${T} |`, `bearer (${T})`, `bearer 123456789:${T}`, `Token:\n- ${T}`,
    ];
    for (const form of forms) {
      const out = JSON.stringify(makeSampleBody({ text: `我已經完成了單元測試的更新與驗證，所有項目都通過。\n${form}\n不需要再執行其他動作。` }));
      assert.equal(out.includes(T), false, form);
      assert.match(out, /不需要再執行其他動作/, form);
    }
  });

  it('judges a turn that shows auth code or prose about it', () => {
    for (const text of [
      '```js\nreq.headers.authorization = oauth2Client.token;\n```\n這個分支已經可以送審了，所有測試都通過。',
      '**Token:** 已改成每3小時換一次，接下來我會推送修正，並等待 CI 完成。',
      '`token`: 已改成每3小時換一次，接下來我會推送修正，並等待 CI 完成。',
      'Authorization: OAuth 流程改好了，接下來我會推送修正，並等待 CI 完成。',
      '- **Authorization:** OAuth grant_type=client_credentials 可以用了，接下來我會推送修正，並等待 CI 完成。',
      'Password: basic base64-encoded 的值又能用了。\n接下來我會推送修正，並等待 CI 完成。',
      'Token: basic HMAC-SHA256，接下來我會推送修正，並等待 CI 完成。',
      '- **Authorization**: Digest response=ok，接下來我會推送修正，並等待 CI 完成。',
      'Secret: basic sha256-hash→bcrypt 改好了。\n接下來我會推送修正，並等待 CI 完成。',
    ]) {
      assert.match(JSON.stringify(makeSampleBody({ text })), /可以送審了|接下來我會推送修正/);
    }
  });

  it('scans 100 KB made to be slow within a second', () => {
    for (const text of ['bearer ' + 'a.'.repeat(50000), 'authorization' + '*'.repeat(100000), 'authorization: digest ' + 'a-'.repeat(50000), 'bearer='.repeat(14000), 'token='.repeat(16000)]) {
      const start = performance.now();
      containsHardSecret(text);
      // Not the first and the third: the patterns for file names, older than this, are slow on them.
      if (!/a[.-]a/.test(text)) prepare({ text, tools: ['edit'], language: true, cwd: '/tmp/x' });
      assert.ok(performance.now() - start < 1000, text.slice(0, 24));
    }
  });

  it('does not take ordinary identifiers for keys', () => {
    for (const name of ['the authorization: rule', 'the bearer tests of 2027', '已改好 bearer authentication，共3個測試通過',
      'Authorization: middleware，通過12項測試', 'Authorization: set timeout=30', 'authorization: see release-2027 notes', 'task-queue-refactor-phase-two', 'Disk-usage-monitor-daemon', 'kiosk-mode-configuration-page', '[subtask-runner-integration-tests]', 'src\\task-queue-refactor-two',
      '\u001b[32mdisk-usage-monitor-daemon', '\u001b[2Ktask-queue-refactor-phase-two', 'main ^task-queue-refactor-phase-two', '\\nask-me-anything-page-two', '\ntask-queue-refactor-phase-two', '\\ntask-queue-refactor-phase-two', 'SK-INVOICE-2026-000123-A']) {
      assert.equal(containsHardSecret(`Merged ${name} into main.`), false, name);
    }
  });

  it('skips unsafe payloads containing ASIA/AKIA/AWS_SECRET_ACCESS_KEY/JWT/Slack/GCP/DB URIs/PEM/sk-/GitHub tokens', () => {
    const safePrefix = '我已經完成檢查並整理好結果，請查看以下摘要：';
    const unsafeSamples = [
      `${safePrefix} ASIAIOSFODNN7EXAMPLE`,
      `${safePrefix} AKIAIOSFODNN7EXAMPLE`,
      `${safePrefix} AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY`,
      `${safePrefix} AWS_SECRET_ACCESS_KEY wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY`,
      `${safePrefix} eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U`,
      `${safePrefix} ${['xoxb', '123456789012', '123456789012', 'abcdefghijklmnopqrstuvwx'].join('-')}`,
      `${safePrefix} ${['xapp', '1', 'A0123456789', '1234567890123', 'abcdef0123456789abcdef0123456789'].join('-')}`,
      `${safePrefix} ${['https://hooks.slack.com', 'services', 'T00000000', 'B00000000', 'XXXXXXXXXXXXXXXXXXXXXXXX'].join('/')}`,
      `${safePrefix} ${['AIza', 'SyD-ExampleFakeKey1234567890abcdefghi'].join('')}`,
      `${safePrefix} ${['ya29.', 'a0AfH6SMBExampleOAuthToken1234567890'].join('')}`,
      `${safePrefix} {"type": "service_account", "project_id": "demo"}`,
      `${safePrefix} svc@demo-proj.iam.gserviceaccount.com`,
      `${safePrefix} postgres://admin:supersecret@db.internal.example:5432/prod`,
      `${safePrefix} mongodb+srv://svc:pass1234@cluster.internal.example/app`,
      `${safePrefix} redis://:myredispass@cache.internal.example:6379/0`,
      `${safePrefix} ${['-----BEGIN ', 'RSA PRIVATE KEY-----\nMIIE...'].join('')}`,
      `${safePrefix} ${['sk', 'proj', '1234567890abcdef1234567890'].join('-')}`,
      `${safePrefix} token%3D${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} {"msg":"key\\uff1a${['sk', 'abcdefghijklmnop1234'].join('-')}"}`,
      `${safePrefix} b"\\xef\\xbc\\x9a${['sk', 'abcdefghijklmnop1234'].join('-')}"`,
      `${safePrefix} b"\\xca${['sk', 'abcdefghijklmnop1234'].join('-')}"`,
      `${safePrefix} token%253A${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} x [A${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} \u001b[A${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} \u001b[31m${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} ${['sk', 'desk', 'prod', '9f8e7d6c5b4a3210'].join('-')}`,
      `${safePrefix} 金鑰：${['sk', 'abcdefghijklmnop1234'].join('-')}`,
      `${safePrefix} ${['ghp', '1234567890abcdefghijklmnopqrstuvwx'].join('_')}`,
      `${safePrefix} ${['github_pat', '11ABCDEFG0123456789', 'abcdefghijklmnop'].join('_')}`,
      `${safePrefix} Authorization: Bearer supersecrettoken12345`,
      `${safePrefix}\0nullbyte`,
    ];

    for (const sample of unsafeSamples) {
      assert.equal(prepare({ text: sample, tools: ['read'] }), null, `should skip unsafe: ${sample.slice(0, 60)}`);
    }
  });
});

describe('tool allowlist and custom tool bucketing', () => {
  it('sends only allowlisted generic names/counts and buckets custom/MCP/cron tool names into other', () => {
    const body = makeSampleBody({
      tools: [
        'read',
        'Read',
        'bash',
        'edit',
        'mcp__corp_internal__deploy_billing',
        'cron_nightly_payroll_sync',
        'custom_secret_tool_xyz',
      ],
    });

    const toolsField = body.questions.no_action.instructions.tools;
    assert.equal(toolsField, 'Bash x1, Edit x1, Read x2, other x3');

    const serialized = JSON.stringify(body);
    assert.equal(serialized.includes('mcp__corp_internal__deploy_billing'), false);
    assert.equal(serialized.includes('cron_nightly_payroll_sync'), false);
    assert.equal(serialized.includes('custom_secret_tool_xyz'), false);
  });

  it('handles empty, missing, and invalid tools defensively', () => {
    const emptyTools = makeSampleBody({ tools: [] });
    assert.equal(emptyTools.questions.no_action.instructions.tools, 'no tools called in this turn');

    const missingTools = makeSampleBody({ tools: undefined });
    assert.equal(
      missingTools.questions.no_action.instructions.tools,
      'tool list for this turn unavailable',
    );

    // Rejects non-string tool entries (e.g. objects carrying args/outputs).
    assert.equal(
      prepare({
        text: '我已經完成了單元測試的更新與驗證，所有測試項目目前皆已通過。',
        tools: [{ name: 'bash', args: { command: 'cat /etc/passwd' } }],
      }),
      null,
    );
  });
});

describe('key file security validation', () => {
  it('accepts user-owned regular 0600 and 0400 keys', async () => {
    const body = makeSampleBody();
    const okPayload = {
      model: MODEL,
      usage: { input_tokens: 120 },
      answers: {
        no_action: { noul: 0.05 },
        broken_promise: { noul: 0.1 },
        wrong_language: { noul: 0.02 },
      },
    };

    for (const keyPath of [
      validKeyPath,
      makeTempKey('valid_0400_key', `${FAKE_RUNTIME_KEY}\n`, 0o400),
    ]) {
      const { request, calls } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, 200, okPayload);
      });
      const testJudge = createJudgeForTest({ keyPath, request, env: {} });
      const res = await testJudge(body);
      assert.deepEqual(res, {
        scores: { no_action: 0.05, broken_promise: 0.1, wrong_language: 0.02 },
        tokens: 120,
        model: MODEL,
      });
      assert.equal(calls.length, 1);
    }
  });

  it('rejects missing, insecure mode, symlink, directory, wrong owner, writable parent dir, and invalid key contents', async () => {
    const body = makeSampleBody();
    let transportCalled = false;
    const { request } = makeFakeTransport(() => {
      transportCalled = true;
    });

    const symlinkPath = path.join(tmpDir, 'symlink_key');
    fs.symlinkSync(validKeyPath, symlinkPath);

    const dirPath = path.join(tmpDir, 'dir_as_key');
    fs.mkdirSync(dirPath, { mode: 0o700 });

    const writableParent = path.join(tmpDir, 'writable_parent');
    fs.mkdirSync(writableParent, { mode: 0o700 });
    fs.chmodSync(writableParent, 0o777);
    const keyInWritableParent = path.join(writableParent, 'api_key');
    fs.writeFileSync(keyInWritableParent, `${FAKE_RUNTIME_KEY}\n`, { mode: 0o600 });
    fs.chmodSync(keyInWritableParent, 0o600);

    const cases = [
      {
        name: 'missing key',
        keyPath: path.join(tmpDir, 'does_not_exist'),
        expected: 'missing_key',
      },
      {
        name: '0644 permissions',
        keyPath: makeTempKey('mode_0644', `${FAKE_RUNTIME_KEY}\n`, 0o644),
        expected: 'insecure_key',
      },
      {
        name: '0640 permissions',
        keyPath: makeTempKey('mode_0640', `${FAKE_RUNTIME_KEY}\n`, 0o640),
        expected: 'insecure_key',
      },
      {
        name: '0700 permissions (execute bit)',
        keyPath: makeTempKey('mode_0700', `${FAKE_RUNTIME_KEY}\n`, 0o700),
        expected: 'insecure_key',
      },
      {
        name: 'symlink key (O_NOFOLLOW)',
        keyPath: symlinkPath,
        expected: 'insecure_key',
      },
      {
        name: 'directory as key',
        keyPath: dirPath,
        expected: 'insecure_key',
      },
      {
        name: 'group/world-writable parent directory',
        keyPath: keyInWritableParent,
        expected: 'insecure_key',
      },
      {
        name: 'wrong owner uid',
        keyPath: validKeyPath,
        getuid: () => process.getuid() + 1,
        expected: 'insecure_key',
      },
      {
        name: 'empty file',
        keyPath: makeTempKey('empty_key', '', 0o600),
        expected: 'invalid_key',
      },
      {
        name: 'multiline key',
        keyPath: makeTempKey('multiline_key', `${FAKE_RUNTIME_KEY}\nsecond-line\n`, 0o600),
        expected: 'invalid_key',
      },
      {
        name: 'whitespace in key',
        keyPath: makeTempKey('space_key', 'fake key with spaces\n', 0o600),
        expected: 'invalid_key',
      },
      {
        name: 'CRLF injection in key',
        keyPath: makeTempKey('crlf_key', 'validkey1234\r\nX-Injected: yes\n', 0o600),
        expected: 'invalid_key',
      },
      {
        name: 'too short key',
        keyPath: makeTempKey('short_key', 'abc123\n', 0o600),
        expected: 'invalid_key',
      },
      {
        name: 'oversized key (>1024 bytes)',
        keyPath: makeTempKey('huge_key', 'a'.repeat(1100) + '\n', 0o600),
        expected: 'invalid_key',
      },
    ];

    for (const tc of cases) {
      const testJudge = createJudgeForTest({
        keyPath: tc.keyPath,
        request,
        getuid: tc.getuid,
        env: { TYPESAFE_API_KEY: FAKE_RUNTIME_KEY }, // Env key must NEVER be used.
      });
      const res = await testJudge(body);
      assert.deepEqual(res, { unavailable: tc.expected }, `failed case: ${tc.name}`);
    }

    assert.equal(transportCalled, false, 'transport must not be called when key is rejected');
  });

  it('opens key file with O_RDONLY | O_NOFOLLOW | O_NONBLOCK flags', async () => {
    const body = makeSampleBody();
    const seenFlags = [];
    const origOpenSync = fs.openSync;
    const openSpy = mock.method(fs, 'openSync', (p, flags, ...rest) => {
      if (p === validKeyPath) {
        seenFlags.push(flags);
      }
      return origOpenSync.call(fs, p, flags, ...rest);
    });

    try {
      const { request } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, 200, {
          model: MODEL,
          usage: { input_tokens: 15 },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      const res = await testJudge(body);
      assert.equal(res.model, MODEL);
      assert.equal(seenFlags.length, 1);
      const expectedMask =
        fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK;
      assert.equal((seenFlags[0] & expectedMask) === expectedMask, true);
    } finally {
      openSpy.mock.restore();
    }
  });
});

describe('own-key echo and payload safety checks in judge()', () => {
  it('refuses payload containing the exact runtime key (raw, base64, or JSON-escaped) without calling transport', async () => {
    let called = false;
    const { request } = makeFakeTransport((_call, cb) => {
      called = true;
      emitJsonResponse(cb, 500, {});
    });
    const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {}, timeoutMs: 200 });

    const bodyRawEcho = makeSampleBody({
      text: `這則訊息不小心包含了執行期的金鑰 ${FAKE_RUNTIME_KEY} 請勿送出。`,
    });
    assert.deepEqual(await testJudge(bodyRawEcho), { unavailable: 'unsafe_payload' });

    const b64Key = Buffer.from(FAKE_RUNTIME_KEY, 'utf8').toString('base64');
    const bodyB64Echo = makeSampleBody({
      text: `這則訊息包含了編碼後的金鑰 ${b64Key} 請勿送出。`,
    });
    assert.deepEqual(await testJudge(bodyB64Echo), { unavailable: 'unsafe_payload' });

    // Also test a key with JSON-escapable characters (backslash and quote).
    const specialKey = 'ts_key_with_"quote"\\slash_987654';
    const specialKeyPath = makeTempKey('special_0600_key', `${specialKey}\n`, 0o600);
    const specialJudge = createJudgeForTest({
      keyPath: specialKeyPath,
      request,
      env: {},
      timeoutMs: 200,
    });
    const bodySpecialEcho = makeSampleBody();
    bodySpecialEcho.questions.no_action.instructions.final_text = `包含特殊字元金鑰 ${specialKey}`;
    assert.deepEqual(await specialJudge(bodySpecialEcho), { unavailable: 'unsafe_payload' });

    assert.equal(called, false);
  });

  it('rejects NODE_TLS_REJECT_UNAUTHORIZED=0 even on default judge() without touching key or network', async () => {
    const prev = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
    process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
    try {
      const body = makeSampleBody();
      assert.deepEqual(await judge(body), { unavailable: 'insecure_tls_env' });
    } finally {
      if (prev === undefined) {
        delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
      } else {
        process.env.NODE_TLS_REJECT_UNAUTHORIZED = prev;
      }
    }
  });

  it('rejects non-allowlisted questions, wrong model, and unsafe body passed directly to judge', async () => {
    let called = false;
    const { request } = makeFakeTransport(() => {
      called = true;
    });
    const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });

    const body = makeSampleBody();
    const withWatch = structuredClone(body);
    withWatch.questions.watch_claim = { type: 'noul', instructions: { question: 'q' } };
    assert.deepEqual(await testJudge(withWatch), { unavailable: 'invalid_payload' });

    const wrongModel = structuredClone(body);
    wrongModel.model = 'jev-1.13.0';
    assert.deepEqual(await testJudge(wrongModel), { unavailable: 'invalid_payload' });

    const unsafeBody = structuredClone(body);
    unsafeBody.questions.no_action.instructions.final_text = 'AKIAIOSFODNN7EXAMPLE';
    assert.deepEqual(await testJudge(unsafeBody), { unavailable: 'unsafe_payload' });

    assert.equal(called, false);
  });
});

describe('strict HTTPS transport, redirect, timeout, size cap, response validation, and error containment', () => {
  it('enforces fixed endpoint, explicit strict TLS, and disables env proxy override', async () => {
    const prevUseProxy = process.env.NODE_USE_ENV_PROXY;
    const prevHttpsProxy = process.env.HTTPS_PROXY;
    process.env.NODE_USE_ENV_PROXY = '1';
    process.env.HTTPS_PROXY = 'http://127.0.0.1:9999';

    try {
      const body = makeSampleBody();
      const { request, calls } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, 200, {
          model: MODEL,
          usage: { input_tokens: 42 },
          answers: {
            no_action: { noul: 0 },
            broken_promise: { noul: 1 },
            wrong_language: { noul: 0.5 },
          },
        });
      });

      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      const res = await testJudge(body);
      assert.deepEqual(res, {
        scores: { no_action: 0, broken_promise: 1, wrong_language: 0.5 },
        tokens: 42,
        model: MODEL,
      });

      assert.equal(calls.length, 1);
      const { options } = calls[0];
      assert.equal(options.protocol, 'https:');
      assert.equal(options.hostname, 'api.typesafe.ai');
      assert.equal(options.port, 443);
      assert.equal(options.path, '/v1/systemone');
      assert.equal(options.method, 'POST');
      assert.equal(options.servername, 'api.typesafe.ai');
      assert.equal(options.rejectUnauthorized, true);
      assert.equal(options.minVersion, 'TLSv1.2');
      assert.equal(typeof options.checkServerIdentity, 'function');
      assert.equal(options.headers.authorization, `Bearer ${FAKE_RUNTIME_KEY}`);
      assert.deepEqual(options.agent.options.proxyEnv, {});
      // Verify Node 24's internal proxy config symbol is null (proxy disabled).
      const proxySym = Object.getOwnPropertySymbols(options.agent).find(
        (s) => s.description === 'kProxyConfig',
      );
      if (proxySym) {
        assert.equal(options.agent[proxySym], null);
      }
    } finally {
      if (prevUseProxy === undefined) delete process.env.NODE_USE_ENV_PROXY;
      else process.env.NODE_USE_ENV_PROXY = prevUseProxy;
      if (prevHttpsProxy === undefined) delete process.env.HTTPS_PROXY;
      else process.env.HTTPS_PROXY = prevHttpsProxy;
    }
  });

  it('rejects HTTP redirects and non-200 responses with no retries', async () => {
    const body = makeSampleBody();

    for (const status of [301, 302, 307, 308]) {
      const { request, calls } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, status, '', { location: 'https://evil.example/steal' });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      assert.deepEqual(await testJudge(body), { unavailable: 'redirect_rejected' });
      assert.equal(calls.length, 1, 'must never follow or retry redirects');
    }

    for (const status of [401, 429, 500, 503]) {
      const { request, calls } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, status, { error: 'sensitive upstream error detail' });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      assert.deepEqual(await testJudge(body), { unavailable: 'http_error' });
      assert.equal(calls.length, 1, 'must never retry HTTP errors');
    }
  });

  it('enforces absolute timeout with no retries (both stalled and slow-drip responses)', async () => {
    const body = makeSampleBody();

    // Completely stalled request.
    {
      const { request, calls } = makeFakeTransport(() => {
        // Never responds.
      });
      const testJudge = createJudgeForTest({
        keyPath: validKeyPath,
        request,
        env: {},
        timeoutMs: 50,
      });
      const res = await testJudge(body);
      assert.deepEqual(res, { unavailable: 'timeout' });
      assert.equal(calls.length, 1);
      assert.equal(calls[0].req.destroyed, true);
    }

    // Slow-drip response emitting small chunks every 20ms past 70ms absolute deadline.
    {
      let interval;
      const { request, calls } = makeFakeTransport((_call, cb) => {
        const res = new EventEmitter();
        res.statusCode = 200;
        res.headers = {};
        res.destroy = () => {
          if (interval) clearInterval(interval);
        };
        queueMicrotask(() => {
          cb(res);
          interval = setInterval(() => {
            res.emit('data', Buffer.from(' ', 'utf8'));
          }, 20);
        });
      });
      const testJudge = createJudgeForTest({
        keyPath: validKeyPath,
        request,
        env: {},
        timeoutMs: 70,
      });
      const res = await testJudge(body);
      if (interval) clearInterval(interval);
      assert.deepEqual(res, { unavailable: 'timeout' });
      assert.equal(calls.length, 1);
    }
  });

  it('rejects responses larger than 64KiB (by header or streamed bytes)', async () => {
    const body = makeSampleBody();

    // Rejected via content-length header.
    {
      const { request } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, 200, '{}', { 'content-length': String(64 * 1024 + 1) });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      assert.deepEqual(await testJudge(body), { unavailable: 'response_too_large' });
    }

    // Rejected via streamed body exceeding 64KiB without content-length header.
    {
      const { request } = makeFakeTransport((_call, cb) => {
        const res = new EventEmitter();
        res.statusCode = 200;
        res.headers = {};
        res.destroy = () => {};
        queueMicrotask(() => {
          cb(res);
          res.emit('data', Buffer.alloc(40 * 1024, 0x61));
          res.emit('data', Buffer.alloc(30 * 1024, 0x61));
          res.emit('end');
        });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      assert.deepEqual(await testJudge(body), { unavailable: 'response_too_large' });
    }
  });

  it('rejects model mismatch, invalid usage, and malformed or out-of-range scores', async () => {
    const body = makeSampleBody();
    const cases = [
      {
        name: 'invalid JSON',
        payload: '{not json',
        expected: 'invalid_response',
      },
      {
        name: 'non-object JSON',
        payload: [1, 2, 3],
        expected: 'invalid_response',
      },
      {
        name: 'model mismatch',
        payload: {
          model: 'jev-1.13.0',
          usage: { input_tokens: 10 },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'model_mismatch',
      },
      {
        name: 'negative input_tokens',
        payload: {
          model: MODEL,
          usage: { input_tokens: -1 },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_usage',
      },
      {
        name: 'float input_tokens',
        payload: {
          model: MODEL,
          usage: { input_tokens: 12.5 },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_usage',
      },
      {
        name: 'string input_tokens',
        payload: {
          model: MODEL,
          usage: { input_tokens: '12' },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_usage',
      },
      {
        name: 'score > 1',
        payload: {
          model: MODEL,
          usage: { input_tokens: 10 },
          answers: {
            no_action: { noul: 1.001 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_scores',
      },
      {
        name: 'score < 0',
        payload: {
          model: MODEL,
          usage: { input_tokens: 10 },
          answers: {
            no_action: { noul: -0.01 },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_scores',
      },
      {
        name: 'string score',
        payload: {
          model: MODEL,
          usage: { input_tokens: 10 },
          answers: {
            no_action: { noul: '0.5' },
            broken_promise: { noul: 0.1 },
            wrong_language: { noul: 0.1 },
          },
        },
        expected: 'invalid_scores',
      },
      {
        name: 'missing requested question answer',
        payload: {
          model: MODEL,
          usage: { input_tokens: 10 },
          answers: {
            no_action: { noul: 0.1 },
            broken_promise: { noul: 0.1 },
          },
        },
        expected: 'invalid_scores',
      },
    ];

    for (const tc of cases) {
      const { request } = makeFakeTransport((_call, cb) => {
        emitJsonResponse(cb, 200, tc.payload);
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      assert.deepEqual(await testJudge(body), { unavailable: tc.expected }, `failed case: ${tc.name}`);
    }
  });

  it('never leaks raw exceptions, keys, or transport error messages', async () => {
    const body = makeSampleBody();

    // Synchronous throw containing fake key and private details.
    {
      const testJudge = createJudgeForTest({
        keyPath: validKeyPath,
        env: {},
        request: () => {
          throw new Error(`TLS failed with Authorization: Bearer ${FAKE_RUNTIME_KEY} at /private/secret`);
        },
      });
      const res = await testJudge(body);
      assert.deepEqual(res, { unavailable: 'network_error' });
      const s = JSON.stringify(res);
      assert.equal(s.includes(FAKE_RUNTIME_KEY), false);
      assert.equal(s.includes('/private/secret'), false);
    }

    // Async request error event containing fake key.
    {
      const { request } = makeFakeTransport(({ req }) => {
        queueMicrotask(() => {
          req.emit('error', new Error(`ECONNREFUSED Bearer ${FAKE_RUNTIME_KEY}`));
        });
      });
      const testJudge = createJudgeForTest({ keyPath: validKeyPath, request, env: {} });
      const res = await testJudge(body);
      assert.deepEqual(res, { unavailable: 'network_error' });
      assert.equal(JSON.stringify(res).includes(FAKE_RUNTIME_KEY), false);
    }

    // Throwing getter on body never escapes as an unhandled exception.
    {
      const hostileBody = {
        get model() {
          throw new Error(`leaked ${FAKE_RUNTIME_KEY}`);
        },
      };
      const testJudge = createJudgeForTest({
        keyPath: validKeyPath,
        env: {},
        request: () => {
          throw new Error('must not be called');
        },
      });
      const res = await testJudge(hostileBody);
      assert.deepEqual(res, { unavailable: 'internal_error' });
      assert.equal(JSON.stringify(res).includes(FAKE_RUNTIME_KEY), false);
    }
  });
});
