#!/usr/bin/env node
import { openAccounts } from './accounts.mjs';
import { createHash, randomUUID } from 'node:crypto';
import { spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as wechat from './wechat.mjs';

const HOME = os.homedir();
const HERE = path.dirname(fileURLToPath(import.meta.url));
if (!process.env.PUBFLOW_RELAY) throw new Error('Set PUBFLOW_RELAY to your relay API URL');
const RELAY = process.env.PUBFLOW_RELAY.replace(/\/?$/, '/');
const LOCAL = ['127.0.0.1', 'localhost'].includes(new URL(RELAY).hostname);
const MODEL = {
  address: process.env.PUBFLOW_MODEL_ADDRESS || '',
  model: process.env.PUBFLOW_MODEL || '',
  keyFile: process.env.PUBFLOW_MODEL_KEY_FILE ?? '',
};
const REAL_EGO = !process.env.EGO_BROWSER;
const TEST = Boolean(process.env.PUBFLOW_TOKEN_FILE || process.env.PUBFLOW_EGO_SPACE) || (LOCAL && REAL_EGO);
if (TEST && !LOCAL) {
  console.error('a test worker (PUBFLOW_TOKEN_FILE / PUBFLOW_EGO_SPACE) takes jobs from a relay on this Mac only');
  process.exit(2);
}
if (TEST && (!process.env.PUBFLOW_TOKEN_FILE || !process.env.PUBFLOW_EGO_SPACE || process.env.PUBFLOW_EGO_SPACE === 'pubflow 发布')) {
  console.error('a test worker needs its own token (PUBFLOW_TOKEN_FILE) and its own ego task space (PUBFLOW_EGO_SPACE, not 「pubflow 发布」)');
  process.exit(2);
}
const tokenFile = process.env.PUBFLOW_TOKEN_FILE || path.join(HOME, '.config/pubflow/worker.token');
let token = (await fs.readFile(tokenFile, 'utf8')).trim();
const SPACE = process.env.PUBFLOW_EGO_SPACE || 'pubflow 发布';
const DRY = TEST || process.env.PUBFLOW_DRY_RUN === '1';
const NAME = process.env.PUBFLOW_WORKER_NAME || 'MacBook Pro';
const WORK = path.join(HOME, 'Library/Application Support/PubFlow/jobs');
const EGO = process.env.EGO_BROWSER || path.join(HOME, '.local/bin/ego-browser');
const PATH = `/opt/homebrew/bin:${HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`;

const log = (...a) => console.log(new Date().toISOString(), ...a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const RETRY_STATUS = new Set([429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]);
const BACKOFF = (process.env.PUBFLOW_RELAY_BACKOFF_S || '2,5,10,20').split(',').map((s) => Number(s) * 1000);
const retryable = (method, p) => method === 'GET' || p.startsWith('jobs/') || p.startsWith('captions/');

const authError = new Error('发布机令牌失效');
let unauthorized = false;
let retryAuthAt = 0;
let lastNotice = -Infinity;
const authDelay = Number(process.env.PUBFLOW_AUTH_RETRY_MS || 60000);
function rejectToken() {
  if (!unauthorized) log('发布机令牌失效，请在 Mac 上检查 worker.token');
  unauthorized = true;
  retryAuthAt = Date.now() + authDelay;
  if (!TEST && process.env.PUBFLOW_NO_NOTIFY !== '1' && Date.now() - lastNotice >= 3600000) {
    lastNotice = Date.now();
    void run('/usr/bin/osascript', ['-e', 'display notification "请检查发布机令牌 worker.token" with title "PubFlow 发布机令牌失效"']);
  }
  throw authError;
}

async function api(p, { method = 'GET', json, raw, timeout } = {}) {
  const tries = retryable(method, p) ? BACKOFF.length + 1 : 1;
  for (let i = 0; ; i++) {
    const checkingToken = unauthorized;
    if (checkingToken) {
      if (Date.now() < retryAuthAt) throw authError;
      // Reserve the next attempt before yielding to a heartbeat or the claim loop.
      retryAuthAt = Date.now() + authDelay;
      token = (await fs.readFile(tokenFile, 'utf8')).trim();
    }
    let res;
    try {
      res = await fetch(new URL(p, RELAY), {
        method,
        headers: { Authorization: `Bearer ${token}`, ...(json ? { 'Content-Type': 'application/json' } : {}) },
        body: json ? JSON.stringify(json) : undefined,
        signal: AbortSignal.timeout(timeout ?? (raw ? 300000 : 45000)),
      });
      if (res.status === 401) {
        await res.body?.cancel();
        rejectToken();
      }
      if (res.ok && checkingToken) {
        unauthorized = false;
        wakeIdle?.();
      }
      if (res.status === 204) return null;
      if (res.ok) return raw ? Buffer.from(await res.arrayBuffer()) : await res.json();
      const text = (await res.text()).slice(0, 120);
      if (!RETRY_STATUS.has(res.status) || i + 1 >= tries) throw Object.assign(new Error(`${method} ${p} -> ${res.status} ${text}`), { final: true });
      log('relay', method, p, res.status, `- retry ${i + 1}/${tries - 1}`);
    } catch (e) {
      if (e === authError || e.final || i + 1 >= tries) throw e;
      log('relay', method, p, e.cause?.code || e.name || e.message, `- retry ${i + 1}/${tries - 1}`);
    }
    await sleep(BACKOFF[i]);
  }
}

function run(cmd, args, { input, timeout = 600000, cwd, signal, killSignal = 'SIGTERM', onOut, onChild } = {}) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, { cwd, signal, killSignal, env: { ...process.env, PATH } });
    let out = '';
    let err = '';
    const timer = setTimeout(() => child.kill(killSignal), timeout);
    onChild?.(child);
    child.stdout.on('data', (d) => { out += d; onOut?.(out); });
    child.stderr.on('data', (d) => { err += d; onOut?.(err); });
    child.on('error', (e) => { err += String(e); });
    // A program that quits before reading its input must not take the worker down with it (EPIPE).
    child.stdin.on('error', (e) => { err += String(e); });
    child.on('close', (code) => { clearTimeout(timer); resolve({ code, out, err }); });
    child.stdin.end(input ?? '');
  });
}

function lastJson(text) {
  for (const line of text.trim().split('\n').reverse()) {
    try {
      const v = JSON.parse(line);
      if (v && typeof v === 'object') return v;
    } catch { /* not json */ }
  }
  return null;
}

// The app stages completed CloudKit attachments into this worker's own inbox with one rename.
const cloudBase = path.join(path.dirname(WORK), 'cloud-inbox');
const namespace = createHash('sha256').update(RELAY + '\n' + token).digest('hex');
const cloudRoot = path.join(cloudBase, namespace);
const canClaim = ['cover', 'account', 'bili', 'nativeSchedule', 'wxNativeSchedule'];
let cloudJob = null;
let bindingAt = 0;

async function refreshBinding() {
  if (Date.now() - bindingAt < 90000) return;
  const devices = await api('devices');
  const binding = { relay: RELAY, namespace, devices: devices.map(d => d.id).filter(id => id !== 'legacy') };
  const file = path.join(cloudBase, 'worker.json');
  const tmp = file + '.' + randomUUID();
  await fs.writeFile(tmp, JSON.stringify(binding), { mode: 0o600 });
  await fs.rename(tmp, file);
  bindingAt = Date.now();
}

async function localQueue(command, args) {
  const r = await run('/usr/bin/python3', ['-I', path.join(HERE, 'cloud-queue.py'), cloudRoot, command],
                      { input: JSON.stringify(args), timeout: 30000 });
  if (r.code !== 0) throw Error('本机交稿失败 ' + r.err.slice(-300));
  const [code, reply] = JSON.parse(r.out);
  if (code >= 400) throw Error('本机交稿 -> ' + code + ' ' + (reply?.error || ''));
  return reply;
}

