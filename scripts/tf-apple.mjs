// The pipeline's calls to App Store Connect (.github/workflows/testflight.yml; docs/development.md,
// "TestFlight"). Only the steps that hold the key run it.
//
//   node scripts/tf-apple.mjs prepare         before the archive: the version is open, the next build
//                                             number, the team (masked). Needs VERSION, and STORE=true
//                                             for an App Store build. Sets BUILD and TEAM for the job's
//                                             next steps, and the output build
//   node scripts/tf-apple.mjs free <build>    right before the upload: nobody took the number
//   node scripts/tf-apple.mjs attach <build>  App Store: puts the build on the open version VERSION
//   node scripts/tf-apple.mjs testers <build> What to Test (WHATS_NEW), Beta App Review, both groups
//
// There is no call here that submits a version to App Review or releases one, and none may be added:
// the owner does both in App Store Connect. The log is public: no team, key, issuer, tester or group
// member is ever printed. Needs ASC_KEY_ID, ASC_ISS and ASC_KEY (the key's file; scripts/lib/asc.mjs).
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';
import { call as ascCall } from './lib/asc.mjs';

export const BUNDLE_ID = 'dev.abrahamgonzalez.plainbrowser';
export const PUBLIC_GROUP = 'Public Beta'; // external; the internal group takes every build by itself

// A version in one of these takes no more builds, and neither does any lower one.
const CLOSED = new Set(['ACCEPTED', 'PENDING_APPLE_RELEASE', 'PENDING_DEVELOPER_RELEASE', 'PROCESSING_FOR_DISTRIBUTION',
  'READY_FOR_DISTRIBUTION', 'READY_FOR_SALE', 'REPLACED_WITH_NEW_VERSION', 'REMOVED_FROM_SALE', 'DEVELOPER_REMOVED_FROM_SALE']);
// A build can be put on a version only in one of these.
const EDITABLE = new Set(['PREPARE_FOR_SUBMISSION', 'DEVELOPER_REJECTED', 'REJECTED', 'METADATA_REJECTED', 'INVALID_BINARY']);

export class Stop extends Error {}
// How to go on with a build that is already uploaded. Re-running the App Store job would build again.
const goOn = number => process.env.STORE === 'true'
  ? `Finish it on the owner's Mac: scripts/testflight.sh <notes-file> --skip-upload --build ${number} --app-store`
  : 'Re-run the failed job to go on';
const q = o => Object.entries(o).map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');

export class Apple {
  constructor({ call = ascCall, sleep = s => new Promise(r => setTimeout(r, s * 1000)), say = console.log, now = () => new Date() } = {}) {
    Object.assign(this, { call, sleep, say, now });
  }

  // One call's JSON. A read is tried again when Apple stumbles; a change never is, so nothing happens twice.
  async ask(method, path, body) {
    let res;
    for (let i = 0; ; i++) {
      try { res = await this.call(method, path, body); } catch { res = { status: 0, text: '' }; }
      const stumbled = res.status === 0 || res.status === 429 || res.status >= 500;
      if (method !== 'GET' || !stumbled || i === 4) break;
      await this.sleep(10 * (i + 1));
    }
    if (res.status >= 200 && res.status < 300) return res.text ? JSON.parse(res.text) : {};
    let words = '';
    try { words = JSON.parse(res.text).errors.map(e => e.detail || e.title).join('; '); } catch { /* not JSON */ }
    if (res.status === 401) words = 'the App Store Connect key was refused (wrong, or revoked): make a new one and run scripts/tf-secrets-setup.sh';
    if (res.status === 403) words = `the key may not do this; it needs the Admin role, and Apple's agreements must be signed. ${words}`;
    const e = new Stop(`${method} ${path.split('?')[0]}: ${res.status || 'no answer'} ${words}`.trim());
    e.status = res.status;
    throw e;
  }

  // Every page of a list.
  async all(path) {
    const data = [];
    for (let i = 0; path; i++) {
      if (i === 50) throw new Stop(`${path.split('?')[0]}: too many pages`);
      const d = await this.ask('GET', path);
      data.push(...d.data);
      path = d.links?.next ? d.links.next.replace(/^https:\/\/api\.appstoreconnect\.apple\.com/, '') : '';
    }
    return data;
  }

