// Tests of scripts/tf-apple.mjs against a made-up App Store Connect: no network, no key, no waiting.
// scripts/check.sh --lint runs it: node --test scripts/lib/tf-apple-test.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { Apple, attach, BUNDLE_ID, clockNumber, closedVersion, compareVersions, free, nextNumber, prepare, PUBLIC_GROUP, testers } from '../tf-apple.mjs';

const NOW = new Date('2026-12-28T16:30:00Z'); // 11:30 in New York
const CLOCK = 2612281130;

// What Apple has, and every call made to it.
function fake(over = {}) {
  const has = {
    builds: ['2612272053', '7'], uploads: ['2612281043'], versions: [['1.0', 'READY_FOR_DISTRIBUTION'], ['1.1.0', 'PREPARE_FOR_SUBMISSION']],
    states: ['PROCESSING', 'VALID'], reviews: ['', 'WAITING_FOR_REVIEW', 'APPROVED'], groupsRefuse: 0, submit: [], status: 200, buildVersion: '1.1.0', ...over,
  };
  const calls = [], said = [], slept = [];
  const next = list => (list.length > 1 ? list.shift() : list[0]);
  const ok = data => ({ status: 200, text: JSON.stringify({ data }) });
  const call = async (method, path, body) => {
    calls.push({ method, path: path.split('?')[0], body });
    if (has.status !== 200) return { status: has.status, text: '{}' };
    if (has.stumbles) { has.stumbles--; return { status: 503, text: 'x' }; }
    const p = path.split('?')[0];
    if (method === 'GET') {
      if (p === '/v1/apps') return ok([{ id: 'app', attributes: { bundleId: BUNDLE_ID } }]);
      if (p === '/v1/bundleIds') return ok([{ attributes: { identifier: `${BUNDLE_ID}.share`, seedId: 'WRONGWRONG' } }, { attributes: { identifier: BUNDLE_ID, seedId: 'ABCDE12345' } }]);
      if (p.endsWith('/buildUploads') && has.secondPage && !path.includes('cursor')) {
        return { status: 200, text: JSON.stringify({ data: [], links: { next: `https://api.appstoreconnect.apple.com${p}?cursor=2` } }) };
      }
      if (p.endsWith('/buildUploads')) return ok(has.uploads.map(v => ({ attributes: { cfBundleVersion: v, state: { state: has.uploadState ?? 'COMPLETE' } } })));
      if (p.endsWith('/appStoreVersions')) return ok(has.versions.map(([v, s]) => ({ id: `v${v}`, attributes: { versionString: v, appVersionState: s } })));
      if (path.includes('filter%5BprocessingState%5D')) return ok((has.valid ?? []).map(v => ({ attributes: { version: v } })));
      if (p === '/v1/builds' && path.includes('processingState')) return ok([{ id: 'b', attributes: { processingState: next(has.states) } }]);
      if (p === '/v1/builds') return ok(has.builds.map(v => ({ attributes: { version: v } })));
      if (p.endsWith('/preReleaseVersion')) return ok({ attributes: { version: has.buildVersion } });
      if (p.endsWith('/betaAppReviewSubmission')) { const s = next(has.reviews); return s ? ok({ attributes: { betaReviewState: s } }) : { status: 404, text: '{}' }; }
      if (p.endsWith('/betaBuildLocalizations')) return ok([{ id: 'loc' }]);
      if (p === '/v1/betaGroups') return ok([{ id: 'in', attributes: { name: 'internal testers', isInternalGroup: true, hasAccessToAllBuilds: true } },
        { id: 'out', attributes: { name: PUBLIC_GROUP, isInternalGroup: false } }]);
      if (p.endsWith('/build')) return ok({ attributes: { version: has.attached } });
    }
    if (method === 'PATCH' && p.endsWith('/relationships/build')) has.attached ??= String(CLOCK);
    if (p === '/v1/betaAppReviewSubmissions' && has.submit.length) return { status: 422, text: JSON.stringify({ errors: [{ detail: has.submit.shift() }] }) };
    if (p.includes('/relationships/beta') || p.includes('/relationships/builds')) if (has.groupsRefuse-- > 0) return { status: 404, text: '{}' };
    return { status: 204, text: '' };
  };
  return { apple: new Apple({ call, sleep: async s => { slept.push(s); }, say: s => said.push(s), now: () => NOW }), calls, said, slept, has };
}
const changes = f => f.calls.filter(c => c.method !== 'GET').map(c => `${c.method} ${c.path}`);