// Both delivery routes must win the same durable reservation before opening any platform.
async function reserveRoute(id, dir, source) {
  const marker = path.join(dir, '.delivery-route');
  const tmp = path.join(dir, '.route-' + randomUUID());
  await fs.writeFile(tmp, source);
  try {
    try { await fs.link(tmp, marker); }
    catch (e) { if (e.code !== 'EEXIST') throw e; }
    return (await fs.readFile(marker, 'utf8')) === source;
  } finally { await fs.unlink(tmp); }
}

// ---------------- publishing ----------------

const logins = {};

// 'ok', 'cancelled' (the phone took the job back: do not publish it) or 'error'.
async function report(id, platform, state, message, url, submitted, phase) {
  try {
    const status = { platform, state, message, url, submitted, phase };
    if (id === cloudJob) await localQueue('status', { id, status });
    else await api(`jobs/${id}/status`, { method: 'POST', json: status });
    return 'ok';
  } catch (e) {
    if (e === authError) throw e;
    log('report failed', e.message);
    return / -> 409 /.test(e.message) ? 'cancelled' : 'error';
  }
}

// Every platform of the job ends as failed with one message the phone can show.
async function failAll(m, message) {
  for (const p of Object.keys(m.platforms || {})) await report(m.id, p, 'failed', message.slice(0, 160));
}

// A full disk is the usual reason a job cannot even start; say so in words.
const MIN_FREE = Number(process.env.PUBFLOW_MIN_FREE_MB || 1024) * 1048576;
function plain(e) {
  const msg = String(e?.message || e);
  if (e?.code === 'ENOSPC' || /ENOSPC|no space left/i.test(msg)) return 'Mac 硬盘满了，存不下文件。清理一下 Mac 再重发';
  return msg;
}

async function freeBytes(dir) {
  try {
    const s = await fs.statfs(dir);
    return s.bavail * s.bsize;
  } catch {
    return null;
  }
}

function titleText(m, platform) {
  if (platform === 'x') return (m.title || '').trim();
  const t = (m.title || m.collection || '').trim();
  return [...t].slice(0, platform === 'xhs' ? 20 : 30).join('');
}

async function egoScript(name, data) {
  let src = await fs.readFile(path.join(HERE, 'ego', name), 'utf8');
  if (src.includes('__FIND_TEXT__')) {
    const inc = await fs.readFile(path.join(HERE, 'ego', 'find-text.inc.mjs'), 'utf8');
    src = src.replace('__FIND_TEXT__', () => inc);
  }
  if (src.includes('__PLAIN_TOPICS__')) {
    const inc = await fs.readFile(path.join(HERE, 'ego', 'plain-topics.inc.mjs'), 'utf8');
    src = src.replace('__PLAIN_TOPICS__', () => inc);
  }
  if (src.includes('__FIT__')) {
    const inc = await fs.readFile(path.join(HERE, 'ego', 'fit.inc.mjs'), 'utf8');
    src = src.replace('__FIT__', () => inc);
  }
  if (src.includes('__NATIVE_SCHEDULE__')) {
    const inc = await fs.readFile(path.join(HERE, 'ego', 'native-schedule.inc.mjs'), 'utf8');
    src = src.replace('__NATIVE_SCHEDULE__', () => inc);
  }
  // A function replacement keeps "$" in captions literal.
  return src.replace('__DATA__', () => JSON.stringify(data));
}

async function accountSpace(row, action = 'ensure') {
  const input = await egoScript('account-space.mjs', { id: row.id, space: row.space, profileId: row.profileId, action });
  const r = await run(EGO, ['nodejs'], { input, timeout: 30000, killSignal: 'SIGKILL' });
  const result = lastJson(r.out) || lastJson(r.err);
  if (action === 'remove' && result?.removed === true) return;
  if (action === 'ensure' && result?.space === row.space && result.profileId && result.profileId !== 'Profile 1' &&
      (!row.profileId || row.profileId === result.profileId)) return result.profileId;
  throw Error(result?.error || '浏览器没能处理这个账号的资料');
}

// Fetch each shared image, video, cover or Live Photo component once.
function jobFiles(m) {
  const names = new Set(m.images || []);
  for (const p of Object.values(m.platforms || {})) {
    if (p?.mode === 'video') names.add(p.video || 'video.mp4');
    if (p?.mode === 'video' && p.cover) names.add(p.cover);
    if (p?.mode === 'live') for (const v of p.live || []) names.add(v);
  }
  return [...names];
}

// Live Photos go to 小红书 through Mika on the Xiaomi (mika.mjs), not ego lite: the web publisher refuses them.
async function publishLiveJob(m, platform, dir) {
  let mika;
  try {
    mika = await import('./mika.mjs');
  } catch (e) {
    log('mika.mjs missing', e.message);
    return { state: 'failed', viaPhone: true, message: '发布机缺 mika.mjs' };
  }
  // Progress keeps the relay from calling the job hung (Mika runs take minutes) and tells the phone where it is.
  let last = 0;
  let said = '';
  const progress = async (message) => {
    const now = Date.now();
    if (now - last < 30000 && (message === said || now - last < 5000)) return;
    last = now;
    said = message;
    await report(m.id, platform, 'running', message.slice(0, 160));
  };
  const res = await mika.publishLive({
    m, spec: m.platforms[platform], dir, dry: DRY || m.dry === true,
    title: titleText(m, platform), body: m.body || '', tags: (m.tags || []).filter(Boolean).slice(0, 10),
    home: HOME, progress, log,
  });
  return { ...res, viaPhone: true };
}

// 朋友圈 goes through WeChat for Mac when it is logged in on this Mac (the account the phone saw); else, as before, through
// WeChat on the Xiaomi (Mika) when that is set up.
async function publishMomentsJob(m, dir) {
  if (accounts.mo?.state === 'in') {
    let last = 0;
    let said = '';
    const progress = async (message) => {
      const now = Date.now();
      if (now - last < 30000 && (message === said || now - last < 5000)) return;
      last = now;
      said = message;
      await report(m.id, 'mo', 'running', message.slice(0, 160));
    };
    const text = (m.body || '').trim() || (m.title || '').trim();
    return wechat.publishMoments({ m, spec: m.platforms.mo, dir, dry: DRY || m.dry === true, text, progress, log });
  }
  let mika;
  try {
    mika = await import('./mika.mjs');
  } catch (e) {
    log('mika.mjs missing', e.message);
    return { state: 'failed', viaPhone: true, message: '发布机缺 mika.mjs' };
  }
  let last = 0;
  let said = '';
  const progress = async (message) => {
    const now = Date.now();
    if (now - last < 30000 && (message === said || now - last < 5000)) return;
    last = now;
    said = message;
    await report(m.id, 'mo', 'running', message.slice(0, 160));
  };
  const text = (m.body || '').trim() || (m.title || '').trim();
  const res = await mika.publishMoments({ m, spec: m.platforms.mo, dir, dry: DRY || m.dry === true, text, home: HOME, progress, log });
  return { ...res, viaPhone: true };
}

// An explicit ego diagnostic names the permission. Ownership alone only identifies a handoff.
function permissionReason(run) {
  const match = /A browser permission prompt for ([^\r\n]{1,80}) has appeared\./i.exec(run.err + '\n' + run.out);
  return match ? 'permission_prompt:' + match[1] : null;
}

async function browserControl(space = SPACE) {
  const source = await fs.readFile(path.join(HERE, 'ego/control.mjs'), 'utf8');
  const r = await run(EGO, ['nodejs'], { input: 'const publisherSpace = ' + JSON.stringify(space) + ';\n' + source, timeout: 6000 });
  const states = [...(r.out + '\n' + r.err).matchAll(/^ONEFLOW_CONTROL (\w+)$/gm)];
  return permissionReason(r) || states.at(-1)?.[1];
}