  async app() {
    const d = await this.ask('GET', `/v1/apps?${q({ 'filter[bundleId]': BUNDLE_ID, 'fields[apps]': 'bundleId' })}`);
    const app = d.data.find(a => a.attributes.bundleId === BUNDLE_ID);
    if (!app) throw new Stop('this key sees no app with Plain\'s bundle id');
    return app.id;
  }

  async team() {
    const d = await this.ask('GET', `/v1/bundleIds?${q({ 'filter[identifier]': BUNDLE_ID, 'fields[bundleIds]': 'identifier,seedId', limit: 200 })}`);
    const id = d.data.find(b => b.attributes.identifier === BUNDLE_ID)?.attributes.seedId;
    if (!/^[A-Z0-9]{10}$/.test(id ?? '')) throw new Stop('Apple did not name the team of Plain\'s bundle id');
    return id;
  }

  // Every build number Apple has, those still being uploaded or processed included. `mine`: a number
  // whose own reservation does not count. Signing (xcodebuild -exportArchive) reserves the upload it
  // expects, so before the upload Apple already lists this build, as AWAITING_UPLOAD.
  async numbers(app, mine) {
    const [builds, uploads] = [
      await this.all(`/v1/builds?${q({ 'filter[app]': app, sort: '-uploadedDate', 'fields[builds]': 'version', limit: 200 })}`),
      await this.all(`/v1/apps/${app}/buildUploads?${q({ 'fields[buildUploads]': 'cfBundleVersion,state', limit: 200 })}`),
    ];
    const reserved = a => Number(a.cfBundleVersion) === mine && a.state?.state === 'AWAITING_UPLOAD';
    return [...builds.map(b => b.attributes.version), ...uploads.map(b => b.attributes).filter(a => !reserved(a)).map(a => a.cfBundleVersion)]
      .filter(v => /^\d+$/.test(v ?? '')).map(Number);
  }

  async versions(app) {
    const d = await this.all(`/v1/apps/${app}/appStoreVersions?${q({ 'filter[platform]': 'IOS', 'fields[appStoreVersions]': 'versionString,appVersionState', limit: 50 })}`);
    return d.map(v => ({ id: v.id, version: v.attributes.versionString, state: v.attributes.appVersionState }));
  }

  async build(app, number) {
    const d = await this.ask('GET', `/v1/builds?${q({ 'filter[app]': app, 'filter[version]': number, 'fields[builds]': 'processingState', limit: 1 })}`);
    return d.data[0] && { id: d.data[0].id, state: d.data[0].attributes.processingState };
  }

  // A newer build of the same version that Apple has finished with: it can take this one's place.
  async newerThan(app, id, number) {
    const version = (await this.ask('GET', `/v1/builds/${id}/preReleaseVersion?${q({ 'fields[preReleaseVersions]': 'version' })}`)).data?.attributes?.version;
    const d = await this.ask('GET', `/v1/builds?${q({ 'filter[app]': app, 'filter[preReleaseVersion.version]': version, 'filter[processingState]': 'VALID',
      'filter[expired]': false, sort: '-uploadedDate', 'fields[builds]': 'version', limit: 20 })}`);
    return d.data.map(b => Number(b.attributes.version)).find(n => n > number);
  }

  async processed(app, number, minutes = 45) {
    let shown = '';
    for (let i = 0; i <= minutes * 2; i++) {
      const b = await this.build(app, number);
      const state = b?.state ?? 'not there yet';
      if (state !== shown) this.say(`processing: ${shown = state}`);
      if (state === 'VALID') return b.id;
      if (state === 'INVALID' || state === 'FAILED') throw new Stop(`Apple says build ${number} is ${state}; the account's email has the reason`);
      await this.sleep(30);
    }
    throw new Stop(`Apple was still working on build ${number} after ${minutes} minutes. It is uploaded. ${goOn(number)}`);
  }

  async reviewState(id) {
    try {
      return (await this.ask('GET', `/v1/builds/${id}/betaAppReviewSubmission?${q({ 'fields[betaAppReviewSubmissions]': 'betaReviewState' })}`)).data?.attributes?.betaReviewState ?? '';
    } catch (e) { if (e.status === 404) return ''; throw e; }
  }
}

export function compareVersions(a, b) {
  const [x, y] = [a, b].map(v => v.split('.').map(Number));
  for (let i = 0; i < 3; i++) if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) - (y[i] ?? 0);
  return 0;
}

