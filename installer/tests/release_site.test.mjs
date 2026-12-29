import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { fromGitHub, publish } from '../sync_release.mjs';
import { compare, host, parse, render, sha256, validate } from '../release_site.mjs';

function fixture(version, change = {}) {
  const tag = 'v'+version;
  const name = 'EasyTunnel-Setup-'+tag+'.exe';
  const bytes = Buffer.alloc(2048);
  bytes.write('MZ'+tag);
  const checksum = sha256(bytes);
  const metadata = {
    tag_name:tag, prerelease:version.includes('-'), draft:false, published_at:'2026-12-24T01:02:03Z',
    body:'Release notes', assets:[
      {name, size:bytes.length, state:'uploaded', digest:'sha256:'+checksum},
      {name:'SHA256SUMS.txt', state:'uploaded'}
    ]
  };
  const sums = Buffer.from(checksum+' *'+name+'\n');
  const f = {metadata,bytes,sums,...change};
  return fromGitHub(tag,async url=>{
    if (url.endsWith('/tags/'+tag)) return Buffer.from(JSON.stringify(f.metadata));
    if (url.endsWith('/'+name)) return f.bytes;
    if (url.endsWith('/SHA256SUMS.txt')) return f.sums;
    throw Error('Unexpected static asset '+url);
  });
}

function bucket() {
  const objects = new Map();
  return {
    objects, writes:[], checks:[],
    read(key) { return objects.get(key) ?? null; },
    put(key,body,previous) {
      assert.equal(previous?.etag, objects.get(key)?.etag);
      this.writes.push(key);
      objects.set(key,{body,etag:sha256(body)});
    },
    body(key) { return objects.get(key).body.toString(); },
    async verify(key,body) {
      this.checks.push(key);
      assert.deepEqual(this.read(key||'index.html').body,body);
    }
  };
}

test('numeric order and supported suffixes',()=>{
  assert.ok(compare('2.0.0-rc.10','2.0.0-rc.9')>0);
  assert.ok(compare('2.0.0','2.0.0-rc.10')>0);
  assert.ok(compare('2.0.0-beta.1','2.0.0-rc.1')<0);
  assert.equal(parse('2.0.0-beta.0').channel,'beta');
  assert.equal(parse('2.0.0-rc.0').channel,'rc');
  for (const v of ['2.0.0-beta.00','1.0.0/../foo','v1.0.0','1.0.0\n','1.0.0-alpha.1']) {
    assert.throws(()=>parse(v));
  }
});

test('draft, channel mismatch and missing assets never publish',async()=>{
  const metadata = {tag_name:'v2.0.0',draft:true,published_at:'2026-12-24T01:02:03Z',assets:[]};
  await assert.rejects(fixture('2.0.0',{metadata}),/not published/);
  metadata.draft = false;
  await assert.rejects(fixture('2.0.0',{metadata}),/missing/);
  const release = await fixture('2.0.0');
  metadata.assets = [{name:'EasyTunnel-Setup-v2.0.0.exe',state:'uploaded',size:2048,
    digest:'sha256:'+sha256(release.bytes)}];
  metadata.prerelease = true;
  await assert.rejects(fixture('2.0.0',{metadata}),/prerelease/);
  metadata.prerelease = false;
  assert.deepEqual((await fixture('2.0.0',{metadata})).sums,release.sums);
  delete metadata.assets[0].digest;
  await assert.rejects(fixture('2.0.0',{metadata}),/No trusted checksum/);
});

test('corrupt installer, wrong and duplicate checksum files rejected',async()=>{
  const release = await fixture('2.1.0');
  release.bytes[128]++;
  await assert.rejects(fixture('2.1.0',{bytes:release.bytes}),/digest mismatch/);
  await assert.rejects(fixture('2.1.0',{sums:Buffer.from('wrong')}),/SHA256SUMS/);
  await assert.rejects(fixture('2.1.0',{sums:Buffer.concat([release.sums,release.sums])}),/SHA256SUMS/);
});

test('only the exact historical prerelease can omit the rc suffix',async()=>{
  const m = (await fixture('1.2.0')).manifest;
  m.channel = 'rc';
  assert.throws(()=>validate(m,'rc'));
  m.downloads['windows-x64'].sha256 = '795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676';
  validate(m,'rc');
  assert.throws(()=>validate(m,'stable'));
  const s = bucket();
  s.put('latest.json',Buffer.from(JSON.stringify(m)),null);
  await publish(s,await fixture('1.2.1-rc.1'));
  assert.match(s.body('index.html'),/候选版.*1\.2\.1-rc\.1/);
  assert.match(s.body('index.html'),/稳定版 · 暂未发布/);
  assert.equal(JSON.parse(s.body('latest.json')).version,'1.2.0');
});