function browserMessage(reason) {
  if (reason.startsWith('permission_prompt:')) {
    const kind = reason.slice('permission_prompt:'.length);
    const label = { 'location access': '获取位置', 'camera access': '使用摄像头', 'microphone access': '使用麦克风', notifications: '发送通知' }[kind] || kind;
    return '请在' + NAME + ' 的 ego lite 中处理「' + label + '」权限框';
  }
  return NAME + ' 的浏览器正在被人操作，操作完会自动接回';
}

// Platforms whose web publisher takes one video file (the phone's music video, or a video from the library).
const VIDEO_PLATFORMS = new Set(['dy', 'xhs', 'sph', 'bili']);
// 视频号 (视频号助手) posts nothing but a video.
const VIDEO_ONLY = new Set(['sph']);
const SITE = { xhs: '小红书', dy: '抖音', sph: '视频号', bili: '哔哩哔哩', x: 'X', wx: '公众号' };
const SCRIPTS = { xhs: 'xhs-publish.mjs', dy: 'douyin-publish.mjs', sph: 'channels-publish.mjs', bili: 'bili-publish.mjs', x: 'x-publish.mjs', wx: 'wx-publish.mjs' };

async function verifySubmitted(m, platform, row, submitted, dir) {
  const input = await egoScript('verify-publication.mjs', {
    platform, mode: m.platforms[platform].mode, space: row.space, profileId: row.id === 'default' ? undefined : row.profileId,
    submitted, shot: path.join(dir, platform + '-verified.png'),
  });
  const checked = await run(EGO, ['nodejs'], { input, timeout: 240000 });
  const result = lastJson(checked.out) || lastJson(checked.err);
  if (result?.state === 'done' && result.url) return result;
  return result?.state === 'needs_user' ? result : { state: 'needs_user', message: '没核实到：无法读取作品后台，请先到平台确认' };
}

const CLEANS = new Set(['xhs']);
async function dropCancelled(platform, data, drafts) {
  try {
    const script = await egoScript(CLEANS.has(platform) ? SCRIPTS[platform] : 'cancel-run.mjs',
      CLEANS.has(platform) ? { ...data, cleanup: { before: drafts?.before ?? null, since: drafts?.since ?? Date.now() - 30 * 60 * 1000, title: drafts?.title || '' } } : data);
    const r = await run(EGO, ['nodejs'], { input: script, timeout: 3 * 60 * 1000 });
    const res = lastJson(r.out) || lastJson(r.err);
    log('  cleanup after taking back:', platform, res?.cleaned ? 'ok' : (r.err || r.out).trim().slice(-160).replace(/\s+/g, ' '));
    return res?.cleaned === true;
  } catch (e) {
    log('  cleanup after taking back failed:', platform, e.message);
    return false;
  }
}