// The time in New York as yyMMddHHmm, the scale every build uses.
export function clockNumber(now) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-US', { timeZone: 'America/New_York', hourCycle: 'h23', year: '2-digit',
    month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit' }).formatToParts(now).map(x => [x.type, x.value]));
  return Number(p.year + p.month + p.day + p.hour + p.minute);
}

// Higher than the clock and than every number Apple has. Ten digits always: the help's `since`
// compares on that scale, so a stray longer number stops the run instead of starting a new scale.
export function nextNumber(now, taken) {
  const n = Math.max(clockNumber(now), ...taken.map(v => v + 1));
  if (String(n).length !== 10) throw new Stop(`the next build number would be ${n}, which is not on the yyMMddHHmm scale`);
  return n;
}

// Why Apple would refuse a build of this version, or nothing.
export function closedVersion(version, versions) {
  const closed = versions.filter(v => CLOSED.has(v.state)).sort((a, b) => compareVersions(b.version, a.version))[0];
  if (!closed || compareVersions(version, closed.version) > 0) return '';
  return `Version ${version} is closed: ${closed.version} is approved or out in the App Store, and Apple takes no build of it or of a lower one. `
    + 'Raise MARKETING_VERSION in project.yml, in the same push as the merge of main into dev';
}

export async function prepare(apple, { version, store }) {
  const app = await apple.app();
  const versions = await apple.versions(app);
  const closed = closedVersion(version, versions);
  if (closed) throw new Stop(closed);
  if (store) openVersion(versions, version);
  const build = nextNumber(apple.now(), await apple.numbers(app));
  return { build, team: await apple.team() };
}

function openVersion(versions, version) {
  const v = versions.find(x => x.version === version);
  if (!v) throw new Stop(`App Store Connect has no iOS version ${version}. Make it there, or rename the open one, then re-run`);
  if (!EDITABLE.has(v.state)) throw new Stop(`App Store version ${version} is ${v.state}: its build can change only before submission or after a rejection`);
  return v;
}

export async function free(apple, number) {
  const taken = await apple.numbers(await apple.app(), number);
  if (taken.includes(number)) throw new Stop(`build number ${number} was taken while this build was made. Nothing was uploaded: re-run all jobs`);
  const top = Math.max(...taken, 0);
  if (top < number) return;
  throw new Stop(`build ${top} was uploaded while ${number} was made, so ${number} would not be the newest. Nothing was uploaded: re-run all jobs`);
}

export async function attach(apple, number, version) {
  const app = await apple.app();
  const id = await apple.processed(app, number);
  const its = (await apple.ask('GET', `/v1/builds/${id}/preReleaseVersion?${q({ 'fields[preReleaseVersions]': 'version' })}`)).data?.attributes?.version;
  if (its !== version) throw new Stop(`build ${number} is version ${its}, not ${version}; it was not put on the App Store version`);
  const target = openVersion(await apple.versions(app), version);
  await apple.ask('PATCH', `/v1/appStoreVersions/${target.id}/relationships/build`, { data: { type: 'builds', id } });
  const now = (await apple.ask('GET', `/v1/appStoreVersions/${target.id}/build?${q({ 'fields[builds]': 'version' })}`)).data?.attributes?.version;
  if (String(now) !== String(number)) throw new Stop(`App Store version ${version} shows build ${now ?? 'none'}, not ${number}`);
  apple.say(`App Store version ${version} now has build ${number}. It is NOT submitted: the owner does that in App Store Connect`);
}

