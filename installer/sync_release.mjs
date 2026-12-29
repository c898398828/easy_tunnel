// Publish only files from a public GitHub Release. Never build or execute an installer here.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { channels, compare, homepage, host, legacy, parse, prefix, render, repo, sha256, validate } from './release_site.mjs';

const json = data => Buffer.from(JSON.stringify(data, null, 2)+'\n');
const text = value => Buffer.from(value,'utf8');
const manifestKey = channel => prefix(channel)+'latest.json';
const github = 'https://github.com/'+repo+'/releases/download/';

export function publicVerificationUrl(key, body, url = host+'/'+key) {
  const target = new URL(url);
  target.searchParams.set('sha256', sha256(body));
  target.searchParams.set('verify', randomUUID());
  return target.href;
}

function assertStoredTarget(store, target) {
  const current = store.read(target.objectKey);
  if (!current || !current.body.equals(target.body)) {
    throw Error('Origin content mismatch: '+target.objectKey);
  }
}

export async function publishTargets(store, targets) {
  const prepared = targets.map(target => {
    if (typeof target.objectKey !== 'string' ||
        target.objectKey.includes('\\') ||
        target.objectKey.split('/').some(part => !part || part === '.' || part === '..') ||
        typeof target.immutable !== 'boolean' || !Buffer.isBuffer(target.body)) {
      throw Error('Invalid publication target');
    }
    const body = Buffer.from(target.body);
    if ((target.size != null && target.size !== body.length) ||
        (target.sha256 != null && target.sha256 !== sha256(body))) {
      throw Error('Publication input changed: '+target.objectKey);
    }
    return {...target, body};
  });
  const immutable = prepared.filter(target => target.immutable);
  const mutable = prepared.filter(target => !target.immutable);
  const existing = new Map();
  for (const target of immutable) {
    const previous = store.read(target.objectKey);
    if (previous && !previous.body.equals(target.body)) {
      throw Error('Immutable object differs: '+target.objectKey);
    }
    existing.set(target.objectKey, previous);
  }
  for (const target of immutable) {
    if (!existing.get(target.objectKey)) {
      try {
        store.put(target.objectKey, target.body, null, true);
      } catch (error) {
        if (!error.conflict) throw error;
      }
    }
    assertStoredTarget(store, target);
  }
  for (const target of immutable) {
    await store.verify(target.objectKey, target.body, target.url);
  }
  for (const target of mutable) {
    const previous = store.read(target.objectKey);
    if (!previous?.body.equals(target.body)) {
      store.put(target.objectKey, target.body, previous);
    }
    assertStoredTarget(store, target);
  }
  if (mutable.length) {
    for (const target of prepared) {
      await store.verify(target.objectKey, target.body, target.url);
    }
  }
}

async function download(url, maxBytes, extraHeaders) {
  const headers = {'User-Agent':'EasyTunnel-Release-Sync', ...(extraHeaders || {})};
  if (new URL(url).origin === 'https://api.github.com' && process.env.GH_TOKEN) {
    headers.Authorization = 'Bearer '+process.env.GH_TOKEN;
  }
  const response = await fetch(url,{headers,signal:AbortSignal.timeout(120000),cache:'no-store'});
  if (!response.ok) throw Error('HTTP '+response.status+' fetching '+url);
  const parts = [];
  let bytes = 0;
  for await (const part of response.body) {
    bytes += part.length;
    if (bytes > maxBytes) throw Error('Response too large: '+url);
    parts.push(part);
  }
  return Buffer.concat(parts);
}