test('homepage with three channels; stable and public dependencies remain untouched',async()=>{
  const s = bucket();
  await publish(s,await fixture('2.0.0'));
  const original = s.read('latest.json');
  await publish(s,await fixture('2.1.0-rc.1'));
  await publish(s,await fixture('2.2.0-beta.3'));
  assert.equal(s.read('latest.json'),original);
  assert.equal(s.writes.some(path=>path.startsWith('bin/')),false);
  for (const [path,v] of [['','2.0.0'],['channels/rc/','2.1.0-rc.1'],['channels/beta/','2.2.0-beta.3']]) {
    const html = s.body(path+'index.html');
    for (const other of ['2.0.0','2.1.0-rc.1','2.2.0-beta.3']) assert.ok(html.includes('v'+other+'</span></a>'));
    const m = JSON.parse(s.body(path+'latest.json'));
    assert.equal(m.version,v);
    assert.ok(html.includes('href="/'+path+'latest.json"'));
    assert.ok(html.includes('id="dl-btn" href="'+m.downloads['windows-x64'].url+'"'));
    assert.ok(html.includes(m.downloads['windows-x64'].sha256));
    assert.doesNotMatch(html,/__[A-Z0-9_]+__/);
    for (const script of html.matchAll(/<script>([\s\S]*?)<\/script>/g)) new vm.Script(script[1]);
  }
  assert.ok(s.checks.includes(''));
  assert.ok(s.checks.includes('index.html'));
});

test('no stable yet: show newest prerelease and label it explicitly',async()=>{
  const s = bucket();
  await publish(s,await fixture('2.0.0-beta.1'));
  await publish(s,await fixture('2.0.0-rc.2'));
  assert.equal(s.read('latest.json'),null);
  assert.ok(s.body('index.html').includes('href="/channels/rc/latest.json"'));
  assert.ok(s.body('index.html').includes('<title>Easy Tunnel</title>'));
  assert.doesNotMatch(s.body('index.html'),/<title>[^<]*v\d/);
});

test('failed public checksum does not advance a channel or the homepage',async()=>{
  const s = bucket();
  await publish(s, await fixture('2.0.0'));
  const home = s.read('index.html'), manifest = s.read('latest.json');
  s.verify = async key=>{ if(key.endsWith('.exe')) throw Error('cache mismatch'); };
  await assert.rejects(publish(s, await fixture('2.0.1')),/cache mismatch/);
  assert.equal(s.read('latest.json'),manifest);
  assert.equal(s.read('index.html'),home);
});

test('an older release cannot roll back the current channel',async()=>{
  const s = bucket();
  await publish(s,await fixture('2.1.0-rc.10'));
  const before = s.writes.length;
  await assert.rejects(publish(s,await fixture('2.1.0-rc.9')),/downgrade/);
  assert.equal(s.writes.length,before);
});

test('same release can repair a missing page without replacing immutable binaries',async()=>{
  const s = bucket(), release = await fixture('2.2.3');
  await publish(s,release);
  const before = s.writes.length;
  await publish(s,release);
  assert.equal(s.writes.length,before);
  s.objects.delete('index.html');
  await publish(s,release);
  assert.deepEqual(s.writes.slice(before),['index.html']);
  const key = 'releases/v2.2.3/EasyTunnel-Setup-v2.2.3.exe';
  s.objects.set(key,{body:Buffer.from('changed')});
  await assert.rejects(publish(s,release),/Immutable/);
});

test('a concurrent change of homepage causes a fresh catalog read',async()=>{
  const s = bucket();
  const stable = (await fixture('1.9.0')).manifest;
  const put = s.put.bind(s);
  let raced = false;
  s.put = (key,...args)=>{
    if(key === 'index.html' && !raced) {
      raced = true;
      put('latest.json',Buffer.from(JSON.stringify(stable)),null);
      throw Object.assign(Error('conflict'),{conflict:true});
    }
    put(key,...args);
  };
  await publish(s,await fixture('2.0.0-beta.1'));
  assert.ok(s.body('index.html').includes('id="dl-btn" href="'+stable.downloads['windows-x64'].url+'"'));
  assert.ok(s.body('index.html').includes('v2.0.0-beta.1</span></a>'));
});