export async function testers(apple, number, notes, reviewMinutes = 60) {
  if (!notes?.trim() || notes.length > 4000) throw new Stop(`What to Test has ${notes?.length ?? 0} characters; Apple takes 1 to 4000`);
  const app = await apple.app();
  const id = await apple.processed(app, number);
  const locs = (await apple.ask('GET', `/v1/builds/${id}/betaBuildLocalizations?${q({ 'fields[betaBuildLocalizations]': 'locale' })}`)).data;
  if (!locs.length) {
    await apple.ask('POST', '/v1/betaBuildLocalizations', { data: { type: 'betaBuildLocalizations', attributes: { locale: 'en-US', whatsNew: notes },
      relationships: { build: { data: { type: 'builds', id } } } } });
  }
  for (const l of locs) {
    await apple.ask('PATCH', `/v1/betaBuildLocalizations/${l.id}`, { data: { type: 'betaBuildLocalizations', id: l.id, attributes: { whatsNew: notes } } });
  }
  apple.say('What to Test is set');

  const groups = (await apple.ask('GET', `/v1/betaGroups?${q({ 'filter[app]': app, 'fields[betaGroups]': 'name,isInternalGroup,hasAccessToAllBuilds', limit: 50 })}`)).data;
  const internal = groups.filter(g => g.attributes.isInternalGroup);
  const outside = groups.find(g => !g.attributes.isInternalGroup && g.attributes.name === PUBLIC_GROUP);
  if (!internal.length || !outside) throw new Stop(`App Store Connect must have an internal group and the external group "${PUBLIC_GROUP}"`);
  for (const g of internal.filter(x => !x.attributes.hasAccessToAllBuilds)) await add(apple, g.id, id, number);
  apple.say('the internal group has it');

  let state = await apple.reviewState(id);
  let asked = Boolean(state);
  let shown = '';
  for (let i = 0; state !== 'APPROVED'; i++) {
    if (state === 'REJECTED') throw new Stop(`Beta App Review rejected build ${number}`);
    if (i > reviewMinutes) {
      throw new Stop(`${asked ? 'Beta App Review has not approved' : 'an earlier build is still in Beta App Review, before'} build ${number} after ${reviewMinutes} minutes. `
        + `Internal testers have it. ${goOn(number)}`);
    }
    if (!asked) {
      try {
        await apple.ask('POST', '/v1/betaAppReviewSubmissions', { data: { type: 'betaAppReviewSubmissions', relationships: { build: { data: { type: 'builds', id } } } } });
        asked = true;
        apple.say('sent to Beta App Review');
      } catch (e) {
        // Apple reviews one build of a version at a time.
        if (!/already in beta review|another build/i.test(e.message)) throw e;
        const newer = await apple.newerThan(app, id, number);
        if (newer) {
          apple.say(`::warning::Build ${number} stays with the internal testers: build ${newer} of the same version is newer and goes to the public group by its own run`);
          return 'newer';
        }
      }
    }
    state = await apple.reviewState(id);
    if (state !== shown) apple.say(`beta review: ${(shown = state) || 'waiting for the build before'}`);
    if (state !== 'APPROVED') await apple.sleep(60);
  }
  await add(apple, outside.id, id, number);
  apple.say(`build ${number} is with both groups`);
  return 'done';
}

// Apple can take minutes to accept an approved build here, and one side may answer 404 for long.
async function add(apple, group, id, number) {
  let last = '';
  for (let i = 0; i < 14; i++) {
    for (const [path, type, other] of [[`/v1/builds/${id}/relationships/betaGroups`, 'betaGroups', group], [`/v1/betaGroups/${group}/relationships/builds`, 'builds', id]]) {
      try { await apple.ask('POST', path, { data: [{ type, id: other }] }); return; } catch (e) {
        if (e.status === 401 || e.status === 403) throw e;
        last = e.message;
      }
    }
    await apple.sleep(30);
  }
  throw new Stop(`Apple did not take build ${number} into a group (${last}). ${goOn(number)}`);
}


async function main([what, number]) {
  const apple = new Apple();
  const { VERSION: version, STORE, WHATS_NEW } = process.env;
  const store = STORE === 'true';
  if (what !== 'prepare' && !/^\d{10}$/.test(number ?? '')) throw new Stop(`"${number}" is not a build number`);
  if (what === 'prepare') {
    const got = await prepare(apple, { version, store });
    console.log(`::add-mask::${got.team}`); // before anything could print it
    // Both are checked: ten digits, and ten letters and digits.
    fs.appendFileSync(process.env.GITHUB_ENV, `BUILD=${got.build}\nTEAM=${got.team}\n`);
    fs.appendFileSync(process.env.GITHUB_OUTPUT, `build=${got.build}\n`);
    console.log(`the next build is ${version} (${got.build})`);
  } else if (what === 'free') await free(apple, Number(number));
  else if (what === 'attach') await attach(apple, Number(number), version);
  else if (what === 'testers') await testers(apple, Number(number), WHATS_NEW);
  else throw new Stop('usage: tf-apple.mjs prepare | free <build> | attach <build> | testers <build>');
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  main(process.argv.slice(2)).catch(e => {
    console.log(`::error::${(e instanceof Stop ? e.message : `tf-apple.mjs: ${e.message}`).replaceAll('%', '%25').replaceAll(/[\r\n]+/g, ' ')}`);
    process.exit(1);
  });
}
