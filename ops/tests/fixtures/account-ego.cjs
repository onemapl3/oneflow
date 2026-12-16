#!/usr/bin/env node
// Execute the worker's actual ego scripts against a local creator-page fixture.
// Creating the "confirmed" file stands in for confirmation in the platform app.
const fs = require('node:fs');
const path = require('node:path');
const fixture = name => path.join(process.env.HOME, name);
const source = fs.readFileSync(0, 'utf8');
const input = JSON.parse(source.match(/^const D = (.*);$/m)?.[1] || '{}');
const stateFile = fixture('fake-profiles.json');
const database = fs.existsSync(stateFile) ? JSON.parse(fs.readFileSync(stateFile)) : {
  profiles: [{ id: 'Profile 1', name: 'Default' }], spaces: [], next: 3,
};
function save() {
  const tmp = stateFile + '.' + process.pid;
  fs.writeFileSync(tmp, JSON.stringify(database));
  fs.renameSync(tmp, stateFile);
}
let profileId;
const defaultLogins = JSON.parse(process.env.FAKE_EGO_LOGINS || '{"dy":true,"sph":true}');
const { png: [png], jpeg } = require('./account-images.json');
let site = input.platform || (input.shot && path.basename(input.shot, '.png')) || 'xhs';
const host = { xhs: 'creator.xiaohongshu.com', dy: 'creator.douyin.com', sph: 'channels.weixin.qq.com', bili: 'api.bilibili.com' };
let loadingShell = false;
let current = 'https://' + host[site] + (site === "dy" ? "/creator-micro/home" : "/new/home");
const sessionFile = () => fixture('login-' + profileId + '-' + site);
const signed = () => fs.existsSync(sessionFile()) || (profileId === 'Profile 1' &&
  (defaultLogins[site] === true || (site === 'xhs' && fs.existsSync(fixture('confirmed'))) ||
   (site === 'bili' && fs.existsSync(fixture('confirmed-bili')))));
const nick = () => profileId === 'Profile 1' ? '测试-' + site : '生活和音乐';
const number = () => fs.existsSync(sessionFile()) ? fs.readFileSync(sessionFile(), 'utf8') : { xhs: 'red_fixture', dy: 'dy_fixture', sph: 'gh_fixture@finder', bili: '4321' }[site];
const photo = { complete: true, naturalWidth: 16, naturalHeight: 16, src: 'https://example.invalid/portrait' };
const finder = { get nickname() { return nick(); }, get finderUsername() { return number(); }, headImgUrl: photo.src };
const card = {
  __vue__: { postStore: { finder } }, closest: () => null, getBoundingClientRect: () => ({ width: 180 }),
  querySelector: s => s.includes('img') ? photo : null, innerText: '',
};
const qr = { complete: true, naturalWidth: 150, src: 'data:image/png;base64,' + png,
  getBoundingClientRect: () => ({ width: 150, height: 150 }), parentElement: { get innerText() { return site === 'dy' ? '如何扫码' : 'APP扫一扫登录'; } } };