async function publishOne(m, platform, dir) {
  const spec = m.platforms[platform] || {};
  let row = registry.get(platform, spec.account ?? 'default');
  // A production worker may put explicitly requested default-account rehearsals in its separate, same-profile space.
  const drySpace = !TEST && m.dry === true && row?.id === 'default' && process.env.PUBFLOW_DRY_EGO_SPACE;
  if (drySpace) row = { ...row, space: drySpace };
  if (!row) return { state: 'failed', message: '发布机上没有这个账号，没发' };
  const video = spec.mode === 'video';
  const article = spec.mode === 'article' && m.article;
  const count = spec.count || m.images.length;
  const data = {
    machine: NAME,
    nativeSchedule: m.nativeSchedule,
    mode: video ? 'video' : article ? 'article' : 'images',
    // 文章 (X, 公众号): the article with its photos as files on this Mac.
    article: article ? { ...m.article, cover: m.article.cover ? path.join(dir, m.article.cover) : null,
      blocks: m.article.blocks.map((b) => (b.photo ? { ...b, photo: path.join(dir, b.photo) } : b)) } : null,
    title: platform === 'bili' && video ? String(m.title || '').trim() : titleText(m, platform),
    body: m.body || '',
    tags: (m.tags || []).filter(Boolean).slice(0, 10),
    // 地点 (小红书 so far): where the photos were taken, as the phone named it.
    place: String(m.place || '').trim().slice(0, 60),
    home: HOME,
    images: video ? [] : article ? m.images.map((n) => path.join(dir, n)) : m.images.slice(0, count).map((n) => path.join(dir, n)),
    video: video ? path.join(dir, spec.video || 'video.mp4') : null,
    videoWait: 0,
    // The cover picked on the phone (video only); null keeps the platform's default, the first frame.
    cover: video && spec.cover ? path.join(dir, spec.cover) : null,
    music: !video && spec.music ? spec.music : null,
    dry: DRY || m.dry === true,
    visibility: spec.visibility || 'public',
    suggest: spec.suggest !== false,
    // Which of them fit, as the model says (ego/fit.inc.mjs reads the key from its file; it is never in the script).
    model: MODEL,
    shot: path.join(dir, `${platform}.png`),
    // Only a test worker names its space: the scripts stop a dry run at a handoff in a named space, while the real
    // worker takes its own space back (the phone said to answer the prompt and press 发布 again).
    ...(TEST || drySpace ? { space: row.space } : {}),
  };
  if (video && !VIDEO_PLATFORMS.has(platform)) return { state: 'failed', message: '这个平台还不能发视频' };
  if (!video && VIDEO_ONLY.has(platform)) return { state: 'failed', message: '视频号只发视频，这条稿是图' };
  if (!SCRIPTS[platform]) return { state: 'failed', message: `发布机不认识这个平台（${platform}）` };
  if (video && platform === 'sph' && !data.cover) {
    const first = path.join(dir, 'first-frame.jpg');
    const vf = "scale=trunc(iw*sar/2)*2:ih,setsar=1,scale=w='min(iw,1920)':h='min(ih,1920)':force_original_aspect_ratio=decrease,setsar=1";
    const r = await run('ffmpeg', ['-v', 'error', '-y', '-i', data.video, '-frames:v', '1', '-vf', vf, '-q:v', '2', first], { timeout: 120000 });
    const made = r.code === 0 && await fs.stat(first).then((s) => s.size > 0).catch(() => false);
    if (!made) {
      log('  first frame not taken:', (r.err || r.out).trim().slice(-200).replace(/\s+/g, ' '));
      return { state: 'failed', message: '取不出视频的第一帧当封面，没发' };
    }
    data.firstFrame = first;
  }
  if (video) {
    const bytes = await fs.stat(data.video).then((s) => s.size).catch(() => 0);
    data.videoWait = Math.min(40 * 60 * 1000, Math.max(10 * 60 * 1000, Math.ceil(bytes / 150000) * 1000));
    if (platform === 'xhs') {
      data.videoWait = Math.min(2 * 60 * 60 * 1000, Math.max(10 * 60 * 1000, Math.ceil(bytes / 100000) * 1000));
      data.videoStall = 10 * 60 * 1000;
    }
  }
  const result = await readAccount(row, undefined, undefined, (TEST || !!drySpace) && data.dry);
  const identity = result.account;
  setAccount(platform, identity, row.id);
  if (result.prompt) return { state: 'needs_user', handoff: true, attention: result.prompt, message: browserMessage(result.prompt) };
  if (identity.state === 'out') {
    const site = { xhs: '小红书', dy: '抖音', sph: '视频号', bili: '哔哩哔哩' }[platform];
    return { state: 'needs_user', message: site + '账号「' + (row.name || row.number || row.id) + '」没有登录' };
  }
  if (identity.state !== 'in') return { state: 'needs_user', identityChecked: true, message: '没查到本次发布账号：' + (identity.why || '没能读取账号资料') };
  if (row.id !== 'default') {
    data.accountSpace = row.space;
    data.profileId = row.profileId;
  }
  const script = await egoScript(SCRIPTS[platform], data);
  // While a big video goes up the run reports nothing; the relay gives a platform 25 minutes after its last word, so say it
  // is still running every 4 minutes.
  const beat = video && data.videoWait > 10 * 60 * 1000 ? setInterval(() => { report(m.id, platform, 'running').catch(() => {}); }, 4 * 60 * 1000) : null;
  log('  running', SCRIPTS[platform], data.mode, data.dry ? '(dry)' : '');
  const SUBMIT = 'ONEFLOW_SUBMIT ';
  let child = null, committed = false, cancelled = false, told = Promise.resolve(), cleaning = null, drafts = null;
  let latest = null, videoIn = false;
  const onOut = (out) => {
    const pg = `\n${out}`.lastIndexOf('\nONEFLOW_PROGRESS ');
    if (pg >= 0 && !committed) {
      const v = lastJson(`\n${out}`.slice(pg + 18).split('\n')[0])?.video;
      if (Number.isFinite(v)) latest = v;
      if (lastJson(`\n${out}`.slice(pg + 18).split('\n')[0])?.done) videoIn = true;
    }
    // What a stop needs to clean up after the run (the xhs script says it as it goes).
    const d = `\n${out}`.lastIndexOf('\nONEFLOW_DRAFTS ');
    if (d >= 0) { const note = lastJson(`\n${out}`.slice(d + 16).split('\n')[0]); if (note) drafts = note; }
    if (committed || !(`\n${out}`).includes(`\n${SUBMIT}`)) return;
    committed = true;
    if (!data.dry) told = report(m.id, platform, 'running', '已点发布，等平台回应', undefined, undefined, 'submitted');
  };
  const watch = setInterval(async () => {
    if (committed || cancelled || !child) return;
    try {
      const st = cloudJob === m.id
        ? JSON.parse(await fs.readFile(path.join(cloudRoot, 'jobs', m.id, 'status.json'), 'utf8'))
        : await api(`jobs/${m.id}`);
      if (st?.cancelRequested && !committed && !cancelled) {
        cancelled = true;
        log('  taken back on the phone: stopping', platform);
        cleaning = dropCancelled(platform, data, drafts).finally(() => child.kill('SIGTERM'));
      }
    } catch { /* asked again in 2 seconds */ }
  }, 2000);
  const r = await run(EGO, ['nodejs'], { input: script, timeout: 5 * 60 * 1000 + Math.max(10 * 60 * 1000, data.videoWait), onOut, onChild: (c) => { child = c; } })
    .finally(() => { clearInterval(watch); if (beat) clearInterval(beat); });
  for (const l of `${r.out || ''}\n${r.err || ''}`.split('\n')) if (l.startsWith('ONEFLOW_LOG ')) log('  ' + platform, l.slice(12).slice(0, 400));
  await told;
  if (cancelled && !(`\n${r.out}\n${r.err}`).includes(`\n${SUBMIT}`)) {
    const cleaned = await cleaning;
    return { state: 'failed', message: cleaned ? '已撤回' : '已撤回，平台上可能留有草稿，请到草稿箱看看', cancelled: true };
  }
  const res = lastJson(r.out) || lastJson(r.err);
  if (!data.dry) {
    // A missing toast, a browser error, or a timeout after the click can still mean a post went out.
    // Read the actual form text and click time from before the first submission, never from the start of the upload.
    const prefix = 'ONEFLOW_SUBMIT ';
    const marker = (r.out + '\n' + r.err).split('\n').find(line => line.startsWith(prefix));
    if (marker) {
      const submitted = lastJson(marker.slice(prefix.length));
      if (m.nativeSchedule) return { state: 'awaiting_schedule',
        submitted: { ...submitted, accountNumber: identity.number, accountName: identity.name } };
      await report(m.id, platform, 'running', '正在作品后台核实', undefined, undefined, 'verifying');
      const pending = await verifySubmitted(m, platform, row, submitted, dir);
      if (res?.state === 'needs_user') pending.message += '。' + res.message;
      else if (pending.state === 'done' && res?.state === 'submitted' && typeof res.message === 'string' && res.message.startsWith('已发布'))
        pending.message = res.message.replace(/^已发布(（[^）]*）)?/, (said) => said + '，' + pending.message);
      if (submitted?.topicNote && !pending.message?.includes(submitted.topicNote))
        pending.message = (pending.message || '') + submitted.topicNote;
      return pending;
    }
    if (res?.state === 'done' || res?.state === 'submitted')
      return { state: 'needs_user', message: '没核实到：缺少本次提交记录，请先到平台确认' };
  }
  if (data.dry && m.nativeSchedule && res?.state === 'done')
    return { ...res, message: '试运行，已填平台定时 · ' + new Date(m.nativeSchedule).toLocaleString('zh-CN') + '，停在发布按钮前。' + res.message };
  if (res?.state && !res.handoff) return res;
  const thrown = `${r.err}\n${r.out}`.split('\n').find((l) => /^\w*Error\b|^\s*(page|task)\.\w+ /.test(l));
  log('  ego gave no result: exit', r.code, thrown ? `«${thrown.trim().slice(0, 400)}»` : '', (r.err || r.out).trim().slice(-300).replace(/\s+/g, ' '));
  const reason = permissionReason(r) || res?.attention || await browserControl(row.space);
  if (reason === 'browser_in_use' || reason?.startsWith('permission_prompt:')) {
    return { state: 'needs_user', handoff: true, attention: reason, message: browserMessage(reason) };
  }
  if (res?.state) return res;
  // A run that already started may have reached the platform. Never replay it just because control returned.
  if (reason === 'reclaimed') return { state: 'needs_user', message: '浏览器控制已恢复，请先到平台确认这条稿的发布结果' };
  const why = (r.err || r.out).trim().split('\n').filter(Boolean).pop() || 'ego-browser 没有返回结果';
  if (/ego's nodejs process exited|ego-browser 没有返回结果/.test(why) && !committed) {
    const where = video && !videoIn ? `${SITE[platform] || ''}收视频${latest != null ? `到 ${latest}% ` : ''}时` : video ? '视频已传完、在填标题正文时' : '填写到一半时';
    return { state: 'failed', message: `${where}，Mac 上的浏览器中途断了，没发出去。可以直接重发；连着断就到 Mac 上看看 ego lite` };
  }
  return { state: 'failed', message: why.slice(0, 160) };
}