export async function fromGitHub(tag, get = download) {
  if (!tag?.startsWith('v')) throw Error('Expected a release tag');
  const version = tag.slice(1);
  let {channel} = parse(version);
  const release = JSON.parse(await get('https://api.github.com/repos/'+repo+'/releases/tags/'+tag, 2097152));
  if (release.tag_name !== tag || release.draft !== false || !release.published_at)
    throw Error('Release is not published: '+tag);
  const name = 'EasyTunnel-Setup-'+tag+'.exe';
  const one = file => {
    const matches = release.assets.filter(a => a.name === file);
    if (matches.length > 1) throw Error('Duplicate asset: '+file);
    return matches[0];
  };
  const installer = one(name);
  if (installer?.state !== 'uploaded') throw Error('Published installer missing: '+name);
  const url = github+tag+'/'+name;
  const bytes = await get(url, 256*1024*1024);
  if (bytes.length < 1024 || bytes.length !== installer.size || bytes[0] !== 0x4d || bytes[1] !== 0x5a)
    throw Error('Invalid Windows installer or length');
  const hash = sha256(bytes);
  if (installer.digest && installer.digest !== 'sha256:'+hash) throw Error('GitHub digest mismatch');
  let sums = text(hash+' *'+name+'\n');
  const checksum = one('SHA256SUMS.txt');
  if (checksum) {
    if (checksum.state !== 'uploaded') throw Error('Incomplete SHA256SUMS.txt');
    sums = await get(github+tag+'/SHA256SUMS.txt', 131072);
    const rows = sums.toString('utf8').replace(/^\uFEFF/,'').split(/\r?\n/)
      .map(line=>/^([a-f0-9]{64})\s+\*?(.+?)\s*$/i.exec(line)).filter(row=>row?.[2] === name);
    if (rows.length !== 1 || rows[0][1].toLowerCase() !== hash) throw Error('SHA256SUMS.txt mismatch');
  } else if (!installer.digest) throw Error('No trusted checksum on GitHub');
  const root = 'releases/'+tag+'/';
  const manifest = {
    schemaVersion:1, version, tag, channel, publishedAt:release.published_at,
    releaseNotesUrl:host+'/'+root+'CHANGELOG.md',
    downloads:{'windows-x64':{fileName:name,url:host+'/'+root+name,size:bytes.length,sha256:hash}},
    mirrors:[url]
  };
  if (tag === 'v1.2.0' && release.prerelease) {
    manifest.channel = channel = 'rc';
    if (!legacy(manifest)) throw Error('Unexpected legacy installer');
  }
  if (release.prerelease !== (channel !== 'stable')) throw Error('GitHub prerelease status and tag differ');
  validate(manifest,channel);
  const cleanBody = cleanNotesBody(release.body);
  const hasBulletsOrSections = value => /^[-*]\s+/m.test(value) || /^##\s+/m.test(value);
  const autoOnly = !cleanBody || (!hasBulletsOrSections(cleanBody) && /full\s+changelog/i.test(String(release.body || '')));
  let notes = text(cleanBody || '# Easy Tunnel '+tag+'\n\n'+
    'https://github.com/'+repo+'/releases/tag/'+tag);
  if (autoOnly) {
    const notesUrl = 'https://api.github.com/repos/'+repo+'/contents/docs/releases/'+tag+'.md?ref=main';
    try {
      const repoNotes = (await get(notesUrl, 2097152, {Accept:'application/vnd.github.raw'})).toString('utf8').replace(/\r\n/g,'\n');
      const cleanedRepo = cleanNotesBody(repoNotes);
      if (cleanedRepo && (hasBulletsOrSections(cleanedRepo) || !/full\s+changelog/i.test(cleanedRepo))) {
        notes = text(cleanedRepo+'\n');
      }
    } catch {
      // Keep the GitHub release body fallback when repository notes are unavailable.
    }
  }
  return {manifest, bytes, sums, notes};
}