test('untrusted URLs and release fields cannot add script to template',async()=>{
  const {manifest} = await fixture('2.3.4');
  manifest.mirrors = ["javascript:alert(1)"];
  assert.ok(!render(manifest,{stable:manifest}).includes('javascript:alert'));
  manifest.downloads['windows-x64'].url = host+"/bad'url";
  assert.throws(()=>render(manifest,{stable:manifest}));
});

test('local package build has no upload path',()=>{
  for(const f of ['build_installer.ps1','build_installer.bat']) {
    const source = readFileSync(new URL('../'+f,import.meta.url),'utf8');
    assert.doesNotMatch(source,/R2_ACCESS|AWS_SECRET|sync_release|publish_release/);
  }
});

test('origin readback failure leaves channel metadata unchanged',async()=>{
  const s = bucket();
  const read = s.read.bind(s);
  s.read = key => {
    const entry = read(key);
    if (entry && key.endsWith('.exe')) {
      const body = Buffer.from(entry.body);
      body[body.length-1] ^= 1;
      return {...entry,body};
    }
    return entry;
  };
  await assert.rejects(publish(s,await fixture('2.0.0-rc.0')),/Origin content mismatch/);
  assert.equal(read('channels/rc/latest.json'),null);
  assert.equal(read('index.html'),null);
});

for (const corrupt of [false,true]) {
  test('immutable concurrent creation verifies the winning bytes corrupt='+corrupt,async()=>{
    const s = bucket();
    const put = s.put.bind(s);
    let raced = false;
    s.put = (key,body,previous,immutable) => {
      if (key.endsWith('.exe') && !raced) {
        raced = true;
        assert.equal(immutable,true);
        const winner = Buffer.from(body);
        if (corrupt) winner[winner.length-1] ^= 1;
        s.objects.set(key,{body:winner,etag:sha256(winner)});
        throw Object.assign(Error('Concurrent creation'),{conflict:true});
      }
      return put(key,body,previous,immutable);
    };
    const operation = publish(s,await fixture('2.0.0-beta.0'));
    if (corrupt) {
      await assert.rejects(operation,/Origin content mismatch/);
      assert.equal(s.read('channels/beta/latest.json'),null);
    } else {
      await operation;
      assert.equal(JSON.parse(s.body('channels/beta/latest.json')).version,'2.0.0-beta.0');
    }
    assert.equal(raced,true);
  });
}

test('version notes and metadata remain immutable across repeated synchronization',async()=>{
  const s = bucket();
  const release = await fixture('2.0.0-rc.1');
  await publish(s,release);
  assert.equal(s.body('channels/rc/health.txt'),'EasyTunnel OK\nversion=2.0.0-rc.1\nchannel=rc\n');
  assert.equal(s.body('releases/v2.0.0-rc.1/CHANGELOG.md'),'Release notes');
  assert.equal(JSON.parse(s.body('releases/v2.0.0-rc.1/release.json')).version,'2.0.0-rc.1');
  const before = s.writes.length;
  await assert.rejects(publish(s,{...release,notes:Buffer.from('changed notes')}),/Immutable/);
  assert.equal(s.writes.length,before);
});

test('verified R2 bin mirror dependencies are advertised on manifest and page',async()=>{
  const s = bucket();
  const cloud = Buffer.alloc(4096, 1);
  const ngrok = Buffer.alloc(2048, 2);
  s.put('bin/cloudflared.exe',cloud,null);
  s.put('bin/ngrok.exe',ngrok,null);
  s.put('bin/SHA256SUMS.txt',Buffer.from(sha256(cloud)+' *cloudflared.exe\n'+sha256(ngrok)+' *ngrok.exe\n'),null);
  s.writes.length = 0;
  await publish(s,await fixture('2.5.0'));
  assert.equal(s.writes.some(path=>path.startsWith('bin/')),false,'bin mirror files must not be re-uploaded');
  const m = JSON.parse(s.body('latest.json'));
  assert.deepEqual(m.dependencies.cloudflared,{url:host+'/bin/cloudflared.exe',size:cloud.length,sha256:sha256(cloud)});
  assert.deepEqual(m.dependencies.ngrok,{url:host+'/bin/ngrok.exe',size:ngrok.length,sha256:sha256(ngrok)});
  const html = s.body('index.html');
  const depBlock = html.slice(html.indexOf('id="dep-content"'),html.indexOf('id="dep-note"'));
  assert.ok(depBlock.includes('href="'+host+'/bin/cloudflared.exe"'),'dep-content must contain cloudflared link');
  assert.ok(depBlock.includes('href="'+host+'/bin/ngrok.exe"'),'dep-content must contain ngrok link');
  assert.ok(depBlock.includes(sha256(cloud)));
});

