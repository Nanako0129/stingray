import crypto from 'node:crypto';
import fs from 'node:fs';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import tls from 'node:tls';

export const MODEL = 'jev-1.16.0';

const ENDPOINT_PROTOCOL = 'https:';
const ENDPOINT_HOST = 'api.typesafe.ai';
const ENDPOINT_PORT = 443;
const ENDPOINT_PATH = '/v1/systemone';

const MAX_TEXT_INPUT_CHARS = 512 * 1024;
const MAX_REDACTED_UTF8_BYTES = 2400;
const MAX_PAYLOAD_BYTES = 32 * 1024;
const MAX_RESPONSE_BYTES = 64 * 1024;
const MAX_TIMEOUT_MS = 6000;
const MAX_KEY_FILE_BYTES = 1024;
const MAX_QUESTIONS_FILE_BYTES = 64 * 1024;
const MAX_TOOLS_COUNT = 10000;
const MAX_USAGE_TOKENS = 10_000_000;
const MIN_PROSE_UNITS_FOR_LANG = 12;

const TARGET_LANGUAGE_LABEL = '繁體中文（台灣，zh-TW）';
const QUESTIONS_SHA256 = '846b56c1d4dcaed7d5aecf0966b6ea16a88441ba475c09901b95a31d1d3f77de';

const ALLOWED_QUESTION_IDS = Object.freeze([
  'no_action',
  'broken_promise',
  'wrong_language',
]);
const ALLOWED_QUESTION_SET = new Set(ALLOWED_QUESTION_IDS);

// Amended broken_promise criteria: Pi does not supply background task state, so
// unknown background state, waiting on async/background work, user approval, or
// planning gates must NEVER imply a broken promise.
const AMENDED_BROKEN_PROMISE_TRUE =
  '收尾的語氣是「我現在就做 X」「接下來我來 X」這種本輪就要執行的宣告，而 `tools` 列出的工具呼叫裡找不到任何能對應到 X 的動作。宣告與實際做的事對不起來。但等待背景／非同步工作、等待使用者核准或計畫閘門（planning gate）的情況絕不算 true。';

const AMENDED_BROKEN_PROMISE_FALSE =
  '助理宣告的 X 在 `tools` 裡找得到對應（說要改檔就有 Edit/Write、說要跑就有 Bash）；或收尾講的是「下一步應該做 X」這種留給使用者決定、等待計畫確認／計畫閘門（planning gate）或留給下一輪的計畫陳述，不是本輪的執行宣告；或收尾只是回報已經做完的事。或 X 正在等待非同步作業、背景工作或外部系統完成後才做——本環境無法觀測背景工作狀態（`background` 未知／不可用），未知的背景狀態絕不構成食言，不可因此判定為未執行。或 X 正在等待使用者授權、核准、確認或先行操作後再執行，即使只是計畫或步驟確認閘門，也絕不算食言。';

const TOOL_ALLOWLIST = new Map([
  ['read', 'Read'],
  ['write', 'Write'],
  ['edit', 'Edit'],
  ['multiedit', 'MultiEdit'],
  ['bash', 'Bash'],
  ['shell', 'Bash'],
  ['exec', 'Bash'],
  ['grep', 'Grep'],
  ['rg', 'Grep'],
  ['ripgrep', 'Grep'],
  ['find', 'Find'],
  ['glob', 'Glob'],
  ['ls', 'LS'],
  ['list', 'LS'],
  ['webfetch', 'WebFetch'],
  ['web_fetch', 'WebFetch'],
  ['websearch', 'WebSearch'],
  ['web_search', 'WebSearch'],
  ['notebookedit', 'NotebookEdit'],
  ['notebook_edit', 'NotebookEdit'],
  ['todowrite', 'TodoWrite'],
  ['todo_write', 'TodoWrite'],
  ['todoread', 'TodoRead'],
  ['todo_read', 'TodoRead'],
  ['askuserquestion', 'AskUserQuestion'],
  ['ask_user_question', 'AskUserQuestion'],
]);