test('the clock is New York\'s, on the yyMMddHHmm scale', () => {
  assert.equal(clockNumber(NOW), CLOCK);
  assert.equal(clockNumber(new Date('2027-01-01T05:07:00Z')), 2701010007);
});

test('the next number is above the clock and above everything at Apple', () => {
  assert.equal(nextNumber(NOW, [2612272053, 7]), CLOCK);
  assert.equal(nextNumber(NOW, []), CLOCK);
  assert.equal(nextNumber(NOW, [CLOCK]), CLOCK + 1); // a rerun in the same minute
  assert.equal(nextNumber(NOW, [2612281159]), 2612281160); // a Mac whose clock is ahead
  assert.throws(() => nextNumber(NOW, [99999999999]), /not on the yyMMddHHmm scale/);
});

test('uploads in flight count', async () => {
  const f = fake({ uploads: ['2612281145'] });
  assert.deepEqual(await prepare(f.apple, { version: '1.1.0' }), { build: 2612281146, team: 'ABCDE12345' });
  assert.deepEqual(changes(f), []);
});

test('a number on a later page counts', async () => {
  assert.equal((await prepare(fake({ secondPage: true, uploads: ['2612281145'] }).apple, { version: '1.1.0' })).build, 2612281146);
});

test('versions compare as numbers', () => {
  assert.ok(compareVersions('1.10.0', '1.9.9') > 0);
  assert.equal(compareVersions('1.1', '1.1.0'), 0);
});

test('a closed version is named, with what to do', () => {
  const out = [{ version: '1.1.0', state: 'READY_FOR_DISTRIBUTION' }, { version: '1.0', state: 'REPLACED_WITH_NEW_VERSION' }];
  assert.match(closedVersion('1.1.0', out), /Raise MARKETING_VERSION/);
  assert.match(closedVersion('1.0.5', out), /1\.1\.0 is approved or out/);
  assert.equal(closedVersion('1.2.0', out), '');
  assert.match(closedVersion('1.2.0', [{ version: '1.2.0', state: 'PENDING_DEVELOPER_RELEASE' }]), /closed/);
  assert.equal(closedVersion('1.2.0', [{ version: '1.2.0', state: 'IN_REVIEW' }]), '');
});

test('main merged into dev without a new version stops before the archive', async () => {
  const f = fake({ versions: [['1.1.0', 'READY_FOR_DISTRIBUTION']] });
  await assert.rejects(prepare(f.apple, { version: '1.1.0' }), /in the same push as the merge of main into dev/);
});

test('an App Store build needs its version open', async () => {
  await assert.rejects(prepare(fake({ versions: [['1.0.1', 'PREPARE_FOR_SUBMISSION']] }).apple, { version: '1.1.0', store: true }), /no iOS version 1\.1\.0/);
  await assert.rejects(prepare(fake({ versions: [['1.1.0', 'WAITING_FOR_REVIEW']] }).apple, { version: '1.1.0', store: true }), /WAITING_FOR_REVIEW/);
});

test('a refused key is said as such, and is never green', async () => {
  await assert.rejects(prepare(fake({ status: 401 }).apple, { version: '1.1.0' }), /key was refused/);
  await assert.rejects(prepare(fake({ status: 403 }).apple, { version: '1.1.0' }), /Admin role/);
});

test('a read is tried again, a change never', async () => {
  const f = fake({ stumbles: 2 });
  assert.equal(await f.apple.app(), 'app');
  f.has.stumbles = 1;
  await assert.rejects(f.apple.ask('POST', '/v1/x', {}), /503/);
});