test('unverified or mismatched bin mirror binaries are not advertised',async()=>{
  const s = bucket();
  const cloud = Buffer.alloc(4096, 3);
  s.put('bin/cloudflared.exe',Buffer.alloc(4096, 4),null);
  s.put('bin/ngrok.exe',cloud,null);
  s.put('bin/SHA256SUMS.txt',Buffer.from(sha256(Buffer.alloc(4096, 5))+' *cloudflared.exe\n'+sha256(cloud)+' *ngrok.exe\n'),null);
  await publish(s,await fixture('2.5.1'));
  const m = JSON.parse(s.body('latest.json'));
  assert.equal(m.dependencies?.cloudflared,undefined);
  assert.deepEqual(m.dependencies?.ngrok,{url:host+'/bin/ngrok.exe',size:cloud.length,sha256:sha256(cloud)});
  const html = s.body('index.html');
  const depBlock = html.slice(html.indexOf('id="dep-content"'),html.indexOf('id="dep-note"'));
  assert.ok(!depBlock.includes('/bin/cloudflared.exe"'),'corrupt cloudflared must not be linked');
  assert.ok(depBlock.includes('href="'+host+'/bin/ngrok.exe"'));
});

test('auto-generated Full Changelog-only bodies use curated repository release notes',async()=>{
  const curated = '# Easy Tunnel v2.6.0\n\n汇总 1.3 系列产品更新。\n\n## v2.6.0\n- 全新产品功能体验\n';
  const baseFixture = await fixture('2.6.0');
  const d = baseFixture.manifest.downloads['windows-x64'];
  const mkMeta = (tagName, body) => ({
    tag_name:tagName, prerelease:false, draft:false, published_at:'2026-12-29T01:02:03Z', body,
    assets:[
      {name:'EasyTunnel-Setup-'+tagName+'.exe', size:d.size, state:'uploaded', digest:'sha256:'+d.sha256},
      {name:'SHA256SUMS.txt', state:'uploaded'}
    ]
  });
  const notesOut = [];
  const metadata = mkMeta('v2.6.0', '**Full Changelog**: https://github.com/c898398828/easy_tunnel/compare/v2.5.1...v2.6.0');
  const result = await fromGitHub('v2.6.0',async url=>{
    if (url.endsWith('/tags/v2.6.0')) return Buffer.from(JSON.stringify(metadata));
    if (url.endsWith('/EasyTunnel-Setup-v2.6.0.exe')) return baseFixture.bytes;
    if (url.endsWith('/SHA256SUMS.txt')) return baseFixture.sums;
    if (url.includes('/contents/docs/releases/v2.6.0.md')) {
      notesOut.push(url);
      return Buffer.from(curated,'utf8');
    }
    throw Error('Unexpected URL '+url);
  });
  assert.equal(result.notes.toString('utf8'),curated);
  assert.ok(notesOut.length === 1 && notesOut[0].startsWith('https://api.github.com/repos/c898398828/easy_tunnel/contents/docs/releases/v2.6.0.md'));

  const body2 = '# Easy Tunnel v2.6.1\n\n## 更新\n- 功能改进\n\n**Full Changelog**: https://example/compare\n';
  const metadata2 = mkMeta('v2.6.1', body2);
  const sums2 = Buffer.from(d.sha256+' *EasyTunnel-Setup-v2.6.1.exe\n');
  const result2 = await fromGitHub('v2.6.1',async url=>{
    if (url.endsWith('/tags/v2.6.1')) return Buffer.from(JSON.stringify(metadata2));
    if (url.endsWith('/EasyTunnel-Setup-v2.6.1.exe')) return baseFixture.bytes;
    if (url.endsWith('/SHA256SUMS.txt')) return sums2;
    throw Error('Unexpected fetch '+url);
  });
  assert.ok(!result2.notes.toString('utf8').includes('Full Changelog'));
  assert.ok(result2.notes.toString('utf8').includes('- 功能改进'));
});