const FETCH_LANES = Math.max(1, Number(process.env.PUBFLOW_FETCH_LANES) || 4);
const FETCH_PIECE = Math.max(65536, Number(process.env.PUBFLOW_FETCH_PIECE) || 8 * 1048576);
async function fetchVideo(m, name, dest) {
  const platform = Object.keys(m.platforms || {})[0];
  const url = new URL(`jobs/${m.id}/files/${name}`, RELAY);
  const what = `jobs/${m.id}/files/${name}`;
  let got = 0, total = 0, told = Date.now();
  const progress = (n) => {
    got += n;
    if (platform && Date.now() - told > 60000) {
      told = Date.now();
      report(m.id, platform, 'queued', total ? `正在取视频 ${Math.floor(got / total * 100)}%` : '正在取视频').catch(() => {});
      if (doing?.step === 'fetch' && total) { doing = { ...doing, percent: Math.floor(got / total * 100) }; void heartbeat(); }
    }
  };
  // One request; `ok` gets the response and decides what to read. Idle for 3 minutes, or a retryable status, tries again.
  async function request(range, ok) {
    for (let i = 0; ; i++) {
      const ctl = new AbortController();
      let idle;
      const arm = () => { clearTimeout(idle); idle = setTimeout(() => ctl.abort(), 180000); };
      try {
        arm();
        const headers = { Authorization: `Bearer ${token}` };
        if (range) headers.Range = range;
        const res = await fetch(url, { headers, signal: ctl.signal });
        if (res.status === 401) { await res.body?.cancel(); rejectToken(); }
        if (!res.ok) {
          await res.body?.cancel();
          throw Object.assign(new Error(`GET ${what} -> ${res.status}`), { final: !RETRY_STATUS.has(res.status) });
        }
        const out = await ok(res, arm, ctl.signal);
        clearTimeout(idle);
        return out;
      } catch (e) {
        clearTimeout(idle);
        if (e === authError || e.final || i >= BACKOFF.length) throw e;
        log('relay', 'GET', what, e.cause?.code || e.name || e.message, `- retry ${i + 1}/${BACKOFF.length}`);
        await sleep(BACKOFF[i]);
      }
    }
  }
  // Writes a response body at `pos` in the open file, and returns how many bytes it held.
  async function drain(res, arm, fh, pos) {
    let n = 0;
    for await (const chunk of res.body) {
      arm();
      await fh.write(chunk, 0, chunk.length, pos + n);
      n += chunk.length;
      progress(chunk.length);
    }
    return n;
  }
  const fh = await fs.open(dest, 'w');
  try {
    // First request: the first piece. 206 means ranges work; 200 is the whole file from a relay that does not know them.
    const first = await request(`bytes=0-${FETCH_PIECE - 1}`, async (res, arm) => {
      if (res.status === 206) {
        const cr = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(res.headers.get('content-range') || '');
        if (!cr || Number(cr[1]) !== 0) throw Object.assign(new Error(`GET ${what}: Content-Range ${res.headers.get('content-range')}`), { final: true });
        total = Number(cr[3]);
        const want = Number(cr[2]) + 1;
        const n = await drain(res, arm, fh, 0);
        if (n !== want) { got -= n; throw new Error(`视频只收到 ${n} / ${want} 字节`); }
        return { ranged: true };
      }
      total = Number(res.headers.get('content-length')) || 0;
      const n = await drain(res, arm, fh, 0);
      if (total && n !== total) { got -= n; throw new Error(`视频只收到 ${n} / ${total} 字节`); }
      return { ranged: false };
    });
    if (!first.ranged) return;
    const pieces = [];
    for (let at = FETCH_PIECE; at < total; at += FETCH_PIECE) pieces.push([at, Math.min(at + FETCH_PIECE, total) - 1]);
    if (pieces.length) log('relay', 'GET', what, `${(total / 1048576).toFixed(0)} MB in ${pieces.length + 1} pieces over ${Math.min(FETCH_LANES, pieces.length)} connections`);
    let next = 0, failed = null;
    const lane = async () => {
      while (!failed && next < pieces.length) {
        const [a, b] = pieces[next++];
        await request(`bytes=${a}-${b}`, async (res, arm) => {
          if (res.status !== 206) throw Object.assign(new Error(`GET ${what} bytes=${a}-${b} -> ${res.status}，不是按范围回的`), { final: true });
          const n = await drain(res, arm, fh, a);
          if (n !== b - a + 1) { got -= n; throw new Error(`视频这一段只收到 ${n} / ${b - a + 1} 字节`); }
        });
      }
    };
    await Promise.all(Array.from({ length: Math.min(FETCH_LANES, pieces.length) }, () => lane().catch((e) => { failed = failed || e; })));
    if (failed) throw failed;
    const size = (await fh.stat()).size;
    if (size !== total) throw new Error(`视频只收到 ${size} / ${total} 字节`);
  } finally {
    await fh.close();
  }
}

async function handleJob(m) {
  log('job', m.id, Object.entries(m.platforms).map(([k, v]) => `${k}:${v?.mode || 'images'}:${v?.account ?? 'default'}`), m.dry ? '(dry)' : '');
  const dir = path.join(WORK, m.id);
  if (m.verifySubmission) {
    // This job was already submitted to the platform. Never reopen its composer, even after a restart.
    for (const [platform, spec] of Object.entries(m.platforms)) {
      if (await report(m.id, platform, 'running', '定时已到，正在作品后台核实') !== 'ok') continue;
      let res;
      try {
        const limit = { xhs: 1000, dy: 1000, sph: 1000, mo: 1500, bili: 2000 }[platform];
        if (limit && Array.from(m.body || '').length > limit) throw Error('正文超过 ' + limit + ' 字，没发');
        await fs.mkdir(dir, { recursive: true });
        const row = registry.get(platform, spec.account ?? 'default');
        if (!row) throw Error('账号已移除');
        const original = m.verifySubmission;
        if (original.accountNumber || original.accountName) {
          const current = (await readAccount(row)).account;
          const field = original.accountNumber ? 'number' : 'name';
          if (current.state !== 'in' || current[field] !== (original.accountNumber || original.accountName))
            throw Error('当前登录账号与提交定时时的账号不一致');
        }
        const at = Math.max(m.verifySubmission.at, Math.floor(Date.parse(m.schedule) / 60000) * 60000 - 1);
        res = await verifySubmitted(m, platform, row, { ...m.verifySubmission, at }, dir);
      } catch (e) { res = { state: 'needs_user', message: '没核实到：' + plain(e) }; }
      await report(m.id, platform, res.state, res.message, res.url);
    }
    return;
  }
  const dryRun = DRY || m.dry === true;
  doing = { job: m.id, step: 'fetch', dry: dryRun };
  void heartbeat();
  // Anything that goes wrong before publishing is reported, never left as a job the phone waits on forever.
  try {
    const free = await freeBytes(HOME);
    if (free !== null && free < MIN_FREE) {
      const e = new Error(`Mac 硬盘只剩 ${Math.round(free / 1048576)} MB，发不了。清理一下 Mac 再重发`);
      e.plain = true;
      throw e;
    }
    await fs.mkdir(dir, { recursive: true });
    if (!await reserveRoute(m.id, dir, cloudJob === m.id ? 'icloud' : 'server')) {
      await failAll(m, '同一条稿已由另一条线路接手');
      return;
    }
    for (const name of jobFiles(m)) {
      if (cloudJob === m.id) {
        const src = path.join(cloudRoot, 'jobs', m.id, 'files', name);
        const dest = path.join(dir, name);
        try { await fs.link(src, dest); }
        catch (e) {
          if (e.code !== 'EXDEV') throw e;
          await fs.copyFile(src, dest, fs.constants.COPYFILE_EXCL);
        }
        continue;
      }
      if (/\.mp4$/i.test(name)) { await fetchVideo(m, name, path.join(dir, name)); continue; }
      const buf = await api(`jobs/${m.id}/files/${name}`, { raw: true });
      await fs.writeFile(path.join(dir, name), buf);
    }
  } catch (e) {
    if (e === authError) throw e;
    const msg = e.plain ? e.message : `准备文件失败：${plain(e)}`;
    log('job setup failed', m.id, msg);
    await failAll(m, msg);
    return;
  }
  // Keep the Mac awake while publishing; carry on without it if caffeinate is missing.
  const awake = spawn('/usr/bin/caffeinate', ['-i', '-t', '3600']);
  awake.on('error', () => {});
  try {
    for (const platform of ['xhs', 'dy', 'sph', 'bili', 'x', 'wx', 'mo']) {
      if (!m.platforms[platform]) continue;
      const route = platform === 'bili' ? (m.platforms.bili.mode === 'video' ? '正在准备 B 站视频投稿' : '正在准备 B 站图文动态') : undefined;
      const start = await report(m.id, platform, 'running', route);
      if (start === 'cancelled') {
        log(' ', platform, 'taken back on the phone, or given up by the relay; not publishing');
        continue;
      }
      if (start !== 'ok') {
        log(' ', platform, 'the relay did not confirm the start; not publishing this job');
        break;
      }
      doing = { job: m.id, step: 'run', dry: dryRun, platform };
      void heartbeat();
      let res;
      try {
        if ((m.platforms[platform].account ?? 'default') !== 'default' && (platform === 'mo' || m.platforms[platform].mode === 'live'))
          throw Error('手机 App 发布不能指定浏览器账号');
        res = platform === 'mo' ? await publishMomentsJob(m, dir)
          : m.platforms[platform]?.mode === 'live' ? await publishLiveJob(m, platform, dir) : await publishOne(m, platform, dir);
      } catch (e) {
        res = { state: 'failed', message: String(e.message || e).slice(0, 160) };
      }
      const state = ['done', 'needs_user', 'awaiting_schedule'].includes(res.state) ? res.state : 'failed';
      // logins are ego lite's web logins: what happens on the Xiaomi says nothing about them.
      const accountId = m.platforms[platform].account ?? 'default';
      if (!res.viaPhone) attention = res.attention ?? null;
      if (!res.viaPhone && !res.handoff && !res.identityChecked && state === 'needs_user' && /登录/.test(res.message || '')) {
        setAccount(platform, { state: 'out', checked: Date.now() / 1000 }, accountId);
      }
      if (!res.viaPhone && state === 'done' && currentAccount(platform, accountId)?.state !== 'in') {
        setAccount(platform, { state: 'in', name: '已登录（没读到昵称）', checked: Date.now() / 1000 }, accountId);
      }
      log(' ', platform, accountId, state, res.message || '');
      await report(m.id, platform, state, res.message, res.url, res.submitted);
    }
  } finally {
    awake.kill();
  }
}

