#!/usr/bin/env node
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as sleep } from 'node:timers/promises';

if (!process.env.PUBFLOW_RELAY) throw new Error('Set PUBFLOW_RELAY to your relay API URL');
const relay = new URL(process.env.PUBFLOW_RELAY.replace(/\/?$/, '/'));
const gui = process.env.PUBFLOW_PAIR_GUI !== '0';
const stop = new AbortController();
for (const sig of ['SIGINT', 'SIGTERM']) process.once(sig, () => stop.abort());
let credential;

async function api(route, method = 'GET', body) {
  const res = await fetch(new URL(route, relay), {
    method, redirect: 'error',
    headers: { Authorization: `Bearer ${credential}`, 'Content-Type': 'application/json' },
    body: body && JSON.stringify(body),
    signal: AbortSignal.any([stop.signal, AbortSignal.timeout(15000)]),
  });
  if (route === 'lan' && res.status === 404) return null;
  if (!res.ok) throw new Error(`中转站返回 HTTP ${res.status}`);
  return res.json();
}

// osascript reads constant program text on stdin. All displayed text and paths are argv.
function script(source, args, { jxa = false, signal } = {}) {
  return new Promise((resolve, reject) => {
    const p = spawn('/usr/bin/osascript', [...(jxa ? ['-l', 'JavaScript'] : []), '-', ...args], {
      signal, stdio: ['pipe', 'pipe', 'ignore'],
    });
    let out = '';
    p.stdout.on('data', chunk => { out += chunk; });
    p.stdin.on('error', () => {});
    p.on('error', reject);
    p.on('close', code => code === 0 ? resolve(out.trim()) : reject(new Error('系统对话框或二维码操作未完成')));
    p.stdin.end(source);
  });
}

const drawQR = `
ObjC.import('AppKit');
ObjC.import('CoreImage');
ObjC.import('CoreGraphics');
function run(argv) {
  const qr = $.CIFilter.filterWithName('CIQRCodeGenerator');
  qr.setValueForKey($(argv[0]).dataUsingEncoding($.NSUTF8StringEncoding), 'inputMessage');
  const code = qr.outputImage;
  const size = code.extent.size;
  const paper = $.CIImage.imageWithColor($.CIColor.colorWithRedGreenBlue(1, 1, 1))
    .imageByCroppingToRect($.CGRectMake(-4, -4, size.width + 8, size.height + 8));
  const image = code.imageByCompositingOverImage(paper).imageByApplyingTransform($.CGAffineTransformMakeScale(8, 8));
  const cg = $.CIContext.contextWithOptions($({})).createCGImageFromRect(image, image.extent);
  const bitmap = $.NSBitmapImageRep.alloc.initWithCGImage(cg);
  if (!bitmap.representationUsingTypeProperties($.NSPNGFileType, $({})).writeToFileAtomically(argv[1], true))
    throw Error('PNG');
}`;
const showQR = `on run argv
  tell application "Preview" to open (POSIX file (item 1 of argv))
end run`;
const closeQR = `on run argv
  set imageName to item 1 of argv
  if application "Preview" is running then
    tell application "Preview" to close (every document whose name is imageName) saving no
  end if
end run`;
const dialog = `on run argv
  set choice to display dialog (item 1 of argv) buttons {"拒绝", "允许"} default button "拒绝" giving up after (item 2 of argv as integer)
  if gave up of choice then return "拒绝"
  return button returned of choice
end run`;

async function confirm(pending) {
  const prompt = `「${pending.phone.name}」请求配对，核对码 ${pending.check}。允许后，这台手机能用本 Mac 登录的账号发帖。`;
  console.log(prompt, '回车允许，输入 n 拒绝。');
  const cancel = new AbortController();
  const ms = Math.max(1, pending.expires * 1000 - Date.now());
  const timeout = setTimeout(() => cancel.abort(), ms);
  const signal = AbortSignal.any([stop.signal, cancel.signal]);
  const rl = createInterface({ input: process.stdin, output: process.stdout, terminal: false });
  try {
    let dialogAvailable = gui;
    const terminal = new Promise(resolve => {
      rl.on('line', line => {
        if (line.trim() === '') resolve(true);
        else if (line.trim().toLowerCase() === 'n') resolve(false);
        else console.log('回车允许，输入 n 拒绝。');
      });
      rl.once('close', () => { if (!dialogAvailable) resolve(false); });
      signal.addEventListener('abort', () => resolve(false), { once: true });
    });
    if (!gui) return await terminal;
    const choice = script(dialog, [prompt, String(Math.ceil(ms / 1000))], { signal })
      .then(button => button === '允许', () => {
        dialogAvailable = false;
        if (rl.closed || signal.aborted) return false;
        console.error('系统确认框不可用，请在终端核对后确认。');
        return terminal;
      });
    return await Promise.race([terminal, choice]);
  } finally {
    clearTimeout(timeout);
    cancel.abort();
    rl.close();
    process.stdin.pause();
  }
}