global.document = {
  get body() { return { innerText: signed() || loadingShell ? '作品管理' : 'APP扫一扫登录' }; },
  get images() { return loadingShell ? [] : signed() ? [photo] : [qr]; },
  querySelectorAll(s) {
    if (s === '#douyin_login_comp_scan_code_qrcode img') return signed() || loadingShell ? [] : [qr];
    if (site === 'bili' && s.includes('qrcode')) return signed() ? [] : [qr];
    return signed() && !s.startsWith('button') ? [card] : [];
  },
  querySelector: s => s === 'pre' && site === 'bili' ? { textContent: JSON.stringify(signed()
    ? { code: 0, data: { isLogin: true, mid: Number(number()) || number(), uname: nick(), face: photo.src } }
    : { code: -101, data: { isLogin: false } }) } : s === '#app' ? { __vue_app__: { config: { globalProperties: {
    $store: { state: { Auth: { userInfo: { userName: nick(), redId: number(), userAvatar: photo.src } } } },
  } } } } : null,
  createElement: () => ({ getContext: () => ({ drawImage() {} }), toDataURL: () => 'data:image/jpeg;base64,' + jpeg }),
};
global.window = { __prefetchUserInfo: { media: Promise.resolve({
  clone: () => ({ json: async () => ({ status_code: 0, user: { nickname: nick(), unique_id: number() } }) }),
}) } };
const page = {
  label: input.page || 'p2',
  async url() {
    if (site === 'bili' && input.action === 'read')
      return signed() ? 'https://www.bilibili.com/' : 'https://passport.bilibili.com/login';
    return current;
  },
  async goto(url) {
    if (site === 'bili') { current = url; return; }
    site = Object.keys(host).find(key => new URL(url).hostname === host[key]);
    loadingShell = input.action === 'navigate' && !signed() && !fs.existsSync(fixture('shell-seen'));
    if (loadingShell) {
      fs.writeFileSync(fixture('shell-seen'), '');
      current = 'https://' + host[site] + '/new/home';
    } else {
      current = signed() ? url : 'https://' + host[site] + '/login';
    }
  },
  async evaluate(fn, arg) {
    global.location = new URL(current);
    return fn(arg);
  },
  async waitForFunction() { if (!signed()) throw Error('timeout'); },
  async close() { fs.writeFileSync(fixture('closed'), this.label); },
};
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;
const ego = {
  async createProfile(name) {
    const row = { id: 'Profile ' + database.next++, name };
    database.profiles.push(row);
    save();
    return row;
  },
  async deleteSpaces({ ids }) {
    if (!Array.isArray(ids) || ids.some(i => typeof i !== 'number')) throw TypeError('ego.deleteSpaces(options) expects {ids: number[]}');
    database.spaces = database.spaces.filter(s => !ids.includes(s.id));
    save();
  },
  async deleteProfile(id) {
    if (id === 'Profile 1' || database.spaces.some(s => s.profileId === id)) throw Error('profile in use');
    database.profiles = database.profiles.filter(p => p.id !== id);
    save();
  },
};
async function taskSpace(name, options = {}) {
  let entry = database.spaces.find(s => s.name === name);
  // Like ego lite (12-04): profileId is for creating a space only.
  if (entry && options?.profileId)
    throw Error(`taskSpace profileId only applies when creating a new task space; "${name}" already exists`);
  if (!entry) {
    const selected = options.profileId || 'Profile 1';
    if (!database.profiles.some(p => p.id === selected)) throw Error('no such profile');
    entry = { name, id: 100 + database.spaces.length + database.next, ownership: 'agent', profileId: selected };
    database.spaces.push(entry);
    save();
  }
  profileId = entry.profileId; // ego ignores options when the named space exists.
  if (source.includes('script, run by take-down.mjs')) {
    console.log(JSON.stringify({ state: 'fixture', space: name, profileId }));
    process.exit(0);
  }
  if (input.mode) {
    if (!input.dry || !signed()) throw Error('invalid dry run');
    fs.appendFileSync(fixture('publications'), JSON.stringify({ title: input.title, space: name, profileId, number: number() }) + '\n');
    console.log(JSON.stringify({ state: 'done', message: '试运行：已选中账号空间，没点发布' }));
    process.exit(0);
  }
  // Like ego lite (12-04 e6436ea): scripts reuse the space's open page, task.pages()[0], before opening one.
  return { page: () => page, pages: async () => [page], newPage: async () => page, async finish({ keep }) {
    if (keep.length) throw Error('expected empty space'); // ego lite keeps the space itself
  } };
}
new AsyncFunction('taskSpace', 'profiles', 'ego', 'listTaskSpaces', source)(
  taskSpace, async () => database.profiles, ego, async () => database.spaces
).catch(e => { console.error(e); process.exitCode = 1; });
