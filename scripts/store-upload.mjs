// Uploads the framed App Store screenshots (scripts/store-shots.sh) to the App Store version's
// en-US localization, replacing what each set held, in the order of scripts/store-shots.json.
//
//   node scripts/store-upload.mjs <framed dir> [iphone,ipad,duo,creative] [--dry-run]
//
// iphone -> screenshot set APP_IPHONE_67 (the 6.9" display, 1320x2868)
// ipad   -> screenshot set APP_IPAD_PRO_3GEN_129 (13", 2064x2752)
// duo    -> Asset Library placements APP_SCREENSHOT / IPHONE_DUO_PROFILE (inner, 2853x2007); the
//           classic screenshot sets have no Duo type.
// creative -> <dir>/creative/header.png and search.png (scripts/store-creative.swift), as Asset
//           Library creative assets in the version's PRODUCT_PAGE_HEADER_ASSET and
//           APP_STORE_SEARCH_RESULTS_ASSET placements (group DEFAULT_PROFILE, one each). Not in
//           the default list: pass it by name. Only the files present are replaced.
// Needs ASC_KEY_ID, ASC_ISS (scripts/local.env) and STORE_APP_ID (default: TESTFLIGHT_APP_ID).
// Never touches builds, TestFlight or the submission. docs/app-store-submission.md, "Screenshots".
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { call } from './lib/asc.mjs';

const [dir, which = 'iphone,ipad,duo', flag] = process.argv.slice(2);
if (!dir) { console.error('usage: store-upload.mjs <framed dir> [iphone,ipad,duo] [--dry-run]'); process.exit(2); }
const dryRun = flag === '--dry-run';
const appId = process.env.STORE_APP_ID || process.env.TESTFLIGHT_APP_ID;
const order = JSON.parse(fs.readFileSync(new URL('./store-shots.json', import.meta.url))).shots.map(s => s.id);

async function api(method, p, body) {
  const r = await call(method, p, body);
  if (r.status >= 300) throw new Error(`${method} ${p}: ${r.status} ${r.text.slice(0, 600)}`);
  return r.text ? JSON.parse(r.text) : {};
}

// The editable version and its en-US localization.
const versions = await api('GET', `/v1/apps/${appId}/appStoreVersions?filter[platform]=IOS&filter[appStoreState]=PREPARE_FOR_SUBMISSION,DEVELOPER_REJECTED,REJECTED,METADATA_REJECTED`);
const version = versions.data[0];
if (!version) throw new Error('no editable App Store version');
const locs = await api('GET', `/v1/appStoreVersions/${version.id}/appStoreVersionLocalizations`);
const loc = locs.data.find(l => l.attributes.locale === 'en-US');
console.log(`version ${version.attributes.versionString}, localization ${loc.id}`);

function files(key) {
  const d = path.join(dir, key);
  return order.map(id => path.join(d, `${id}.png`)).filter(f => fs.existsSync(f));
}

// Reserve, PUT the bytes the way uploadOperations say, then commit with the checksum.
async function put(operations, bytes) {
  for (const op of operations) {
    const headers = Object.fromEntries((op.requestHeaders || []).map(h => [h.name, h.value]));
    const res = await fetch(op.url, { method: op.method, headers, body: bytes.subarray(op.offset, op.offset + op.length) });
    if (!res.ok) throw new Error(`upload part: ${res.status}`);
  }
}