test('the number is checked again right before the upload', async () => {
  await assert.rejects(free(fake({ uploads: [String(CLOCK)] }).apple, CLOCK), /was taken/);
  await assert.rejects(free(fake({ uploads: ['2612281140'] }).apple, CLOCK), /would not be the newest/);
  await free(fake().apple, CLOCK);
  // Signing reserved this build's own upload; a number in use, or a newer one reserved, still stops it.
  await free(fake({ uploads: [String(CLOCK)], uploadState: 'AWAITING_UPLOAD' }).apple, CLOCK);
  await assert.rejects(free(fake({ uploads: [String(CLOCK)], uploadState: 'PROCESSING' }).apple, CLOCK), /was taken/);
  await assert.rejects(free(fake({ uploads: ['2612281140'], uploadState: 'AWAITING_UPLOAD' }).apple, CLOCK), /would not be the newest/);
});

test('testers: notes, review, then the public group', async () => {
  const f = fake({ groupsRefuse: 3 });
  assert.equal(await testers(f.apple, CLOCK, 'A line.'), 'done');
  assert.equal(f.calls.find(c => c.path.endsWith('/loc')).body.data.attributes.whatsNew, 'A line.');
  const did = changes(f);
  assert.ok(did.indexOf('POST /v1/betaAppReviewSubmissions') < did.findIndex(c => c.includes('/relationships/')));
  assert.ok(!f.calls.some(c => c.path.includes('/in/')), 'the internal group needs no call');
});

test('testers: a build already approved goes straight to the group', async () => {
  const f = fake({ states: ['VALID'], reviews: ['APPROVED'] });
  await testers(f.apple, CLOCK, 'A line.');
  assert.ok(!changes(f).includes('POST /v1/betaAppReviewSubmissions'));
});

test('testers: waits behind an earlier build, and gives way to a newer one', async () => {
  const busy = 'Another build is already in beta review.';
  const f = fake({ submit: [busy, busy], reviews: ['', '', '', 'APPROVED'] });
  assert.equal(await testers(f.apple, CLOCK, 'A line.'), 'done');
  assert.equal(await testers(fake({ submit: [busy], valid: ['2612281140'], reviews: [''] }).apple, CLOCK, 'A line.'), 'newer');
  // One that is only being uploaded may still fail: it takes nobody's place.
  assert.equal(await testers(fake({ submit: [busy], uploads: ['2612281140'], reviews: ['', '', 'APPROVED'] }).apple, CLOCK, 'A line.'), 'done');
});

test('testers: the wait ends, red, and says how to go on', async () => {
  const f = fake({ reviews: ['WAITING_FOR_REVIEW'] });
  await assert.rejects(testers(f.apple, CLOCK, 'A line.'), /Re-run the failed job/);
  assert.ok(f.slept.filter(s => s === 60).length <= 61);
  await assert.rejects(testers(fake({ reviews: ['REJECTED'] }).apple, CLOCK, 'A line.'), /rejected/);
  await assert.rejects(testers(fake({ states: ['INVALID'] }).apple, CLOCK, 'A line.'), /INVALID/);
});

test('testers: Apple\'s limits on the text', async () => {
  await assert.rejects(testers(fake().apple, CLOCK, ''), /0 characters/);
  await assert.rejects(testers(fake().apple, CLOCK, 'x'.repeat(4001)), /4001/);
});

test('attach puts the build on the version and does nothing else', async () => {
  const f = fake();
  await attach(f.apple, CLOCK, '1.1.0');
  assert.deepEqual(changes(f), ['PATCH /v1/appStoreVersions/v1.1.0/relationships/build']);
  await assert.rejects(attach(fake({ buildVersion: '1.0' }).apple, CLOCK, '1.1.0'), /not 1\.1\.0/);
  await assert.rejects(attach(fake({ attached: '5' }).apple, CLOCK, '1.1.0'), /shows build 5/);
});

test('no code of the pipeline can submit to App Review or release', () => {
  for (const file of ['../tf-apple.mjs', '../tf-ship.sh', '../tf-key.sh', './tf_rules.py', './tf_record.py', '../../.github/workflows/testflight.yml']) {
    const text = fs.readFileSync(new URL(file, import.meta.url), 'utf8');
    assert.doesNotMatch(text, /\/v1\/reviewSubmission|appStoreVersionSubmission|appStoreVersionReleaseRequest|PhasedRelease|releaseType/, file);
  }
});