// ---------------- captions ----------------

async function handleCaption(c) {
  log('caption', c.id, 'declined');
  await api(`captions/${c.id}`, { method: 'POST', json: { state: 'failed', error: '这台 Mac 不再代写文案：请在 设置 → 模型 里配好模型，由 App 自己写' } }).catch(() => {});
}

// ---------------- loop ----------------

const instance = randomUUID();
const beatMs = Number(process.env.PUBFLOW_BEAT_MS || 40000);
const loginEvery = Number(process.env.PUBFLOW_LOGIN_EVERY_MS || 3600000);
const loginMin = Number(process.env.PUBFLOW_LOGIN_MIN_MS || 60000);
let loginsChecked = null;
let lastAttempt = -Infinity;
let attention = null;
let lastControlCheck = -Infinity;
let busy = false;
let doing = null;
let checkingRequested = true;
let completedSweep = null;
let checkAfterWork = false;
let wakeIdle;
// 微信 (WeChat for Mac) is listed with the web platforms: read from the app, not from the browser (wechat.mjs).
const platforms = ['xhs', 'dy', 'sph', 'bili', 'mo', 'x', 'wx'];
const accounts = {};
const identities = new Map();
const registry = await openAccounts(SPACE);
// Reopening the publisher starts a fresh login check. Until it succeeds, the phones
// should still see the identities this particular publisher last confirmed.
const accountCache = tokenFile + '.last-accounts.json';
const tokenKey = () => createHash('sha256').update(token).digest('hex');
try {
  const cache = JSON.parse(await fs.readFile(accountCache, 'utf8'));
  if (cache.key === tokenKey()) {
    for (const row of [...platforms.map(p => registry.get(p, 'default')), ...registry.list()]) {
      const account = cache.rows?.[row.id === 'default' ? row.platform : row.id];
      if (!account || !['in', 'out'].includes(account.state)) continue;
      if (row.id === 'default') {
        accounts[row.platform] = account;
        logins[row.platform] = account.state === 'in';
      } else identities.set(row.id, account);
    }
  }
} catch (error) {
  if (error.code !== 'ENOENT') log('account cache unreadable', error.message);
}
let savedRevision;
const initialCheck = { state: 'unknown', why: '正在等待检查', checked: Date.now() / 1000 };
let removals = [];
let multiRelay = false;
let maintaining = false;
let lastAddition;
const cleanupRetry = new Map();
function currentAccount(platform, id) {
  return id === 'default' ? accounts[platform] : identities.get(id);
}

function accountSnapshot() {
  const platformAccounts = Object.fromEntries(platforms.map(p =>
    [p, [{ ...(accounts[p] ?? initialCheck), id: 'default' }]]));
  // Leave room for the legacy default portraits and the duplicate default rows, including on older relays (300 KiB).
  let available = (multiRelay ? 565 : 280) * 1024 - 2 * Buffer.byteLength(JSON.stringify(accounts));
  const rows = [...registry.list(), ...registry.pending().filter(r => r.pending === 'removing')];
  // The relay exposes up to twenty per platform. Include the latest confirmed login
  // first so a new or renewed login can always be acknowledged, even on a larger Mac.
  for (const row of rows) {
    const entry = { ...(identities.get(row.id) ?? initialCheck), id: row.id };
    if (entry.photo && entry.photo.length > available) delete entry.photo;
    available -= Buffer.byteLength(JSON.stringify(entry));
    platformAccounts[row.platform].push(entry);
  }
  return { accounts, platformAccounts };
}

let revision = randomUUID();
let acknowledged;
let watching = false;
let remoteActive = false;
let claiming = false;
let watchEnabled = false;
let sendingBeat;
let sendAgain = false;

async function macKind() {
  function classify(model) {
    if (/^Mac\s*mini/i.test(model)) return 'macmini';
    if (/^MacBook/i.test(model)) return 'macbook';
    if (/^iMac/i.test(model)) return 'imac';
  }
  const model = await run('/usr/sbin/sysctl', ['-n', 'hw.model'], { timeout: 2000 });
  const kind = classify(model.out.trim());
  if (kind) return kind;
  const hardware = await run('/usr/sbin/system_profiler', ['-json', 'SPHardwareDataType'], { timeout: 4000 });
  try { return classify(JSON.parse(hardware.out).SPHardwareDataType[0].machine_name) || 'mac'; }
  catch { return 'mac'; }
}
const kind = await macKind();

function heartbeat() {
  sendAgain = true;
  if (!sendingBeat) sendingBeat = sendBeats().finally(() => { sendingBeat = null; });
  return sendingBeat;
}

async function sendBeats() {
  while (sendAgain) {
    sendAgain = false;
    if (savedRevision !== revision) {
      const version = revision;
      const rows = { ...accounts, ...Object.fromEntries(identities) };
      const tmp = accountCache + '.' + randomUUID();
      try {
        await fs.writeFile(tmp, JSON.stringify({ key: tokenKey(), rows }), { mode: 0o600 });
        await fs.rename(tmp, accountCache);
        savedRevision = version;
      } catch (e) { log('account cache write failed', e.message); }
      finally { await fs.rm(tmp, { force: true }).catch(() => {}); }
    }
    try {
      const reply = await api('worker/heartbeat', { method: 'POST', json: {
        name: NAME, logins, loginsChecked, attention, busy: busy || remoteActive, doing: doing || (remoteActive ? { step: 'login' } : undefined), instance, version: '3',
        kind, platforms, remoteLogin: 'qr', capabilities: ['account', 'nativeSchedule', 'wxNativeSchedule', 'cancel'], accountsRevision: revision, completedSweep,
        ...(acknowledged === revision ? {} : accountSnapshot()),
      } });
      await refreshBinding().catch(e => log('本机配对信息尚未更新', e.message));
      acknowledged = reply?.accountsRevision;
      multiRelay = Array.isArray(reply?.removeAccounts);
      removals = multiRelay ? reply.removeAccounts : [];
      if (removals.length) wakeIdle?.();
      checkingRequested = reply?.checkLogins === true;
      if (checkingRequested && reply.loginWait && busy) {
        const why = '发布机正在处理任务，结束后会重新检查';
        for (const key of platforms) setAccount(key, { state: 'unknown', why });
        completedSweep = revision;
        checkAfterWork = true;
        sendAgain = true;
      }
      if (checkingRequested && Date.now() - lastAttempt >= loginMin) wakeIdle?.();
      watchEnabled = reply?.loginWait === true;
      if (watchEnabled && !watching) void watchLogins();
    } catch (e) {
      if (e !== authError) log('heartbeat failed', e.message);
    }
  }
}