function fakeNotesDom() {
  const elements = {};
  const escapeHtml = s => String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
  function make(tag) {
    return {
      tagName:tag, className:'', hidden:false, children:[], _text:'', onclick:null, _attrs:{},
      set textContent(v) { this._text = String(v); this.children = []; },
      get textContent() { return this._text + this.children.map(c=>c.textContent).join(''); },
      appendChild(c) { this.children.push(c); return c; },
      setAttribute(k,v) { this._attrs[k] = String(v); },
      getAttribute(k) { return Object.hasOwn(this._attrs,k) ? this._attrs[k] : null; },
      get outerHTML() {
        const cls = this.className ? ' class="'+this.className+'"' : '';
        const hid = this.hidden ? ' hidden=""' : '';
        return '<'+this.tagName+cls+hid+'>'+escapeHtml(this._text)+this.children.map(c=>c.outerHTML).join('')+'</'+this.tagName+'>';
      }
    };
  }
  const summary = make('p');
  summary.hidden = true;
  elements['release-summary'] = summary;
  elements['note-list'] = make('ul');
  return {
    elements,
    document: {
      getElementById: id => elements[id] || null,
      createElement: tag => make(tag),
    }
  };
}

function treeNodes(root, cls) {
  const out = [];
  const walk = el => {
    if (typeof el.className === 'string' && el.className.split(/\s+/).includes(cls)) out.push(el);
    for (const c of el.children || []) walk(c);
  };
  walk(root);
  return out;
}
test('website loadChangelog renders collapsible version tree showing latest 3 versions collapsed by default',async()=>{
  const html = readFileSync(new URL('../templates/release_index.html', import.meta.url),'utf8');
  const start = html.indexOf('function loadChangelog(');
  assert.ok(start > 0,'loadChangelog must exist');
  const endMarker = html.indexOf('/* ==================== 实时预览窗口',start);
  const nextFn = html.indexOf('\n    function ',start+10);
  const blockEnd = endMarker > start && (nextFn < 0 || endMarker < nextFn) ? endMarker : nextFn;
  const src = html.slice(start,blockEnd);

  const md = [
    '# Easy Tunnel v1.3.4（稳定版）',
    '',
    '本页汇总 **Easy Tunnel** `1.3` 系列产品功能更新。',
    '',
    '## v1.3.4',
    '- 更新退出先释放托盘再关闭，不再闪退回滚。',
    '- 文件占用自动等待重试。',
    '',
    '## v1.3.3',
    '- 安装升级后自动刷新系统图标显示。',
    '- 官网离线引擎镜像可直接下载。',
    '',
    '## v1.3.2',
    '- 支持在软件内直接下载更新并一键安装重启。',
    '- 升级失败自动恢复原版本并保留配置。',
    '',
    '## v1.3.1',
    '- 英文系统下快捷方式不再出现乱码问号。',
    '',
    '## v1.3.0',
    '- 支持 Cloudflare 与 ngrok 双引擎多隧道同时运行。',
    '- 自动发现 Docker 容器与映射端口。',
    '',
    '**Full Changelog**: https://github.com/c898398828/easy_tunnel/compare/v1.3.3...v1.3.4',
  ].join('\n');

  const {document,elements} = fakeNotesDom();
  await vm.runInNewContext(src+'\nloadChangelog();',{
    document, location:{protocol:'https:'}, DATA:{version:'1.3.4', channelLabel:'稳定版', changelogUrl:'https://tunnel.0uu0.xyz/releases/v1.3.4/CHANGELOG.md'},
    fetch: async () => ({ok:true, text: async () => md}),
  });
  await new Promise(resolve => setImmediate(resolve));

  const listEl = elements['note-list'];
  assert.equal(listEl.className,'version-tree');
  const nodes = treeNodes(listEl,'vt-node');
  assert.equal(nodes.length,5,'all 5 version nodes exist in the tree (recent + collapsible older)');

  // Default: only latest 3 version nodes visible, all collapsed
  const visibleVersions = nodes.filter(n => !n.hidden).map(n => treeNodes(n,'vt-ver')[0].textContent);
  assert.deepEqual(visibleVersions,['v1.3.4','v1.3.3','v1.3.2']);
  const hiddenVersions = nodes.filter(n => n.hidden).map(n => treeNodes(n,'vt-ver')[0].textContent);
  assert.deepEqual(hiddenVersions,['v1.3.1','v1.3.0']);

  for (const n of nodes) {
    const heads = treeNodes(n,'vt-head');
    assert.equal(heads.length,1);
    assert.equal(heads[0].getAttribute('aria-expanded'),'false','version node must be collapsed by default');
    assert.equal(treeNodes(n,'vt-body')[0].hidden,true);
    // Version number appears exactly once per node (in header, not repeated on bullets)
    assert.equal(treeNodes(n,'vt-ver').length,1);
  }

  // Click first version expands its items grouped inside it without version tags per row
  const firstHead = treeNodes(nodes[0],'vt-head')[0];
  const firstBody = treeNodes(nodes[0],'vt-body')[0];
  firstHead.onclick();
  assert.equal(firstBody.hidden,false);
  assert.equal(firstHead.getAttribute('aria-expanded'),'true');
  assert.equal(treeNodes(firstBody,'vt-ver').length,0,'bullets must not repeat version number badges');
  const bodyText = firstBody.textContent;
  assert.ok(bodyText.includes('更新退出先释放托盘再关闭，不再闪退回滚。'));
  assert.ok(bodyText.includes('文件占用自动等待重试。'));
  assert.ok(!bodyText.includes('**'));
  assert.equal(firstBody.children[0].children.length,2,'bullets stay together inside version body');
  firstHead.onclick();
  assert.equal(firstBody.hidden,true,'second click collapses again');

  // Older-version toggle reveals/hides older nodes (still collapsed individually)
  const moreBtns = treeNodes(listEl,'vt-more-btn');
  assert.equal(moreBtns.length,1);
  const moreBtn = moreBtns[0];
  assert.ok(moreBtn.textContent.includes('展开') && moreBtn.textContent.includes('2'));
  moreBtn.onclick();
  assert.deepEqual(nodes.filter(n=>!n.hidden).map(n=>treeNodes(n,'vt-ver')[0].textContent),['v1.3.4','v1.3.3','v1.3.2','v1.3.1','v1.3.0']);
  assert.ok(moreBtn.textContent.includes('收起'));
  moreBtn.onclick();
  assert.equal(nodes[3].hidden,true);

  const summary = elements['release-summary'];
  assert.equal(summary.hidden,false);
  assert.ok(summary.textContent.includes('Easy Tunnel') && !summary.textContent.includes('**'));
});