async function uploadSet(displayType, list) {
  const sets = await api('GET', `/v1/appStoreVersionLocalizations/${loc.id}/appScreenshotSets?filter[screenshotDisplayType]=${displayType}`);
  let set = sets.data[0];
  if (dryRun) { console.log(`${displayType}: would upload ${list.length}`); return; }
  if (!set) {
    set = (await api('POST', '/v1/appScreenshotSets', { data: { type: 'appScreenshotSets', attributes: { screenshotDisplayType: displayType },
      relationships: { appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: loc.id } } } } })).data;
  }
  const old = await api('GET', `/v1/appScreenshotSets/${set.id}/appScreenshots?limit=50`);
  for (const s of old.data) await api('DELETE', `/v1/appScreenshots/${s.id}`);
  const ids = [];
  for (const file of list) {
    const bytes = fs.readFileSync(file);
    const shot = (await api('POST', '/v1/appScreenshots', { data: { type: 'appScreenshots',
      attributes: { fileName: path.basename(file), fileSize: bytes.length },
      relationships: { appScreenshotSet: { data: { type: 'appScreenshotSets', id: set.id } } } } })).data;
    await put(shot.attributes.uploadOperations, bytes);
    await api('PATCH', `/v1/appScreenshots/${shot.id}`, { data: { type: 'appScreenshots', id: shot.id,
      attributes: { uploaded: true, sourceFileChecksum: crypto.createHash('md5').update(bytes).digest('hex') } } });
    ids.push(shot.id);
    console.log(`${displayType}: ${path.basename(file)}`);
  }
  await api('PATCH', `/v1/appScreenshotSets/${set.id}/relationships/appScreenshots`, { data: ids.map(id => ({ type: 'appScreenshots', id })) });
}

async function uploadDuo(list) {
  const group = 'IPHONE_DUO_PROFILE';
  // Placements can't be listed by themselves: read them through the library's images. The
  // library also mirrors the classic sets' screenshots (other groups), which stay.
  const library = await api('GET', `/v1/appAssetLibraries/${appId}/images?include=placements&limit=200&limit[placements]=50`);
  // Only this version's: a released version's page shows its own placements of the same images.
  const placed = [];
  for (const p of (library.included || []).filter(p => p.type === 'appAssetLibraryPlacements'
    && p.attributes.placementGroup === group && p.attributes.placementType === 'APP_SCREENSHOT')) {
    const full = await api('GET', `/v1/appAssetLibraryPlacements/${p.id}?include=appStoreVersionLocalization`);
    if (full.data.relationships?.appStoreVersionLocalization?.data?.id === loc.id) placed.push(p);
  }
  if (dryRun) { console.log(`${group}: would upload ${list.length} (now ${placed.length})`); return; }
  for (const p of placed) await api('DELETE', `/v1/appAssetLibraryPlacements/${p.id}`);
  // Images nothing else uses go to the library's archive (reference names must stay unique).
  const ids0 = new Set(placed.map(p => p.id));
  for (const image of library.data || []) {
    const uses = (image.relationships?.placements?.data || []).map(p => p.id);
    if (uses.length && uses.every(id => ids0.has(id))) await api('PATCH', `/v1/appAssetLibraryImages/${image.id}`, { data: { type: 'appAssetLibraryImages', id: image.id, attributes: { archived: true } } }).catch(() => {});
  }
  const stamp = new Date().toISOString().slice(0, 16).replace(/[-:T]/g, '');
  const ids = [];
  for (const file of list) {
    const bytes = fs.readFileSync(file);
    const image = (await api('POST', '/v1/appAssetLibraryImages', { data: { type: 'appAssetLibraryImages',
      attributes: { category: 'APP_SCREENSHOTS_AND_PREVIEWS', fileName: path.basename(file), fileSize: bytes.length, referenceName: `Duo ${path.basename(file, '.png')} ${stamp}` },
      relationships: { assetLibrary: { data: { type: 'appAssetLibraries', id: appId } } } } })).data;
    await put(image.attributes.uploadOperations, bytes);
    await api('PATCH', `/v1/appAssetLibraryImages/${image.id}`, { data: { type: 'appAssetLibraryImages', id: image.id, attributes: { uploaded: true } } });
    const placement = (await api('POST', '/v1/appAssetLibraryPlacements', { data: { type: 'appAssetLibraryPlacements',
      attributes: { placementType: 'APP_SCREENSHOT', placementGroup: group },
      relationships: { image: { data: { type: 'appAssetLibraryImages', id: image.id } },
        appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: loc.id } } } } })).data;
    ids.push(placement.id);
    console.log(`${group}: ${path.basename(file)}`);
  }
  await api('POST', '/v1/appAssetLibraryPlacementOrderingRequests', { data: { type: 'appAssetLibraryPlacementOrderingRequests',
    attributes: { placementGroup: group },
    relationships: { orderedPlacements: { data: ids.map(id => ({ type: 'appAssetLibraryPlacements', id })) },
      appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: loc.id } } } } });
}

