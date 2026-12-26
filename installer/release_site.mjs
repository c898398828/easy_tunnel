// Render the homepage and channel pages from the published manifests. No npm dependencies.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const template = readFileSync(new URL('./templates/release_index.html', import.meta.url), 'utf8');
export const channels = {stable: '稳定版', rc: '候选版', beta: '测试版'};
export const prefix = channel => channel === 'stable' ? '' : 'channels/' + channel + '/';
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
export const repo = 'c898398828/easy_tunnel';
export const host = 'https://tunnel.0uu0.xyz';

export function parse(version) {
  const match = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-(rc|beta)\.(0|[1-9]\d*))?$/.exec(version);
  if (!match || match[0] !== version) throw Error('Unsupported version: ' + version);
  const channel = match[4] || 'stable';
  const order = [...match.slice(1,4), {beta:0,rc:1,stable:2}[channel], match[5] || 0].map(Number);
  if (!order.every(Number.isSafeInteger)) throw Error('Invalid version number');
  return {channel, order};
}

export function compare(a,b) {
  const x = parse(a).order, y = parse(b).order;
  for (let i = 0; i < x.length; i++) if (x[i] !== y[i]) return x[i] - y[i];
  return 0;
}

// This specific historical release was marked prerelease without a suffix.
export function legacy(m) {
  return m?.channel === 'rc' && m.version === '1.2.0' &&
    m.downloads?.['windows-x64']?.sha256 === '795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676';
}

export function validate(m, channel, base = host) {
  const v = m.version;
  const name = 'EasyTunnel-Setup-v' + v + '.exe';
  const d = m.downloads?.['windows-x64'];
  if (new URL(base).origin !== base || !base.startsWith('https://') ||
      !Object.hasOwn(channels,channel) || m.channel !== channel ||
      (parse(v).channel !== channel && !legacy(m)) || (legacy(m) && channel !== 'rc') ||
      m.tag !== 'v'+v || !Number.isFinite(Date.parse(m.publishedAt)) ||
      !d || d.fileName !== name || d.url !== base+'/releases/v'+v+'/'+name ||
      !Number.isSafeInteger(d.size) || d.size < 1024 || !/^[a-f0-9]{64}$/.test(d.sha256) ||
      ![base+'/changelog/'+v+'.md', base+'/releases/v'+v+'/CHANGELOG.md'].includes(m.releaseNotesUrl) ||
      (m.buildNumber != null && !/^(0|[1-9]\d*)$/.test(m.buildNumber))) {
    throw Error('Invalid '+channel+' manifest');
  }
  return m;
}

export function render(m, catalog, base = host) {
  validate(m,m.channel,base);
  const d = m.downloads['windows-x64'];
  const links = Object.entries(channels).map(([key,label]) => {
    const record = catalog[key];
    if (!record) return '<span class="channel-missing">'+label+' · 暂未发布</span>';
    validate(record,key,base);
    const current = key === m.channel ? ' aria-current="page"' : '';
    return '<a href="/'+prefix(key)+'index.html"'+current+'>'+label+
      ' <span class="mono">v'+record.version+'</span></a>';
  });
  const size = n => (n/1048576).toFixed(2);
  const deps = [];
  const dependencyMetadata = {};
  for (const key of ['cloudflared','ngrok']) {
    const dep = m.dependencies?.[key];
    if (!dep || ![base+'/bin/',base+'/releases/'+m.tag+'/bin/'].some(p => dep.url === p+key+'.exe')
      || !/^[a-f0-9]{64}$/.test(dep.sha256) || !Number.isSafeInteger(dep.size) || dep.size < 1024) continue;
    dependencyMetadata[key] = dep;
    deps.push('<li><a href="'+dep.url+'">'+key+'.exe</a> · '+size(dep.size)+' MB · <code>'+dep.sha256+'</code></li>');
  }
  const values = {
    VERSION:m.version, BUILD_NUMBER:m.buildNumber ?? '—', CHANNEL_LABEL:channels[m.channel], CHANNEL_LINKS:links.join(''),
    PUBLISHED_AT:new Date(m.publishedAt).toISOString().replace('.000Z','Z'),
    INSTALLER_NAME:d.fileName, INSTALLER_URL:d.url, INSTALLER_SIZE:size(d.size), INSTALLER_BYTES:d.size,
    INSTALLER_SHA256:d.sha256, GITHUB_URL:'https://github.com/'+repo+'/releases/download/'+m.tag+'/'+d.fileName,
    CHANGELOG_URL:m.releaseNotesUrl, BASE_URL:base, PREFIX:prefix(m.channel),
    DEPENDENCIES:deps.length ? '<ul class="dep-list">'+deps.join('')+'</ul>' : '',
    MANIFEST_KEY:prefix(m.channel)+'latest.json', MANIFEST_URL:'/'+prefix(m.channel)+'latest.json',
    HEALTH_KEY:prefix(m.channel)+'health.txt',
    INSTALLER_URL_JSON:JSON.stringify(d.url),
    GITHUB_URL_JSON:JSON.stringify('https://github.com/'+repo+'/releases/download/'+m.tag+'/'+d.fileName),
    CHANGELOG_URL_JSON:JSON.stringify(m.releaseNotesUrl), BASE_URL_JSON:JSON.stringify(base),
    MANIFEST_URL_JSON:JSON.stringify(base+'/'+prefix(m.channel)+'latest.json'),
    HEALTH_URL_JSON:JSON.stringify(base+'/'+prefix(m.channel)+'health.txt'),
    RELEASE_SUMS_URL_JSON:JSON.stringify(base+'/releases/'+m.tag+'/SHA256SUMS.txt'),
    DEPENDENCY_SUMS_URL_JSON:JSON.stringify(Object.keys(dependencyMetadata).length ?
      new URL('SHA256SUMS.txt', Object.values(dependencyMetadata)[0].url).href : ''),
    DEPENDENCIES_JSON:JSON.stringify(dependencyMetadata),
  };
  return template.replace(/__([A-Z0-9_]+)__/g, (_,key) => {
    if (!Object.hasOwn(values,key)) throw Error('Unknown template field: '+key);
    return values[key];
  });
}

export function homepage(catalog) {
  if (catalog.stable) return catalog.stable;
  return Object.values(catalog).sort((a,b)=>compare(b.version,a.version))[0];
}