test('website loadChangelog ignores Full Changelog-only markdown instead of displaying raw link',async()=>{
  const html = readFileSync(new URL('../templates/release_index.html', import.meta.url),'utf8');
  const start = html.indexOf('function loadChangelog(');
  const endMarker = html.indexOf('/* ==================== 实时预览窗口',start);
  const nextFn = html.indexOf('\n    function ',start+10);
  const blockEnd = endMarker > start && (nextFn < 0 || endMarker < nextFn) ? endMarker : nextFn;
  const src = html.slice(start,blockEnd);
  const {document,elements} = fakeNotesDom();
  await vm.runInNewContext(src+'\nloadChangelog();',{
    document, location:{protocol:'https:'}, DATA:{changelogUrl:'https://tunnel.0uu0.xyz/releases/v1.3.2/CHANGELOG.md'},
    fetch: async () => ({ok:true, text: async () => '**Full Changelog**: https://github.com/c898398828/easy_tunnel/compare/v1.3.1...v1.3.2'}),
  });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(elements['release-summary'].hidden,true);
  assert.ok(!elements['note-list'].outerHTML.includes('Full Changelog'));
  assert.ok(!elements['note-list'].outerHTML.includes('**'));
});

test('R2 health requires exact version and channel lines', async () => {
  const html = readFileSync(new URL('../templates/release_index.html', import.meta.url), 'utf8');
  const probe = html.slice(html.indexOf('function probeR2('), html.indexOf('let toastTimer'));
  for (const [version, channel, ok] of [
    ['1.2.1-rc.1', 'rc', true],
    ['1.2.1-rc.10', 'rc', false],
    ['1.2.1-rc.1', 'rc-other', false],
    ['1.2.1-rc.1', 'rc\nchannel=stable', false],
  ]) {
    const dot = {};
    vm.runInNewContext(probe + '\nprobeR2(true)', {
      document: {getElementById: id => id === 'r2-dot' ? dot : {}},
      location: {protocol: 'https:'}, URLS: {health: 'local'},
      DATA: {version: '1.2.1-rc.1'}, channelCode: () => 'rc',
      performance, AbortController, setTimeout, clearTimeout,
      fetch: async () => ({ok: true, text: async () =>
        'EasyTunnel OK\r\nversion=' + version + '\r\nchannel=' + channel + '\r\n'}),
    });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(dot.className, ok ? 'dot' : 'dot err');
  }
});