// A check that could not be done (busy, timed out, browser in the way) says nothing against what was read before: an account
// that was logged in stays logged in, with its name and picture, and the reason is only attached (`why`). Without this a
// single timeout wiped every account's name and avatar from the phones.
function unreadAccount(prior, why) {
  if (prior && prior.state !== 'unknown') return { ...prior, why };
  return { state: 'unknown', why, checked: Date.now() / 1000 };
}

function setAccount(key, account, id = 'default') {
  if (account.state === 'unknown') {
    log('没查到账号', key, id, account.why);
    account = unreadAccount(currentAccount(key, id), account.why);
  }
  if (id === 'default') {
    accounts[key] = account;
    if (account.state === 'unknown') delete logins[key];
    else logins[key] = account.state === 'in';
  } else {
    identities.set(id, account);
  }
  revision = randomUUID();
}

async function readAccount(row, page, signal, stopOnHandoff = false) {
  const { platform, space } = row;
  if (platform === 'mo') {
    try { return { account: await wechat.readAccount(), prompt: null }; } catch (error) {
      log('wechat check failed', error.message);
      return { account: { state: 'unknown', why: '检查电脑版微信时出错', checked: Date.now() / 1000 }, prompt: null };
    }
  }
  let why = '浏览器没能完成检查';
  let prompt = null;
  try {
    const profileId = row.id === 'default' ? undefined : await accountSpace(row);
    const input = await egoScript('login-check.mjs', { space, platform, page, profileId, stopOnHandoff });
    const r = await run(EGO, ['nodejs'], { input, signal, killSignal: 'SIGKILL', timeout: 56000 });
    signal?.throwIfAborted();
    const values = lastJson(r.out) || lastJson(r.err) || {};
    prompt = permissionReason(r) || values.attention || null;
    if (!values.accounts?.[platform] && typeof values[platform] === 'boolean' && row.id === 'default' && !prompt) {
      return { account: { state: values[platform] ? 'in' : 'out', checked: Date.now() / 1000 }, prompt };
    }
    if (!values.accounts?.[platform] && !prompt && r.code !== null && !stopOnHandoff) {
      const control = await browserControl(space);
      if (control === 'browser_in_use' || control?.startsWith('permission_prompt:')) prompt = control;
    }
    const account = values.accounts?.[platform];
    if (account?.state === 'in' && row.number && account.number !== row.number)
      return { account: { state: 'unknown', why: '账号对不上，没发', checked: account.checked }, prompt };
    if (account) return { account, prompt };
    if (r.code === null) why = '这次检查超时了，请重新检查';
  } catch (error) {
    signal?.throwIfAborted();
    log('login check failed', error.message);
  }
  return { account: { state: 'unknown', why: prompt ? browserMessage(prompt) : why, checked: Date.now() / 1000 }, prompt };
}

async function checkLogins() {
  lastAttempt = Date.now();
  checkingRequested = false;
  // Yield between accounts if the phone starts a login. The held login request and
  // the foreground loop never navigate the same browser concurrently.
  const rows = [...platforms.map(p => registry.get(p, 'default')), ...registry.list()];
  const prompts = new Map();
  let confirmed = false;
  for (const row of rows) {
    if (remoteActive) {
      checkAfterWork = true;
      return;
    }
    // WeChat for Mac does not wait on the browser: a prompt there says nothing about it.
    const blocked = row.platform !== 'mo' && prompts.get(row.space);
    const { account, prompt } = blocked
      ? { account: { state: 'unknown', why: browserMessage(blocked), checked: Date.now() / 1000 } }
      : await readAccount(row);
    if (prompt && row.platform !== 'mo') prompts.set(row.space, prompt);
    confirmed ||= account.state !== 'unknown';
    setAccount(row.platform, account, row.id);
  }
  attention = prompts.values().next().value ?? null;
  if (attention) log('browser attention', attention);
  lastAttempt = Date.now();
  completedSweep = revision;
  if (confirmed) loginsChecked = Date.now() / 1000;
  log('logins', JSON.stringify(logins));
  await heartbeat();
}

async function cleanRemoved() {
  const waiting = removals;
  removals = [];
  for (const item of waiting) {
    if (!/^a_[0-9a-f]{8}$/.test(item?.account)) continue;
    const row = registry.get(item.platform, item.account);
    if (row) await registry.put({ ...row, pending: 'removing' });
  }
  for (const row of registry.pending()) {
    // An interrupted addition has no live session after a restart.
    if ((cleanupRetry.get(row.id) || 0) > Date.now()) continue;
    try {
      await accountSpace(row, 'remove');
      await registry.forget(row);
      cleanupRetry.delete(row.id);
      identities.delete(row.id);
      revision = randomUUID();
      log('removed account', row.platform, row.id);
    } catch (error) {
      cleanupRetry.set(row.id, Date.now() + 30000);
      log('account cleanup pending', row.id, error.message);
    }
  }
  if (waiting.some(item => !registry.pending().some(r => r.id === item.account))) {
    acknowledged = undefined; // also acknowledge an already-absent account
  }
}
// Wait independently of the heartbeat and the publishing loop. Only a relay advertising
// this endpoint gets the held request. The relay wakes it immediately when a phone taps 去登录.
async function watchLogins() {
  watching = true;
  try {
    while (watchEnabled && !unauthorized) {
      try {
        const session = await api('worker/login-wait', { method: 'POST', json: { instance }, timeout: 85000 });
        if (session) await remoteLogin(session);
      } catch (error) {
        if (error === authError || / -> 404 /.test(error.message)) break;
        await sleep(1000);
      }
    }
  } finally { watching = false; }
}

const LOGIN_SITES = { xhs: '小红书', dy: '抖音', bili: '哔哩哔哩', sph: '视频号', wx: '公众号', x: 'X' };