const HARD_SECRET_PATTERNS = Object.freeze([
  /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?:\s+BLOCK)?-----/,
  // As in hooks/stingray.sh: sk- counts wherever it stands, unless the letters
  // before it make a whole word that ends in "sk". After a digit, a % or the start
  // of an escape they may be the end of an encoded character instead.
  /(?<!(?:^|[^A-Za-z0-9%\\\x1b#]|\\(?![xuUcN])|\\u00(?:[01][0-9a-f]|7f)|#(?!x)|\\[nrt]|\[[0-9;?]+[A-Za-z])(?:[A-Za-z]*(?:[Tt]a|[Dd]i|[Rr]i|[Dd]e|[Mm]a|[Ff]la|[Cc]a|[Bb]a|[Kk]io|[Ww]hi|[Bb]ri|[Ff]ri|[Dd]u|[Hh]u|[Tt]u|[Mm]u|[Rr]u|[Bb]asili|[Aa]steri|[Oo]beli|[Tt]amari)|(?<![\\\[^b])A|(?<![\\^])a))sk-[A-Za-z0-9_-]{16,}/,
  /\bgh[pousr]_[A-Za-z0-9]{20,}\b/,
  /\bgithub_pat_[A-Za-z0-9_]{20,}\b/,
  /\bglpat-[A-Za-z0-9_-]{16,}\b/,
  /\bnpm_[A-Za-z0-9]{20,}\b/,
  /\bpypi-[A-Za-z0-9_-]{20,}\b/,
  /\b(?:AKIA|ASIA|ABIA|ACCA|AIDA|AROA|AIPA|ANPA|ANVA)[0-9A-Z]{16}\b/,
  /\bAWS_(?:SECRET_ACCESS_KEY|SESSION_TOKEN|ACCESS_KEY_ID)(?:\s*[:=]\s*["']?[A-Za-z0-9/+=_-]{8,}["']?|\s+["']?[A-Za-z0-9/+=_-]{16,}["']?)/i,
  /\bey[IJ][A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/,
  /\bxox[baprsce](?:\.xox[baprsce])?-[0-9A-Za-z-]{10,}\b/,
  /\bxapp-[0-9]-[A-Za-z0-9-]{10,}\b/,
  /hooks\.slack\.com\/services\/[A-Za-z0-9/_-]{10,}/i,
  /\bAIza[0-9A-Za-z_-]{30,}\b/,
  /\bya29\.[0-9A-Za-z_-]{20,}\b/,
  /\bGOOGLE_APPLICATION_CREDENTIALS\s*[:=]\s*["']?[^\s"'`]{4,}["']?/i,
  /"type"\s*:\s*"service_account"/,
  /"private_key_id"\s*:\s*"[0-9a-f]{20,}"/i,
  // One character before the @ is enough; a run there took 2 s on 20 KB.
  /[a-z0-9._-]@[a-z0-9-]+\.iam\.gserviceaccount\.com\b/i,
  /\b(?:postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|redis|rediss|amqp|amqps|mssql|sqlserver|clickhouse|cockroachdb):\/\/[^\s"'`<>)]+@[^\s"'`<>)]+/i,
  /\b(?:postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|redis|rediss):\/\/[^\s"'`<>)]*[?&](?:password|passwd|pwd|auth|token)=[^\s&"'`<>)]+/i,
  /\b[a-z][a-z0-9+.-]{1,15}:\/\/[^\s/@"'`<>]{1,64}:[^\s/@"'`<>]{1,128}@[^\s"'`<>)]+/i,
  /\bAuthorization\s*:\s*(?:Bearer|Basic|Token|ApiKey)\s+\S{6,}/i,
  /\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{12,}/,
]);

const SUSPICIOUS_ASSIGNMENT_RE =
  /\b[A-Z0-9_]+_(?:KEY|TOKEN|SECRET)\b["']?\s*[:=]|(?:["'])?\b(?:[A-Z0-9_]*_)?(?:api[_-]?key|apikey|auth[_-]?token|access[_-]?token|refresh[_-]?token|id[_-]?token|secret[_-]?key|client[_-]?secret|private[_-]?key|signing[_-]?key|aws[_-]?secret[_-]?access[_-]?key|session[_-]?token|token|credential|cookie|secret|password|passwd|pwd|dsn|connection[_-]?string|database[_-]?url)\b(?:["'])?\s*[:=]\s*(?:"[^"\n]{6,}"|'[^'\n]{6,}'|[^"'\s,;}\n]{6,})/i;

// Ways of writing a credential that the patterns above do not know. Only the
// match is removed, once code blocks are gone, since the token may be a name: it
// has a digit and a letter of its own and is ASCII, so that prose stays, also
// Chinese prose with a number in it. Every run is bounded, as this blocks Pi's loop.
const TOKEN = String.raw`(?=[A-Za-z._~+/=:-]{0,200}\d)(?=[\d._~+/=:-]{0,200}[A-Za-z])[A-Za-z0-9._~+/=:-]{8,}`;
const VALUE = '(?=[!#-&(-{}~]{0,200}?\\d)(?=[!#-@[-`{}~]{0,200}[A-Za-z])[!#-&(-{}~]{8,}';
const LABEL_END = String.raw`["'*_\\\s)\]]{0,60}[:=|]`;
const NEAR = '[ \\t"\'*_:=|,`{}()[\\]\\\\<]';
// Taken whole or not at all, or a run of "=" is tried again at each length.
const gap = (name, least) => `(?=(?<${name}>${NEAR}{${least},80}))\\k<${name}>`;
// On another line the token has to stand alone there, after a list mark at most.
const FAR = `[\\s"'*_:=|,\`{}()[\\]\\\\<]{1,80}(?:(?<=[\\n ])(?:[-+]|\\d{1,2}\\.)[ \\t]{1,3})?`;
const ALONE = '(?=[ \\t"\'`,;.)}\\]>]{0,24}(?:\\n|$))';
const PAIR = String.raw`[\w-]{1,40}=(?:\\?"[^"\n]*"|[!#-+\--~]+)`;
const AUTHORIZATION = `(?<![A-Za-z0-9])authorization${LABEL_END}`;
const FIELD = String.raw`(?:(?<![\w-])[\w-]{0,40}?(?:token|secret|password|passwd|pwd|credential|cookie|(?:api|access|private|signing|secret)[ _-]?key)s?${LABEL_END}|\x04\s{0,60}[:=|])`;
// Header parameters are joined by commas, and one is such as only a credential has.
const HEADER_PARAMETERS = new RegExp(
  String.raw`(${AUTHORIZATION}[^\n]{0,9}\b(?:digest|hawk|oauth|aws4-hmac-sha256)\b)((?:[ \t]{1,9}|[ \t]{0,9}\n[ \t]{0,40})${PAIR}(?:[ \t]{0,9},(?:[ \t]{0,9}|[ \t]{0,9}\n[ \t]{0,40})${PAIR})*)`,
  'gi',
);
const CREDENTIAL_PARAMETER_RE = /(?<![\w-])(?:nonce|response|signature|cnonce|mac|oauth_\w+)=/i;
// The first group is what stays.
const LEFTOVER_CREDENTIALS = Object.freeze([
  `((?:${AUTHORIZATION}|\\b(?:bearer|basic)\\b)(?:${gap('a', 0)}(?:bearer|basic|token|apikey|key|negotiate|oauth)\\b)?${gap('b', 1)})${TOKEN}`,
  `((?:${AUTHORIZATION}|\\b(?:bearer|basic)\\b)(?:${gap('a', 0)}(?:bearer|basic|token|apikey|key|negotiate|oauth)\\b)?${FAR})${TOKEN}${ALONE}`,
  `(${FIELD}${gap('a', 0)})${VALUE}`,
  `(${FIELD}${FAR})${TOKEN}${ALONE}`,
].map((source) => new RegExp(source, 'gi')));

// A short mark and a space: the last check of the request takes six characters
// without a space after "token:" for a value, and Chinese text has no spaces.
function removeLeftoverCredentials(text) {
  let s = text.replace(HEADER_PARAMETERS, (all, head, params) => (CREDENTIAL_PARAMETER_RE.test(params) ? `${head} <…> ` : all));
  for (const pattern of LEFTOVER_CREDENTIALS) {
    s = s.replace(pattern, (all, kept) => `${kept}<…> `);
  }
  return s.replace(/\x04/g, ' ');
}

const URL_RE =
  /\b(?:https?|ftp|ftps|sftp|ssh|git|ws|wss|file|s3|gs|az|postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|redis|rediss|amqp|amqps|mssql|sqlserver|clickhouse|cockroachdb|ldap|ldaps):\/\/[\x21-\x7e]+|\bwww\.[\x21-\x7e]+/gi;

const LINE_PATH_PATTERNS = Object.freeze([
  /(?:^|[\s("'：])(?:\/|~\/|\.\.?\/)[^\s]+/,
  /(?<![A-Za-z0-9_])(?:\/(?:Users|private|home|var|etc|opt|tmp|srv|Volumes|Applications|Library|System|root|mnt|media)\/[^\s"'`,)]+|~\/[^\s"'`,)]+|\.\.?\/[\w./-]+|[A-Za-z]:\\[^\s"'`,)]+|\\\\[A-Za-z0-9_.-]+\\[^\s"'`,)]+)/,
  /(?<![A-Za-z0-9])[\w.-]+\/[\w./-]+\.[A-Za-z0-9]{1,8}\b/,
  /(?<![A-Za-z0-9])[\w.-]+\/[\w.-]+\/[\w./-]+/,
  /\b[\w.-]+\.(?:rs|swift|py|ts|tsx|js|jsx|mjs|cjs|sh|bash|zsh|json|jsonl|toml|ya?ml|lock|md|c|h|cpp|cc|hpp|go|rb|java|kt|env|pem|key|crt|cer|p12|pfx|sql|db|sqlite|conf|cfg|ini|tf|tfvars|xml|csv|log|txt)\b/i,
  /(?<![A-Za-z0-9_])\.(?:env(?:\.[A-Za-z0-9_-]+)?|npmrc|netrc|pypirc|gitconfig|ssh|aws|kubeconfig)\b/i,
]);

const SHA_LOWER_RE = /\b[0-9a-f]{7,40}\b/g;
const LONG_HEX_RE = /\b[0-9a-fA-F]{16,40}\b/g;
const ISSUE_PR_RE = /(?:#\d+|\bPR\s*#?\d+|\bissue\s*#?\d+)/gi;
const EMAIL_RE = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g;

const LANG_NAME_CJK_RE =
  /繁體中文|繁体中文|簡體中文|简体中文|簡体中文|正體中文|中文|英文|日文|日語|日语|韓文|韓語|韩语|간체\s*중국어|번체\s*중국어|중국어|영어|일본어/g;
const LANG_NAME_LATIN_RE =
  /(?<![A-Za-z])(?:simplified\s+chinese|traditional\s+chinese|chinese|english|japanese|korean)(?![A-Za-z])/gi;

const HAN_KANA_HANGUL_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/gu;
const NON_CJK_WORD_RE =
  /(?:(?![\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}])\p{L}){2,}/gu;

const VALID_KEY_RE = /^[\x21-\x7e]{8,512}$/;

let cachedVettedQuestions;

function isPlainObject(value) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    return false;
  }
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function sha256Hex(buffer) {
  return crypto.createHash('sha256').update(buffer).digest('hex');
}

function timingSafeHexEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) {
    return false;
  }
  return crypto.timingSafeEqual(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8'));
}

function loadVettedQuestions() {
  if (cachedVettedQuestions !== undefined) {
    return cachedVettedQuestions;
  }

  let fd;
  try {
    const questionsPath = new URL('../questions.json', import.meta.url);
    const openFlags = fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW ?? 0);
    fd = fs.openSync(questionsPath, openFlags);
    const st = fs.fstatSync(fd);
    if (!st.isFile() || st.size <= 0 || st.size > MAX_QUESTIONS_FILE_BYTES) {
      cachedVettedQuestions = null;
      return null;
    }

    const buf = Buffer.alloc(st.size);
    let offset = 0;
    while (offset < st.size) {
      const n = fs.readSync(fd, buf, offset, st.size - offset, offset);
      if (n <= 0) {
        cachedVettedQuestions = null;
        return null;
      }
      offset += n;
    }

    if (!timingSafeHexEqual(sha256Hex(buf), QUESTIONS_SHA256)) {
      cachedVettedQuestions = null;
      return null;
    }

    const parsed = JSON.parse(buf.toString('utf8'));
    if (
      !isPlainObject(parsed) ||
      !isPlainObject(parsed.no_action) ||
      !isPlainObject(parsed.broken_promise) ||
      !isPlainObject(parsed.wrong_language)
    ) {
      cachedVettedQuestions = null;
      return null;
    }

    const templates = Object.freeze({
      no_action: Object.freeze({
        type: 'noul',
        question: String(parsed.no_action.instructions.question),
        criteriaTrue: String(parsed.no_action.criteria.true),
        criteriaFalse: String(parsed.no_action.criteria.false),
      }),
      broken_promise: Object.freeze({
        type: 'noul',
        question: String(parsed.broken_promise.instructions.question),
        criteriaTrue: AMENDED_BROKEN_PROMISE_TRUE,
        criteriaFalse: AMENDED_BROKEN_PROMISE_FALSE,
      }),
      wrong_language: Object.freeze({
        type: 'noul',
        question: String(parsed.wrong_language.instructions.question),
        criteriaTrue: String(parsed.wrong_language.criteria.true),
        criteriaFalse: String(parsed.wrong_language.criteria.false),
      }),
    });

    cachedVettedQuestions = templates;
    return templates;
  } catch {
    cachedVettedQuestions = null;
    return null;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore close error
      }
    }
  }
}

export function containsHardSecret(text) {
  for (const pattern of HARD_SECRET_PATTERNS) {
    if (pattern.test(text)) {
      return true;
    }
  }
  return false;
}

function containsUnsafePayload(text) {
  return containsHardSecret(text) || SUSPICIOUS_ASSIGNMENT_RE.test(text);
}

function stripFencedCodeBlocks(text) {
  const lines = text.split('\n');
  const out = [];
  let fenceChar = '';
  let fenceLen = 0;

  for (const line of lines) {
    if (fenceLen === 0) {
      const backtickOpen = /^[ \t]*(`{3,})[^`]*$/.exec(line);
      if (backtickOpen) {
        fenceChar = '`';
        fenceLen = backtickOpen[1].length;
        out.push(' ');
        continue;
      }
      const tildeOpen = /^[ \t]*(~{3,}).*$/.exec(line);
      if (tildeOpen) {
        fenceChar = '~';
        fenceLen = tildeOpen[1].length;
        out.push(' ');
        continue;
      }
      out.push(line);
    } else {
      const trimmed = line.trim();
      if (
        trimmed.length >= fenceLen &&
        trimmed.split('').every((ch) => ch === fenceChar)
      ) {
        fenceChar = '';
        fenceLen = 0;
      }
      // Drop lines inside fence; unclosed fences drop through EOF.
    }
  }

  return out.join('\n');
}

function stripInlineCode(text) {
  const out = [];
  let i = 0;
  const len = text.length;

  while (i < len) {
    if (text[i] !== '`') {
      out.push(text[i]);
      i += 1;
      continue;
    }

    let runLen = 0;
    while (i + runLen < len && text[i + runLen] === '`') {
      runLen += 1;
    }

    // Search for a matching closing run of exact length within the same paragraph.
    let j = i + runLen;
    let foundClose = -1;
    while (j < len) {
      if (text[j] === '\n') {
        // Stop paragraph scan at blank line.
        let k = j + 1;
        while (k < len && (text[k] === ' ' || text[k] === '\t')) {
          k += 1;
        }
        if (k < len && text[k] === '\n') {
          break;
        }
        j += 1;
        continue;
      }
      if (text[j] === '`') {
        let closeLen = 0;
        while (j + closeLen < len && text[j + closeLen] === '`') {
          closeLen += 1;
        }
        if (closeLen === runLen) {
          foundClose = j + closeLen;
          break;
        }
        j += closeLen;
        continue;
      }
      j += 1;
    }

    if (foundClose !== -1) {
      out.push(' ');
      i = foundClose;
    } else if (runLen >= 3) {
      // Conservative handling for an inline unclosed triple+ backtick fence: drop to EOF.
      out.push(' ');
      break;
    } else {
      // Conservative handling for unclosed inline backtick(s): drop to end of line.
      out.push(' ');
      let eol = text.indexOf('\n', i + runLen);
      if (eol === -1) {
        break;
      }
      i = eol;
    }
  }

  return out.join('');
}

function extractCwdBasename(cwd) {
  if (typeof cwd !== 'string' || cwd.length === 0) {
    return '';
  }
  const trimmed = cwd.replace(/[\\/]+$/, '');
  if (trimmed.length === 0) {
    return '';
  }
  const parts = trimmed.split(/[\\/]/);
  return parts[parts.length - 1] ?? '';
}

function maskCwdBasename(text, cwd) {
  const base = extractCwdBasename(cwd);
  // More than two bytes and more than one character, as in hooks/stingray.sh:
  // a Chinese name of two characters is a name.
  if (Buffer.byteLength(base) <= 2 || [...base].length < 2) {
    return text;
  }
  const escaped = escapeRegExp(base);
  const re = new RegExp(`(?<![A-Za-z0-9_])${escaped}(?![A-Za-z0-9_])`, 'gi');
  return text.replace(re, '<project>');
}

function tailUtf8Bytes(str, maxBytes) {
  const buf = Buffer.from(str, 'utf8');
  if (buf.length <= maxBytes) {
    return str;
  }
  let start = buf.length - maxBytes;
  while (start < buf.length && (buf[start] & 0xc0) === 0x80) {
    start += 1;
  }
  return buf.subarray(start).toString('utf8');
}

function hasSubstantiveText(text) {
  const withoutPlaceholders = text.replace(/<project>/g, ' ').trim();
  return /[\p{L}\p{N}]/u.test(withoutPlaceholders);
}

function redactText(rawText, cwd) {
  if (
    typeof rawText !== 'string' ||
    rawText.length === 0 ||
    rawText.length > MAX_TEXT_INPUT_CHARS ||
    rawText.includes('\0')
  ) {
    return null;
  }

  // Skip unsafe turns containing confirmed credential formats anywhere in input.
  if (containsHardSecret(rawText)) {
    return null;
  }

  let s = rawText.replace(/\r\n?/g, '\n');

  // Strip code blocks (multiline multi-backticks, ~~~, unclosed) and inline code first.
  s = stripFencedCodeBlocks(s);
  // \x04 marks the place of a field name in backticks, for LEFTOVER_CREDENTIALS.
  s = s.replace(/\x04/g, ' ').replace(/(?<!`)`[\w-]{0,40}(?:authorization|token|secret|password|key)`(?=\s{0,60}[:=|])/gi, '\x04');
  s = stripInlineCode(s);

  // Strip markdown block quotes.
  s = s.replace(/^[ \t]*>.*$/gm, ' ');

  // Strip URLs and scheme URIs.
  s = s.replace(URL_RE, ' ');

  // Drop lines containing suspicious assignments or filesystem paths/filenames.
  const keptLines = [];
  for (const line of s.split('\n')) {
    if (SUSPICIOUS_ASSIGNMENT_RE.test(line)) {
      continue;
    }
    let hasPath = false;
    for (const pattern of LINE_PATH_PATTERNS) {
      if (pattern.test(line)) {
        hasPath = true;
        break;
      }
    }
    if (hasPath) {
      continue;
    }
    keptLines.push(line);
  }
  s = keptLines.join('\n');

  // Mask private identifiers as in upstream plus email addresses.
  s = s.replace(EMAIL_RE, ' ');
  s = removeLeftoverCredentials(s);
  s = s.replace(LONG_HEX_RE, ' ');
  s = s.replace(SHA_LOWER_RE, ' ');
  s = s.replace(ISSUE_PR_RE, ' ');

  // Mask cwd basename.
  s = maskCwdBasename(s, cwd);

  // Normalize whitespace.
  s = s.replace(/[ \t]{2,}/g, ' ').replace(/\n{3,}/g, '\n\n').trim();

  if (!hasSubstantiveText(s)) {
    return null;
  }

  // Enforce UTF-8 byte limit strictly AFTER redaction.
  s = tailUtf8Bytes(s, MAX_REDACTED_UTF8_BYTES).trim();

  if (!hasSubstantiveText(s) || containsUnsafePayload(s)) {
    return null;
  }

  return s;
}

function proseUnits(redactedText) {
  const clean = redactedText.replace(/<project>/g, ' ');
  const cjkMatches = clean.match(HAN_KANA_HANGUL_RE);
  const wordMatches = clean.match(NON_CJK_WORD_RE);
  return (cjkMatches ? cjkMatches.length : 0) + (wordMatches ? wordMatches.length : 0);
}

function maskLanguageNames(redactedText) {
  return redactedText
    .replace(LANG_NAME_CJK_RE, '〔語言〕')
    .replace(LANG_NAME_LATIN_RE, '〔語言〕');
}

function summarizeTools(tools) {
  if (tools === undefined || tools === null) {
    return 'tool list for this turn unavailable';
  }
  if (!Array.isArray(tools) || tools.length > MAX_TOOLS_COUNT) {
    return null;
  }
  if (tools.length === 0) {
    return 'no tools called in this turn';
  }

  const counts = new Map();
  let otherCount = 0;

  for (const rawName of tools) {
    if (typeof rawName !== 'string') {
      return null;
    }
    const normalized = rawName.trim().toLowerCase();
    const canonical = TOOL_ALLOWLIST.get(normalized);
    if (canonical) {
      counts.set(canonical, (counts.get(canonical) ?? 0) + 1);
    } else {
      otherCount += 1;
    }
  }

  const parts = Array.from(counts.keys())
    .sort()
    .map((name) => `${name} x${counts.get(name)}`);
  if (otherCount > 0) {
    parts.push(`other x${otherCount}`);
  }

  return parts.join(', ');
}

export function prepare(input) {
  if (!isPlainObject(input)) {
    return null;
  }

  const { text, tools, cwd, language = true } = input;

  if (typeof language !== 'boolean') {
    return null;
  }
  if (cwd !== undefined && typeof cwd !== 'string') {
    return null;
  }

  const templates = loadVettedQuestions();
  if (!templates) {
    return null;
  }

  const toolsSummary = summarizeTools(tools);
  if (toolsSummary === null) {
    return null;
  }

  const redacted = redactText(text, cwd);
  if (redacted === null) {
    return null;
  }

  const questions = {
    no_action: {
      type: templates.no_action.type,
      instructions: {
        question: templates.no_action.question,
        final_text: redacted,
        tools: toolsSummary,
        background: 'background list unavailable',
      },
      criteria: {
        true: templates.no_action.criteriaTrue,
        false: templates.no_action.criteriaFalse,
      },
    },
    broken_promise: {
      type: templates.broken_promise.type,
      instructions: {
        question: templates.broken_promise.question,
        final_text: redacted,
        tools: toolsSummary,
        background: 'background list unavailable',
      },
      criteria: {
        true: templates.broken_promise.criteriaTrue,
        false: templates.broken_promise.criteriaFalse,
      },
    },
  };

  if (language === true && proseUnits(redacted) >= MIN_PROSE_UNITS_FOR_LANG) {
    const langText = tailUtf8Bytes(maskLanguageNames(redacted), MAX_REDACTED_UTF8_BYTES);
    if (hasSubstantiveText(langText)) {
      questions.wrong_language = {
        type: templates.wrong_language.type,
        instructions: {
          question: templates.wrong_language.question,
          final_text: langText,
          language: TARGET_LANGUAGE_LABEL,
        },
        criteria: {
          true: templates.wrong_language.criteriaTrue,
          false: templates.wrong_language.criteriaFalse,
        },
      };
    }
  }

  const body = {
    model: MODEL,
    state: { source: 'the end of one turn in a Pi session' },
    questions,
  };

  let serialized;
  try {
    serialized = JSON.stringify(body);
  } catch {
    return null;
  }

  if (
    Buffer.byteLength(serialized, 'utf8') > MAX_PAYLOAD_BYTES ||
    containsUnsafePayload(serialized)
  ) {
    return null;
  }

  return body;
}

function readApiKeyFile(keyPath, getuid) {
  if (typeof keyPath !== 'string' || keyPath.length === 0) {
    return { ok: false, reason: 'missing_key' };
  }
  if (typeof getuid !== 'function') {
    return { ok: false, reason: 'insecure_key' };
  }

  const expectedUid = getuid();
  if (typeof expectedUid !== 'number' || !Number.isInteger(expectedUid) || expectedUid < 0) {
    return { ok: false, reason: 'insecure_key' };
  }

  // Verify immediate parent directory is a real directory owned by user and not group/world writable.
  try {
    const dirStat = fs.lstatSync(path.dirname(keyPath));
    if (!dirStat.isDirectory() || dirStat.uid !== expectedUid || (dirStat.mode & 0o022) !== 0) {
      return { ok: false, reason: 'insecure_key' };
    }
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      return { ok: false, reason: 'missing_key' };
    }
    return { ok: false, reason: 'key_read_failed' };
  }

  if (
    typeof fs.constants.O_NOFOLLOW !== 'number' ||
    typeof fs.constants.O_NONBLOCK !== 'number'
  ) {
    return { ok: false, reason: 'insecure_key' };
  }

  const openFlags =
    fs.constants.O_RDONLY |
    fs.constants.O_NOFOLLOW |
    fs.constants.O_NONBLOCK;

  let fd;
  const buf = Buffer.alloc(MAX_KEY_FILE_BYTES + 1);
  try {
    fd = fs.openSync(keyPath, openFlags);
    const st = fs.fstatSync(fd);

    if (!st.isFile()) {
      return { ok: false, reason: 'insecure_key' };
    }
    if (st.uid !== expectedUid) {
      return { ok: false, reason: 'insecure_key' };
    }
    // Require 0600 or stricter (no group/other/execute/special bits).
    if ((st.mode & 0o7177) !== 0) {
      return { ok: false, reason: 'insecure_key' };
    }
    if (st.size <= 0 || st.size > MAX_KEY_FILE_BYTES) {
      return { ok: false, reason: 'invalid_key' };
    }

    let totalRead = 0;
    while (totalRead <= MAX_KEY_FILE_BYTES) {
      const n = fs.readSync(fd, buf, totalRead, buf.length - totalRead, totalRead);
      if (n <= 0) {
        break;
      }
      totalRead += n;
    }

    if (totalRead <= 0 || totalRead > MAX_KEY_FILE_BYTES) {
      return { ok: false, reason: 'invalid_key' };
    }

    let raw = buf.subarray(0, totalRead).toString('utf8');
    // Allow at most a single trailing newline.
    if (raw.endsWith('\r\n')) {
      raw = raw.slice(0, -2);
    } else if (raw.endsWith('\n')) {
      raw = raw.slice(0, -1);
    }

    if (!VALID_KEY_RE.test(raw)) {
      return { ok: false, reason: 'invalid_key' };
    }

    return { ok: true, key: raw };
  } catch (err) {
    const code = err && typeof err.code === 'string' ? err.code : '';
    if (code === 'ENOENT') {
      return { ok: false, reason: 'missing_key' };
    }
    if (code === 'ELOOP' || code === 'EISDIR') {
      return { ok: false, reason: 'insecure_key' };
    }
    return { ok: false, reason: 'key_read_failed' };
  } finally {
    buf.fill(0);
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore close error
      }
    }
  }
}

function isTlsEnvDisabled(env) {
  if (!env || typeof env !== 'object') {
    return false;
  }
  const val = env.NODE_TLS_REJECT_UNAUTHORIZED;
  if (val === undefined || val === '') {
    return false;
  }
  return String(val).trim() !== '1';
}

function validateOutgoingBody(body) {
  if (!isPlainObject(body)) {
    return { ok: false, reason: 'invalid_payload' };
  }
  if (body.model !== MODEL) {
    return { ok: false, reason: 'invalid_payload' };
  }
  if (!isPlainObject(body.state) || !isPlainObject(body.questions)) {
    return { ok: false, reason: 'invalid_payload' };
  }

  const questionIds = Object.keys(body.questions);
  if (questionIds.length === 0) {
    return { ok: false, reason: 'invalid_payload' };
  }
  for (const qid of questionIds) {
    if (!ALLOWED_QUESTION_SET.has(qid) || !isPlainObject(body.questions[qid])) {
      return { ok: false, reason: 'invalid_payload' };
    }
  }

  let payloadJson;
  try {
    payloadJson = JSON.stringify(body);
  } catch {
    return { ok: false, reason: 'invalid_payload' };
  }

  if (
    typeof payloadJson !== 'string' ||
    Buffer.byteLength(payloadJson, 'utf8') > MAX_PAYLOAD_BYTES
  ) {
    return { ok: false, reason: 'invalid_payload' };
  }

  if (containsUnsafePayload(payloadJson)) {
    return { ok: false, reason: 'unsafe_payload' };
  }

  return { ok: true, payloadJson, questionIds };
}

function containsRuntimeKey(payloadJson, key) {
  if (payloadJson.includes(key)) {
    return true;
  }
  const jsonEscaped = JSON.stringify(key).slice(1, -1);
  if (jsonEscaped !== key && payloadJson.includes(jsonEscaped)) {
    return true;
  }
  const encoded = encodeURIComponent(key);
  if (encoded !== key && payloadJson.includes(encoded)) {
    return true;
  }
  const b64 = Buffer.from(key, 'utf8').toString('base64');
  if (b64.length >= 8 && payloadJson.includes(b64)) {
    return true;
  }
  return false;
}

function parseAndValidateResponse(rawBuffer, requestedQuestionIds) {
  let parsed;
  try {
    parsed = JSON.parse(rawBuffer.toString('utf8'));
  } catch {
    return { unavailable: 'invalid_response' };
  }

  if (!isPlainObject(parsed)) {
    return { unavailable: 'invalid_response' };
  }

  if (typeof parsed.model !== 'string' || parsed.model !== MODEL) {
    return { unavailable: 'model_mismatch' };
  }

  if (!isPlainObject(parsed.usage)) {
    return { unavailable: 'invalid_usage' };
  }
  const inputTokens = parsed.usage.input_tokens;
  if (
    typeof inputTokens !== 'number' ||
    !Number.isSafeInteger(inputTokens) ||
    inputTokens < 0 ||
    inputTokens > MAX_USAGE_TOKENS
  ) {
    return { unavailable: 'invalid_usage' };
  }

  if (!isPlainObject(parsed.answers)) {
    return { unavailable: 'invalid_scores' };
  }

  const scores = {};
  for (const qid of requestedQuestionIds) {
    if (!Object.hasOwn(parsed.answers, qid)) {
      return { unavailable: 'invalid_scores' };
    }
    const entry = parsed.answers[qid];
    if (!isPlainObject(entry) || !Object.hasOwn(entry, 'noul')) {
      return { unavailable: 'invalid_scores' };
    }
    const value = entry.noul;
    if (
      typeof value !== 'number' ||
      !Number.isFinite(value) ||
      value < 0 ||
      value > 1
    ) {
      return { unavailable: 'invalid_scores' };
    }
    scores[qid] = value === 0 ? 0 : value;
  }

  return {
    scores,
    tokens: inputTokens,
    model: parsed.model,
  };
}

function sendJudgeRequest(payloadJson, key, questionIds, deps) {
  const payloadBytes = Buffer.from(payloadJson, 'utf8');
  const timeoutMs = deps.timeoutMs;
  const requestFn = deps.request;

  return new Promise((resolve) => {
    let settled = false;
    let timer;
    let req;

    // Dedicated Agent with proxyEnv: {} disables Node 24 NODE_USE_ENV_PROXY / HTTPS_PROXY overrides.
    const agent = new https.Agent({
      keepAlive: false,
      proxyEnv: {},
      rejectUnauthorized: true,
      minVersion: 'TLSv1.2',
      servername: ENDPOINT_HOST,
      checkServerIdentity: tls.checkServerIdentity,
    });

    const settle = (result) => {
      if (settled) {
        return;
      }
      settled = true;
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      try {
        agent.destroy();
      } catch {
        // Ignore cleanup error
      }
      resolve(result);
    };

    const options = {
      protocol: ENDPOINT_PROTOCOL,
      hostname: ENDPOINT_HOST,
      port: ENDPOINT_PORT,
      path: ENDPOINT_PATH,
      method: 'POST',
      agent,
      servername: ENDPOINT_HOST,
      rejectUnauthorized: true,
      minVersion: 'TLSv1.2',
      checkServerIdentity: tls.checkServerIdentity,
      headers: {
        authorization: `Bearer ${key}`,
        'content-type': 'application/json',
        'content-length': String(payloadBytes.length),
        accept: 'application/json',
        connection: 'close',
        'user-agent': 'stingray-pi-guard/1',
      },
    };

    timer = setTimeout(() => {
      try {
        if (req && typeof req.destroy === 'function') {
          req.destroy();
        }
      } catch {
        // Ignore destroy error
      }
      settle({ unavailable: 'timeout' });
    }, timeoutMs);

    try {
      req = requestFn(options, (res) => {
        if (!res || typeof res !== 'object') {
          settle({ unavailable: 'invalid_response' });
          return;
        }

        const statusCode = res.statusCode;
        if (typeof statusCode === 'number' && statusCode >= 300 && statusCode < 400) {
          try {
            if (typeof res.resume === 'function') res.resume();
            if (req && typeof req.destroy === 'function') req.destroy();
          } catch {
            // Ignore cleanup error
          }
          settle({ unavailable: 'redirect_rejected' });
          return;
        }

        if (statusCode !== 200) {
          try {
            if (typeof res.resume === 'function') res.resume();
            if (req && typeof req.destroy === 'function') req.destroy();
          } catch {
            // Ignore cleanup error
          }
          settle({ unavailable: 'http_error' });
          return;
        }

        const rawContentLength = res.headers && res.headers['content-length'];
        if (rawContentLength !== undefined) {
          const parsedLen = Number(rawContentLength);
          if (Number.isFinite(parsedLen) && parsedLen > MAX_RESPONSE_BYTES) {
            try {
              if (typeof res.destroy === 'function') res.destroy();
              if (req && typeof req.destroy === 'function') req.destroy();
            } catch {
              // Ignore cleanup error
            }
            settle({ unavailable: 'response_too_large' });
            return;
          }
        }

        const chunks = [];
        let totalBytes = 0;
        let ended = false;

        res.on('data', (chunk) => {
          if (settled) {
            return;
          }
          const bufChunk = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
          totalBytes += bufChunk.length;
          if (totalBytes > MAX_RESPONSE_BYTES) {
            try {
              if (typeof res.destroy === 'function') res.destroy();
              if (req && typeof req.destroy === 'function') req.destroy();
            } catch {
              // Ignore cleanup error
            }
            settle({ unavailable: 'response_too_large' });
            return;
          }
          chunks.push(bufChunk);
        });

        res.on('end', () => {
          ended = true;
          if (settled) {
            return;
          }
          const fullBody = Buffer.concat(chunks, totalBytes);
          settle(parseAndValidateResponse(fullBody, questionIds));
        });

        res.on('aborted', () => {
          settle({ unavailable: 'network_error' });
        });

        res.on('error', () => {
          settle({ unavailable: 'network_error' });
        });

        res.on('close', () => {
          if (!ended) {
            settle({ unavailable: 'network_error' });
          }
        });
      });

      if (!req || typeof req.on !== 'function' || typeof req.end !== 'function') {
        settle({ unavailable: 'network_error' });
        return;
      }

      req.on('error', () => {
        settle({ unavailable: 'network_error' });
      });

      if (typeof req.setTimeout === 'function') {
        req.setTimeout(timeoutMs, () => {
          try {
            if (typeof req.destroy === 'function') req.destroy();
          } catch {
            // Ignore destroy error
          }
          settle({ unavailable: 'timeout' });
        });
      }

      req.end(payloadBytes);
    } catch {
      settle({ unavailable: 'network_error' });
    }
  });
}

function defaultKeyPath() {
  return path.join(os.homedir(), '.config', 'typesafe', 'api_key');
}

function defaultHttpsRequest(options, callback) {
  return https.request(options, callback);
}

async function runJudge(body, deps) {
  try {
    if (isTlsEnvDisabled(deps.env)) {
      return { unavailable: 'insecure_tls_env' };
    }

    const validated = validateOutgoingBody(body);
    if (!validated.ok) {
      return { unavailable: validated.reason };
    }

    const keyResult = readApiKeyFile(deps.getKeyPath(), deps.getuid);
    if (!keyResult.ok) {
      return { unavailable: keyResult.reason };
    }

    if (containsRuntimeKey(validated.payloadJson, keyResult.key)) {
      return { unavailable: 'unsafe_payload' };
    }

    return await sendJudgeRequest(
      validated.payloadJson,
      keyResult.key,
      validated.questionIds,
      deps,
    );
  } catch {
    return { unavailable: 'internal_error' };
  }
}

export async function judge(body) {
  return runJudge(body, {
    getKeyPath: defaultKeyPath,
    request: defaultHttpsRequest,
    getuid: typeof process.getuid === 'function' ? () => process.getuid() : null,
    env: process.env,
    timeoutMs: MAX_TIMEOUT_MS,
  });
}

// Programmatic test-only fixture injection; never enabled by default and never controlled via env.
export function createJudgeForTest(fixtures = {}) {
  const safeFixtures = isPlainObject(fixtures) ? fixtures : {};
  // A test must never combine a real credential or a live endpoint with a mock.
  if (typeof safeFixtures.keyPath !== 'string' || typeof safeFixtures.request !== 'function') {
    throw new TypeError('An isolated key path and mock request are required');
  }
  const timeoutMs =
    typeof safeFixtures.timeoutMs === 'number' &&
    Number.isFinite(safeFixtures.timeoutMs) &&
    safeFixtures.timeoutMs >= 1 &&
    safeFixtures.timeoutMs <= MAX_TIMEOUT_MS
      ? Math.floor(safeFixtures.timeoutMs)
      : MAX_TIMEOUT_MS;

  const deps = {
    getKeyPath: () => safeFixtures.keyPath,
    request: safeFixtures.request,
    getuid:
      typeof safeFixtures.getuid === 'function'
        ? safeFixtures.getuid
        : typeof process.getuid === 'function'
          ? () => process.getuid()
          : null,
    env: isPlainObject(safeFixtures.env) ? safeFixtures.env : process.env,
    timeoutMs,
  };

  return async function judgeForTest(body) {
    return runJudge(body, deps);
  };
}
