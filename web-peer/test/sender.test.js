// 傳送端暫存區：傳完的檔案不能留到下一次傳送（node --test）
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Readable } from 'node:stream';
import { afterEach, beforeEach, test } from 'node:test';
import { Sender } from '../lib/sender.js';
import { AppState } from '../lib/state.js';

const PHONE = { fingerprint: 'PHONE', alias: 'Phone', ip: '127.0.0.1', port: 53317, protocol: 'http' };

/** 假的 LsClient：prepare-upload 依 answer 回應，upload 一律成功 */
function fakeClient(answer) {
  return {
    requests: [],
    request(o) {
      this.requests.push(o.path);
      if (o.path.endsWith('/prepare-upload')) {
        const { files } = JSON.parse(o.body);
        const tokens = Object.fromEntries(Object.keys(files).map((id) => [id, `t-${id}`]));
        const res = answer === 'accept'
          ? { status: 200, headers: {}, body: Buffer.from(JSON.stringify({ sessionId: 's1', files: tokens })) }
          : { status: answer, headers: {}, body: Buffer.alloc(0) };
        return { promise: answer === 'never' ? new Promise(() => {}) : Promise.resolve(res), abort() {} };
      }
      // upload：把檔案讀完再回 200
      const promise = new Promise((resolve, reject) => {
        o.body.on('error', reject);
        o.body.on('end', () => resolve({ status: 200, headers: {}, body: Buffer.alloc(0) }));
        o.body.resume();
      });
      return { promise, abort() {} };
    },
  };
}

let dir;
let state;
beforeEach(() => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), 'web-peer-sender-'));
  state = new AppState({ dataDir: dir, alias: 'PC', port: 53317 }, { fingerprint: 'SELF' });
  state.devices.set(PHONE.fingerprint, PHONE);
});
afterEach(() => {
  clearTimeout(state._timer);
  fs.rmSync(dir, { recursive: true, force: true });
});

const stage = (sender, name) => sender.stage(Readable.from([Buffer.from(`content of ${name}`)]), { name, type: 'text/plain', lastModified: 0 });
async function gone(file) {
  for (let i = 0; i < 100 && fs.existsSync(file); i++) await new Promise((r) => setTimeout(r, 10));
  assert.equal(fs.existsSync(file), false, `${path.basename(file)} is deleted`);
}
const settle = (job) => new Promise((resolve) => {
  const tick = () => (['waiting', 'sending'].includes(job.status) ? setImmediate(tick) : resolve());
  tick();
});

test('a finished send releases its staged files and tells the page which ones they were', async () => {
  const sender = new Sender(state, fakeClient('accept'));
  const meta = await stage(sender, 'TICKET.png');

  const job = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  await settle(job);

  assert.equal(job.status, 'done');
  assert.equal(sender.staged.has(meta.id), false, 'the staged entry is gone');
  await gone(meta.path); // unstage 用非同步的 fs.rm 刪檔
  assert.deepEqual(state.snapshot().sendJobs[0].stagedIds, [meta.id]);
  assert.throws(() => sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] }), /暫存區/);
});

test('a declined send keeps its staged files so it can be sent again', async () => {
  const sender = new Sender(state, fakeClient(403));
  const meta = await stage(sender, 'TICKET.png');

  const job = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  await settle(job);

  assert.equal(job.status, 'rejected');
  assert.equal(sender.staged.has(meta.id), true);
  assert.equal(fs.existsSync(meta.path), true);
});

test('removing a send that did not finish from the list deletes its staged files', async () => {
  const sender = new Sender(state, fakeClient(409));
  const meta = await stage(sender, 'TICKET.png');
  const job = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  await settle(job);
  assert.equal(job.status, 'busy');

  assert.equal(sender.dismiss(job.id), true);

  assert.equal(sender.staged.has(meta.id), false);
  await gone(meta.path);
});

test('a resend keeps the staged files while the old record is removed', async () => {
  const sender = new Sender(state, fakeClient(409));
  const meta = await stage(sender, 'TICKET.png');
  const first = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  await settle(first);

  // 網頁的「重送」：先用同一批暫存檔開新的一筆，再移除舊紀錄
  sender.client = fakeClient('accept');
  const again = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  sender.dismiss(first.id);
  assert.equal(sender.staged.has(meta.id), true, 'still needed by the resend');

  await settle(again);
  assert.equal(again.status, 'done');
  assert.equal(again.files[0].status, 'finished');
  assert.equal(sender.staged.has(meta.id), false);
  await gone(meta.path);
});

test('a staged file another unfinished send still uses is kept', async () => {
  const sender = new Sender(state, fakeClient('accept'));
  const meta = await stage(sender, 'TICKET.png');
  const pending = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  pending.status = 'pin_required'; // 等使用者輸入 PIN 後會用同一批暫存檔重送（run 看到狀態已變就不再往下）

  const job = sender.send({ fingerprint: PHONE.fingerprint, stagedIds: [meta.id] });
  await settle(job);

  assert.equal(job.status, 'done');
  assert.equal(sender.staged.has(meta.id), true);
  assert.equal(fs.existsSync(meta.path), true);
});