function cleanNotesBody(raw) {
  return String(raw || '')
    .split(/\r?\n/)
    .filter(line => !/^\s*(?:[-*]\s+)?\**\s*Full Changelog\s*\**:/i.test(line))
    .join('\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

const types = {exe:'application/octet-stream',json:'application/json; charset=utf-8',
  html:'text/html; charset=utf-8',txt:'text/plain; charset=utf-8',md:'text/markdown; charset=utf-8'};

// The AWS CLI signs requests. Credentials are supplied only through the job environment.
export function r2(directory) {
  const endpoint = 'https://088cbcbbdfd882e0dc9aa68cde040ad2.r2.cloudflarestorage.com';
  const bucket = 'easy-tunnel-r2';
  if (!process.env.AWS_ACCESS_KEY_ID || !process.env.AWS_SECRET_ACCESS_KEY)
    throw Error('Set R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY in GitHub Actions secrets.');
  const file = join(directory,'object');
  function request(operation,key,...args) {
    try {
      const result = execFileSync('aws',['s3api',operation,'--bucket',bucket,'--key',key,
        '--endpoint-url',endpoint,'--region','auto','--output','json','--no-cli-pager',...args],
        {encoding:'utf8',stdio:['ignore','pipe','pipe'],timeout:180000,
          env:{...process.env,AWS_REQUEST_CHECKSUM_CALCULATION:'when_required',
            AWS_RESPONSE_CHECKSUM_VALIDATION:'when_required',AWS_EC2_METADATA_DISABLED:'true'}});
      return JSON.parse(result);
    } catch (error) {
      if (operation === 'get-object' && /\((NoSuchKey|404)\)/.test(error.stderr)) return null;
      if (/\((PreconditionFailed|ConditionalRequestConflict|412|409)\)/.test(error.stderr)) {
        throw Object.assign(Error('Concurrent change: '+key),{conflict:true});
      }
      throw Error('R2 '+operation+' failed for '+key);
    }
  }
  return {
    read(key) {
      const result = request('get-object',key,file);
      if (!result) return null;
      if (!result.ETag) throw Error('Missing ETag for '+key);
      return {body:readFileSync(file),etag:result.ETag};
    },
    put(key,body,previous,immutable=false) {
      writeFileSync(file,body);
      const type = types[key.split('.').at(-1)];
      const args = ['--body',file,'--content-type',type,'--cache-control',
        immutable ? 'public, max-age=31536000, immutable' : 'no-store, max-age=0, must-revalidate'];
      if (key.endsWith('.exe')) args.push('--content-disposition','attachment; filename="'+key.split('/').at(-1)+'"');
      args.push(...(previous ? ['--if-match', previous.etag] : ['--if-none-match','*']));
      request('put-object',key,...args);
    },
    async verify(key,body,url) {
      for (let attempt=0; ; attempt++) {
        try {
          const remote = await download(publicVerificationUrl(key,body,url),body.length+1048576);
          if (!remote.equals(body)) throw Error('Public content mismatch: /'+key);
          return;
        } catch (error) {
          if (attempt === 4) throw error;
          await delay(2000 * (attempt+1));
        }
      }
    }
  };
}

function readChannel(store, channel) {
  const entry = store.read(manifestKey(channel));
  if (!entry) return {entry};
  const data = JSON.parse(entry.body);
  // Never advertise the known legacy RC as stable, even before a stable exists.
  if (channel === 'stable' && legacy(data)) return {entry};
  return {entry,manifest:validate(data,channel)};
}

function readCatalog(store) {
  const catalog = {};
  for (const channel of Object.keys(channels)) {
    const {manifest} = readChannel(store,channel);
    if (manifest) catalog[channel] = manifest;
  }
  return catalog;
}

// Re-read all channel pointers after obtaining each page's ETag. A competing
// writer cannot replace a newer page using an earlier snapshot.
function refreshPage(store,key,channel) {
  for (let attempt=0; attempt<4; attempt++) {
    const previous = store.read(key);
    const catalog = readCatalog(store);
    const selected = channel ? catalog[channel] : homepage(catalog);
    if (!selected) throw Error('Missing page source: '+key);
    const body = text(render(selected,catalog));
    if (previous?.body.equals(body)) return body;
    try {
      store.put(key,body,previous);
      return body;
    } catch (error) {
      if (!error.conflict || attempt===3) throw error;
    }
  }
}

function refreshHealth(store, channel) {
  const key = prefix(channel)+'health.txt';
  for (let attempt=0; attempt<4; attempt++) {
    const previous = store.read(key);
    const {manifest} = readChannel(store,channel);
    if (!manifest) throw Error('Missing health source: '+key);
    const body = text('EasyTunnel OK\nversion='+manifest.version+'\nchannel='+channel+'\n');
    if (previous?.body.equals(body)) return body;
    try {
      store.put(key,body,previous);
      return body;
    } catch (error) {
      if (!error.conflict || attempt===3) throw error;
    }
  }
}

function readMirrorDependencies(store) {
  const sums = store.read('bin/SHA256SUMS.txt');
  if (!sums) return null;
  const hashes = {};
  for (const line of sums.body.toString('utf8').replace(/^﻿/,'').split(/\r?\n/)) {
    const m = /^([a-f0-9]{64})\s+\*?(cloudflared|ngrok)\.exe\s*$/i.exec(line);
    if (m) hashes[m[2].toLowerCase()] = m[1].toLowerCase();
  }
  const dependencies = {};
  for (const key of ['cloudflared', 'ngrok']) {
    const expected = hashes[key];
    if (!expected) continue;
    const entry = store.read('bin/'+key+'.exe');
    if (!entry || !entry.body || entry.body.length < 1024) continue;
    if (sha256(entry.body) !== expected) continue;
    dependencies[key] = {url: host+'/bin/'+key+'.exe', size: entry.body.length, sha256: expected};
  }
  return Object.keys(dependencies).length ? dependencies : null;
}

export async function publish(store,{manifest,bytes,sums,notes}) {
  const {tag,version,channel} = manifest;
  const nextManifest = {...manifest, downloads: manifest.downloads};
  const mirrorDependencies = readMirrorDependencies(store);
  if (mirrorDependencies) nextManifest.dependencies = mirrorDependencies;
  else delete nextManifest.dependencies;
  validate(nextManifest,channel);
  const {entry,manifest:prior} = readChannel(store,channel);
  if (prior && compare(prior.version,version)>0) throw Error('Refusing channel downgrade to '+tag);
  const d = nextManifest.downloads['windows-x64'];
  if (bytes.length!==d.size || sha256(bytes)!==d.sha256 || (prior?.tag === tag && prior.downloads['windows-x64'].sha256 !== d.sha256))
    throw Error('Installer changed for '+tag);
  const root = 'releases/'+tag+'/';
  const immutable = [
    {objectKey:root+d.fileName, body:bytes, immutable:true},
    {objectKey:root+'SHA256SUMS.txt', body:sums, immutable:true},
    {objectKey:root+'CHANGELOG.md', body:notes, immutable:true},
    {objectKey:'changelog/'+version+'.md', body:notes, immutable:true}
  ];
  const objects = immutable.filter(target => target.objectKey.startsWith(root))
    .map(target => ({objectKey:target.objectKey, size:target.body.length, sha256:sha256(target.body)}))
    .sort((left,right) => left.objectKey.localeCompare(right.objectKey));
  const versionManifest = {schemaVersion:1,version,tag,channel,objects};
  if (manifest.buildNumber != null) versionManifest.buildNumber = manifest.buildNumber;
  immutable.push({objectKey:root+'release.json', body:json(versionManifest), immutable:true});
  await publishTargets(store,immutable);
  // Only promote a release after the exact public installer and checksum pass.
  const key = manifestKey(channel);
  const body = json(nextManifest);
  if (!entry?.body.equals(body)) store.put(key,body,entry);
  const all = readCatalog(store);
  const pages = new Map();
  for (const c of Object.keys(all)) {
    const health = refreshHealth(store,c);
    await store.verify(prefix(c)+'health.txt',health);
  }
  for (const c of ['rc','beta']) {
    if (!all[c]) continue;
    const path = prefix(c)+'index.html';
    pages.set(path,refreshPage(store,path,c));
  }
  const home = refreshPage(store,'index.html');
  await store.verify(key,body);
  for (const [path,page] of pages) await store.verify(path,page);
  await store.verify('index.html',home);
  await store.verify('',home);
  for (const target of immutable) {
    assertStoredTarget(store,target);
    await store.verify(target.objectKey,target.body);
  }
  console.log('Published and verified '+tag+' ('+channel+') at '+host+'/index.html');
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const dir = mkdtempSync(join(tmpdir(),'easy-tunnel-r2-'));
  try {
    const store = r2(dir);
    const release = await fromGitHub(process.env.RELEASE_TAG);
    await publish(store,release);
  } finally {
    rmSync(dir,{recursive:true,force:true});
  }
}