// The header and the search results asset: one placement each, replaced; the old image archived
// (approved) or deleted (never submitted).
// Placements are reviewed with the version (submitted by the owner, never here).
async function uploadCreative() {
  const wanted = [['PRODUCT_PAGE_HEADER_ASSET', 'header.png'], ['APP_STORE_SEARCH_RESULTS_ASSET', 'search.png']]
    .map(([type, name]) => [type, path.join(dir, 'creative', name)]).filter(([, f]) => fs.existsSync(f));
  if (!wanted.length) { console.log(`creative: no header.png or search.png in ${dir}/creative`); return; }
  const library = await api('GET', `/v1/appAssetLibraries/${appId}/images?include=placements&limit=200&limit[placements]=50`);
  const stamp = new Date().toISOString().slice(0, 16).replace(/[-:T]/g, '');
  for (const [type, file] of wanted) {
    // Only this version's placement: a custom product page or a test may hold its own.
    const placed = [];
    for (const p of (library.included || []).filter(p => p.type === 'appAssetLibraryPlacements' && p.attributes.placementType === type)) {
      const full = await api('GET', `/v1/appAssetLibraryPlacements/${p.id}?include=appStoreVersionLocalization`);
      if (full.data.relationships?.appStoreVersionLocalization?.data?.id === loc.id) placed.push(p);
    }
    if (dryRun) { console.log(`${type}: would upload ${path.basename(file)} (now ${placed.length})`); continue; }
    for (const p of placed) await api('DELETE', `/v1/appAssetLibraryPlacements/${p.id}`);
    // The replaced image, if nothing else uses it: Apple archives only an approved asset, and
    // deletes only one never submitted, so it is archived or deleted by its state.
    const gone = new Set(placed.map(p => p.id));
    for (const image of library.data || []) {
      const uses = (image.relationships?.placements?.data || []).map(p => p.id);
      if (!uses.some(id => gone.has(id)) || !uses.every(id => gone.has(id))) continue;
      if (image.attributes.state === 'APPROVED') {
        await api('PATCH', `/v1/appAssetLibraryImages/${image.id}`, { data: { type: 'appAssetLibraryImages', id: image.id, attributes: { archived: true } } });
      } else if (image.attributes.state === 'PREPARE_FOR_SUBMISSION') {
        await api('DELETE', `/v1/appAssetLibraryImages/${image.id}`);
      }
    }
    const bytes = fs.readFileSync(file);
    const image = (await api('POST', '/v1/appAssetLibraryImages', { data: { type: 'appAssetLibraryImages',
      attributes: { category: 'CREATIVE_ASSETS', fileName: path.basename(file), fileSize: bytes.length, referenceName: `Plain ${path.basename(file, '.png')} ${stamp}` },
      relationships: { assetLibrary: { data: { type: 'appAssetLibraries', id: appId } } } } })).data;
    await put(image.attributes.uploadOperations, bytes);
    await api('PATCH', `/v1/appAssetLibraryImages/${image.id}`, { data: { type: 'appAssetLibraryImages', id: image.id, attributes: { uploaded: true } } });
    const placement = (await api('POST', '/v1/appAssetLibraryPlacements', { data: { type: 'appAssetLibraryPlacements',
      attributes: { placementType: type, placementGroup: 'DEFAULT_PROFILE' },
      relationships: { image: { data: { type: 'appAssetLibraryImages', id: image.id } },
        appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: loc.id } } } } })).data;
    console.log(`${type}: ${path.basename(file)} (image ${image.id}, placement ${placement.id})`);
  }
}

for (const key of which.split(',')) {
  if (key === 'creative') { await uploadCreative(); continue; }
  const list = files(key);
  if (!list.length) { console.log(`${key}: no framed shots in ${dir}/${key}`); continue; }
  if (key === 'iphone') await uploadSet('APP_IPHONE_67', list);
  else if (key === 'ipad') await uploadSet('APP_IPAD_PRO_3GEN_129', list);
  else if (key === 'duo') await uploadDuo(list);
}