async function remoteLogin({ id, platform, account = 'default' }) {
  if (!/^[a-f0-9]{32}$/.test(id) || !LOGIN_SITES[platform]) throw Error('登录请求有误');
  const controller = new AbortController();
  let lastContact = Date.now();
  async function report(state, fields = {}) {
    await api(`worker/login/${id}/report`, {
      method: 'POST', json: { instance, state, ...fields }, timeout: 8000,
    });
    lastContact = Date.now();
  }
  // During a slow navigation or the final account check, also listen for cancellation.
  // The phone may immediately open another session. Release this tab as soon as it cancels.
  let probing = false;
  const timer = setInterval(async () => {
    if (probing || Date.now() - lastContact < 1800) return;
    probing = true;
    try { await report('contact'); }
    catch (error) {
      if (error === authError || / -> (404|409) /.test(error.message)) controller.abort();
    } finally { probing = false; }
  }, 1000);
  let page, row;
  async function browser(action) {
    const input = await egoScript('remote-login.mjs', { space: row.space, profileId: row.id === 'default' ? undefined : row.profileId, platform, page, action });
    const r = await run(EGO, ['nodejs'], { input,
      signal: ['navigate', 'read'].includes(action) ? controller.signal : undefined,
      killSignal: 'SIGKILL', timeout: action === 'navigate' ? 33000 : 10000 });
    const result = lastJson(r.out) || lastJson(r.err);
    const reason = permissionReason(r) || result?.attention;
    if (reason) throw Error(browserMessage(reason));
    if (!result?.state) throw Error('浏览器没能打开登录页');
    return result;
  }
  remoteActive = true;
  try {
    const site = LOGIN_SITES[platform];
    await report('starting', { message: '正在打开' + site + '登录页' });
    while ((claiming || maintaining) && !busy && !controller.signal.aborted) await sleep(50);
    controller.signal.throwIfAborted();
    if (busy) throw Error('发布机正在处理任务，请稍后再试');
    if (account === 'new') {
      row = lastAddition?.session === id ? registry.get(platform, lastAddition.id) : null;
      row ??= await registry.begin(platform);
    } else {
      row = registry.get(platform, account);
    }
    if (!row) throw Error('发布机上没有这个账号');
    if (row.id !== 'default') row = { ...row, profileId: await accountSpace(row) };
    const opened = await browser('open');
    if (!opened.page) throw Error('浏览器没能打开登录页');
    page = opened.page;
    async function checkAccount() {
      await report('starting', { message: '正在检查登录的账号' });
      const { account: identity, prompt } = await readAccount(row, page, controller.signal);
      controller.signal.throwIfAborted();
      if (prompt) throw Error(browserMessage(prompt));
      if (identity.state === 'out') return false;
      if (identity.state !== 'in') throw Error(identity.why);
      if (account === 'new' && row.pending && identity.number) {
        const same = [registry.get(platform, 'default'), ...registry.list().filter(r => r.platform === platform)]
          .find(r => (currentAccount(platform, r.id)?.number ?? r.number) === identity.number);
        if (same) throw Error(`这个号已经添加过了（「${identity.name || identity.number}」）。请先在${site} App 里切换到要添加的账号，再重新扫码`);
      }
      if (row.id !== 'default') {
        const confirmed = { ...row, name: identity.name || row.name, number: identity.number || row.number };
        delete confirmed.pending;
        await registry.put(confirmed);
        row = confirmed;
        if (account === 'new') lastAddition = { session: id, id: row.id };
      }
      setAccount(platform, identity, row.id);
      loginsChecked = Date.now() / 1000;
      await heartbeat();
      await report('done', { revision, ...(row.id !== 'default' ? { account: row.id } : {}) });
      return true;
    }
    if (currentAccount(platform, row.id)?.state === 'in' && await checkAccount()) return;
    let action = 'navigate';
    let lastImage;
    let lastReady = Date.now();
    let fresh = Date.now();
    let onMac = false;
    for (;;) {
      controller.signal.throwIfAborted();
      // WeChat's codes run out after a few minutes without saying so on every page: a fresh one every four.
      if (action === 'read' && ['sph', 'wx'].includes(platform) && Date.now() - fresh > 240000) action = 'navigate';
      if (action === 'navigate') fresh = Date.now();
      const current = await browser(action);
      action = 'read';
      if (current.state === 'check') {
        if (await checkAccount()) return;
        // Douyin may briefly render the workspace shell before its login form. The protected
        // upload page still said out. Return to the public login entry and continue waiting for a code.
        if (Date.now() - lastReady > 45000) throw Error('登录页没有显示二维码，请稍后再试');
        action = 'navigate';
        lastImage = undefined;
        continue;
      }
      if (current.state === 'failed') throw Error(current.message);
      if (current.state === 'device') {
        // Said once; then only kept in touch while the person types on this Mac.
        if (!onMac) await report('device', { message: `${site} 网页版不能扫码登录。登录页已在「${NAME}」的浏览器中打开，请在那台电脑上登录，完成后这里会自动确认。` });
        onMac = true;
        lastReady = Date.now();
        await sleep(2000);
        continue;
      }
      if (current.state === 'qr') {
        await report('qr', current.image === lastImage ? {} : { image: current.image });
        lastImage = current.image;
        lastReady = Date.now();
      } else {
        lastImage = undefined;
        if (current.state === 'refresh') action = 'navigate';
        const message = current.state === 'confirm' ? '已扫码，请在' + (['sph', 'wx'].includes(platform) ? '微信' : site) + '里确认登录'
          : platform === 'x' ? '正在打开 X 登录页' : '正在等新的二维码';
        await report('starting', { message });
        if (current.state === 'confirm') lastReady = Date.now();
        if (Date.now() - lastReady > 45000) throw Error('登录页没有显示二维码，请稍后再试');
      }
      await sleep(1000);
    }
  } catch (error) {
    if (!controller.signal.aborted && error !== authError && !/ -> 409 /.test(error.message)) {
      const message = /[\u4e00-\u9fff]/.test(error.message) && !/ -> /.test(error.message) ? error.message : '连接中断了，请重新点去登录';
      await report('failed', { message }).catch(() => {});
    }
  } finally {
    clearInterval(timer);
    if (page) await browser('close').catch(() => {});
    // cleanRemoved on the idle loop removes an unconfirmed profile, including after a crash.
    remoteActive = false;
    void heartbeat();
    wakeIdle?.();
  }
}

async function checkIfDue() {
  if (!unauthorized && !remoteActive && Date.now() - lastControlCheck >= beatMs) {
    lastControlCheck = Date.now();
    const control = await browserControl();
    if (control) {
      const before = attention;
      attention = control === 'ready' || control === 'reclaimed' ? null : control;
      if (control === 'reclaimed') checkingRequested = true;
      if (before !== attention) await heartbeat();
    }
  }
  const elapsed = Date.now() - lastAttempt;
  const due = elapsed >= loginMin && (checkingRequested || elapsed >= loginEvery);
  if (!unauthorized && (checkAfterWork || due)) {
    checkAfterWork = false;
    await checkLogins();
  }
}

async function whileBusy(work) {
  busy = true;
  void heartbeat();
  try {
    await work();
  } finally {
    busy = false;
    doing = null;
    void heartbeat();
  }
}

function idle(ms) {
  return new Promise(resolve => {
    const timer = setTimeout(done, ms);
    function done() {
      clearTimeout(timer);
      wakeIdle = undefined;
      resolve();
    }
    wakeIdle = done;
  });
}

log('pubflow worker started', DRY ? '(dry run)' : '');
await fs.mkdir(WORK, { recursive: true });
await fs.mkdir(path.join(cloudRoot, 'jobs'), { recursive: true, mode: 0o700 });
setInterval(heartbeat, beatMs);
await heartbeat();
for (;;) {
  let worked = false;
  try {
    const localPending = (await fs.readdir(path.join(cloudRoot, 'jobs'))).length > 0;
    if (localPending && !remoteActive && !unauthorized) {
      claiming = true;
      let local;
      try { local = await localQueue('claim', { can: canClaim }); }
      finally { claiming = false; }
      if (local) {
        worked = true;
        cloudJob = local.id;
        try { await whileBusy(() => handleJob(local)); }
        finally { cloudJob = null; }
      }
    }
    if (!remoteActive && !unauthorized) {
      maintaining = true;
      try {
        if (removals.length || registry.pending().length) {
          await cleanRemoved();
          await heartbeat();
        }
        await checkIfDue();
      } finally { maintaining = false; }
    }
    claiming = true;
    let cap;
    try { cap = remoteActive ? null : await api('worker/claim-caption', { method: 'POST' }); }
    finally { claiming = false; }
    if (cap) {
      worked = true;
      await whileBusy(() => handleCaption(cap));
    }
    if (!remoteActive) {
      let job;
      claiming = true;
      try {
        job = await api('worker/claim', { method: 'POST', json: { can: canClaim } });
      } finally { claiming = false; }
      if (job) {
        worked = true;
        await whileBusy(() => handleJob(job));
      }
    }
  } catch (e) {
    if (e !== authError) log('loop', e.message);
  }
  if (unauthorized) await idle(authDelay);
  else if (remoteActive) await idle(6000);
  else if (!worked) {
    const nextCheck = lastAttempt + (checkingRequested ? loginMin : Math.max(loginEvery, loginMin));
    if (nextCheck > Date.now()) await idle(Math.min(6000, nextCheck - Date.now()));
  }
}
