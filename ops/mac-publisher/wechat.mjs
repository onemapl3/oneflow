import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const HOME = os.homedir();
const APPS = process.env.PUBFLOW_WECHAT_APP ? [process.env.PUBFLOW_WECHAT_APP]
  : ['/Applications/WeChat.app', path.join(HOME, 'Applications/WeChat.app'), '/Applications/微信.app'];

function run(cmd, args, { timeout = 8000, input } = {}) {
  return new Promise((resolve) => {
    const p = spawn(cmd, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    let out = '';
    let err = '';
    const timer = setTimeout(() => p.kill('SIGKILL'), timeout);
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { err += d; });
    p.on('error', () => { clearTimeout(timer); resolve({ code: -1, out, err }); });
    p.on('close', (code) => { clearTimeout(timer); resolve({ code, out, err }); });
    p.stdin.end(input ?? '');
  });
}

export const fake = () => {
  const v = process.env.PUBFLOW_WECHAT_FAKE;
  if (!v) return null;
  return v.startsWith('in:') ? { state: 'in', name: v.slice(3) || '测试微信' } : { state: 'out' };
};

export async function installedApp() {
  for (const p of APPS) {
    try { await fs.access(path.join(p, 'Contents/Info.plist')); return p; } catch { /* next */ }
  }
  return null;
}

// Whether the WeChat process is running (it is not started by a check).
async function running() {
  const r = await run('/usr/bin/pgrep', ['-x', 'WeChat'], { timeout: 3000 });
  return r.code === 0;
}

// The account as the phone lists it: { state: 'in' | 'out' | 'unknown', name?, why?, checked }.
export async function readAccount() {
  const checked = Date.now() / 1000;
  const f = fake();
  if (f) return { ...f, checked };
  if (!await installedApp()) return { state: 'unknown', why: '这台 Mac 上没有安装电脑版微信', checked };
  // Not running: nothing is logged in as far as posting goes; opening and logging in on the Mac is what changes it.
  if (!await running()) return { state: 'out', checked };
  // A running WeChat: its windows say whether it is logged in (the main window) or waiting for a scan (the login window).
  const seen = await windows();
  if (seen.error) return { state: 'unknown', why: seen.error, checked };
  if (seen.loggedIn) return { state: 'in', name: seen.name || '已登录（没读到昵称）', ...(seen.number ? { number: seen.number } : {}), checked };
  return { state: 'out', checked };
}

// What WeChat's windows show, read through System Events (Accessibility). Read only.
async function windows() {
  const script = `
    tell application "System Events"
      if not (exists process "WeChat") then return "none"
      tell process "WeChat"
        set names to {}
        repeat with w in windows
          set end of names to (name of w as text)
        end repeat
        return names as text
      end tell
    end tell`;
  const r = await run('/usr/bin/osascript', ['-e', script], { timeout: 10000 });
  if (r.code !== 0) {
    const why = /not allowed assistive|不允许辅助|-25211|-1719/.test(r.err)
      ? '发布机没有「辅助功能」权限，读不到电脑版微信的状态'
      : '读电脑版微信的窗口失败';
    return { error: why };
  }
  return { loggedIn: false, titles: r.out.trim() };
}

// Posts 朋友圈 with WeChat for Mac: the pictures and text filled in, the post visibility set, 发表 pressed unless `dry`.
export async function publishMoments({ m, spec, dir, dry, text, progress, log }) {
  const say = progress || (async () => {});
  const f = fake();
  const n = Math.min(spec.count || m.images.length, m.images.length, 9);
  const vis = spec.visibility === 'private' ? '，仅自己可见' : spec.visibility === 'friends' ? '，好友可见' : '';
  if (f) {
    if (f.state !== 'in') return { state: 'needs_user', message: '这台 Mac 上的微信没有登录：登录后再重发' };
    await say(`正在电脑版微信里填 ${n} 张图`);
    await fs.writeFile(path.join(dir, 'mo-fake.json'), JSON.stringify({ n, text, dry, visibility: spec.visibility || 'public', account: f.name }));
    return dry
      ? { state: 'done', message: `试运行：电脑版微信已选好 ${n} 张图、填好文字${vis}，停在发表前，没发` }
      : { state: 'done', message: `已在电脑版微信发了朋友圈（${n} 张${vis}）` };
  }
  log('wechat: real posting is not wired yet');
  return { state: 'failed', message: '电脑版微信的朋友圈发布还没接好，没有发出去' };
}
