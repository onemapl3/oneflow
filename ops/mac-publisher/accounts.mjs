// The default account stays implicit. Persist an intent before changing ego so a
// crash between two browser calls can be recovered by the next idle worker.
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { randomBytes, randomUUID } from 'node:crypto';

export async function openAccounts(baseSpace) {
  const testToken = process.env.PUBFLOW_TOKEN_FILE;
  const file = process.env.PUBFLOW_ACCOUNTS_FILE || (testToken ? testToken + '.accounts.json'
    : path.join(os.homedir(), 'Library/Application Support/PubFlow/accounts.json'));
  let rows;
  try {
    const saved = JSON.parse(await fs.readFile(file, 'utf8'));
    if (saved.version !== 1 || !Array.isArray(saved.accounts)) throw Error('账号登记文件格式有误');
    rows = saved.accounts;
    const ids = new Set();
    for (const row of rows) {
      if (!/^a_[0-9a-f]{8}$/.test(row.id) || ids.has(row.id) ||
          !['xhs', 'dy', 'sph', 'bili', 'x', 'wx'].includes(row.platform) || row.space !== baseSpace + ' · ' + row.id ||
          !['adding', 'removing', undefined].includes(row.pending) ||
          (!row.profileId && !row.pending) || row.profileId === 'Profile 1')
        throw Error('账号登记与发布空间不符');
      ids.add(row.id);
    }
    await fs.chmod(file, 0o600);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    rows = [];
  }

  async function save(next) {
    await fs.mkdir(path.dirname(file), { recursive: true });
    const tmp = file + '.' + randomUUID();
    try {
      await fs.writeFile(tmp, JSON.stringify({ version: 1, accounts: next }), { flag: 'wx', mode: 0o600 });
      await fs.rename(tmp, file);
      rows = next;
    } finally {
      await fs.rm(tmp, { force: true });
    }
  }

  return {
    list: () => rows.filter(r => !r.pending),
    pending: () => rows.filter(r => r.pending),
    get(platform, id) {
      if (id === 'default') return { platform, id, profileId: 'Profile 1', space: baseSpace };
      return rows.find(r => r.platform === platform && r.id === id && !r.pending);
    },
    async begin(platform) {
      let id;
      do { id = 'a_' + randomBytes(4).toString('hex'); } while (rows.some(r => r.id === id));
      const row = { id, platform, space: baseSpace + ' · ' + id, pending: 'adding' };
      await save([...rows, row]);
      return row;
    },
    async put(row) {
      // Keep newly confirmed accounts at the front of the roster.
      await save([row, ...rows.filter(r => r.id !== row.id)]);
    },
    async forget(row) {
      await save(rows.filter(r => r.id !== row.id));
    },
  };
}