async function pair() {
  const lan = await api('lan');
  const { id, code, expires } = await api('pairings', 'POST');
  const link = new URL('oneflow://pair');
  link.searchParams.set('c', code);
  if (lan) {
    link.searchParams.set('r', lan.url);
    link.searchParams.set('k', lan.pin);
  } else {
    link.searchParams.set('r', relay.href);
  }
  console.log(`配对码 ${code.slice(0, 4)}-${code.slice(4)}（10 分钟有效）${gui ? '' : '  ' + link.href}`);
  if (lan) console.log('手机和这台 Mac 需要连接同一 Wi-Fi 网络');
  let dir, png;
  try {
    if (gui) {
      dir = await fs.mkdtemp(path.join(os.tmpdir(), 'pubflow-pair-'));
      png = path.join(dir, `PubFlow-${randomUUID()}.png`);
      try {
        await script(drawQR, [link.href, png], { jxa: true, signal: stop.signal });
        await script(showQR, [png], { signal: stop.signal });
      } catch {
        console.error('未能打开二维码，可在手机上输入配对码。');
      }
    }
    while (Date.now() < expires * 1000) {
      const row = await api(`pairings/${id}`);
      if (row.state === 'pending') {
        const allow = await confirm(row);
        if (Date.now() >= row.expires * 1000) break;
        await api(`pairings/${id}/${allow ? 'approve' : 'deny'}`, 'POST');
        if (!allow) {
          console.log('已拒绝');
          return;
        }
        console.log('已允许，等手机领取…');
        for (;;) {
          await sleep(2000, undefined, { signal: stop.signal });
          const after = await api(`pairings/${id}`);
          if (after.state === 'done') {
            console.log('已配对：令牌已交给手机，手机上显示「已配对」就好了。');
            return;
          }
          if (after.state !== 'approved' || Date.now() >= after.expires * 1000) {
            console.log('手机没领取，这次配对作废了，请重新出码。');
            process.exitCode = 1;
            return;
          }
        }
      }
      if (row.state !== 'waiting') break;
      await sleep(2000, undefined, { signal: stop.signal });
    }
    console.log('配对码已失效。');
  } finally {
    if (png) await script(closeQR, [path.basename(png)]).catch(() => {});
    if (dir) await fs.rm(dir, { recursive: true, force: true });
  }
}

const date = t => t ? new Date(t * 1000).toLocaleString() : '—';
async function main(args) {
  if (relay.protocol !== 'https:' && !(relay.protocol === 'http:' && ['127.0.0.1', 'localhost'].includes(relay.hostname))) {
    throw new Error('中转站需要 HTTPS，本机测试可用 HTTP。');
  }
  const file = process.env.PUBFLOW_TOKEN_FILE || path.join(os.homedir(), '.config/pubflow/worker.token');
  credential = (await fs.readFile(file, 'utf8')).trim();
  const [cmd, arg, flag] = args;
  if (!args.length) return pair();
  if (cmd === '--list' && args.length === 1) {
    console.log('设备 ID\t名字\t类型\t型号\t配对时间\t最后使用');
    for (const d of await api('devices')) console.log([d.id, d.name, d.kind, d.model, date(d.created), date(d.lastUsed)].join('\t'));
    return;
  }
  if (cmd === '--revoke' && arg && (args.length === 2 || (args.length === 3 && flag === '--cancel-jobs'))) {
    const devices = await api('devices');
    const matches = devices.filter(d => d.name === arg || d.id === arg);
    if (matches.length !== 1) throw new Error('没有唯一匹配的设备，请用 --list 查看设备 ID。');
    let cancelJobs = Boolean(flag);
    if (!flag && process.stdin.isTTY) {
      const rl = createInterface({ input: process.stdin, output: process.stdout });
      try {
        cancelJobs = await new Promise(resolve => {
          rl.once('close', () => resolve(false));
          stop.signal.addEventListener('abort', () => rl.close(), { once: true });
          rl.question('一起撤回这台手机还没开始的任务？[y/N] ', answer => resolve(/^y$/i.test(answer.trim())));
        });
      } finally { rl.close(); }
    }
    const { cancelled } = await api(`devices/${matches[0].id}`, 'DELETE', { cancelJobs });
    console.log(`已撤销设备，撤回 ${cancelled} 个任务。`);
    return;
  }
  if (cmd === '--local-device' && arg && args.length === 2) {
    const file = await fs.open(arg, 'wx', 0o600);
    let d;
    try {
      await file.chmod(0o600);
      d = await api('devices/local', 'POST', { name: 'Mac 本机工具' });
      await file.writeFile(d.token + '\n');
      console.log(`已保存本机工具令牌（设备 ${d.device.id}）。`);
    } catch (error) {
      if (d) await api(`devices/${d.device.id}`, 'DELETE').catch(() => {});
      await fs.unlink(arg);
      throw error;
    } finally { await file.close(); }
    return;
  }
  throw new Error('用法：pair.mjs [--list | --revoke <设备> [--cancel-jobs] | --local-device <新文件>]');
}

try {
  await main(process.argv.slice(2));
} catch (error) {
  // File paths and remote response bodies can contain arbitrary text.
  console.error(stop.signal.aborted ? '已取消。' : error.code === 'EEXIST' ? '输出文件已存在。'
    : error.code ? '无法读取凭据或保存文件。' : error.message);
  process.exitCode = 1;
}
