import test from 'node:test';
import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import os from 'node:os';
import path from 'node:path';
import { applyAgents, previewAgents, restoreAgents } from '../Sources/Resources/AgentSetup/adapters.mjs';
import { parseDocument } from '../Sources/Resources/AgentSetup/vendor/yaml/browser/index.js';
import { parse as parseJSONC } from '../Sources/Resources/AgentSetup/vendor/jsonc-parser/lib/esm/main.js';

test('Linux Pi rotates stale auth and a changed prefix without losing unrelated settings', { skip: process.platform !== 'linux' }, async t => {
  const home = await homeFor(t);
  const auth = { wikivibe: { type: 'api_key', key: 'old-fixture' }, other: { type: 'api_key', key: 'other' } };
  const settings = { defaultProvider: 'wikivibe', defaultModel: 'old/gpt-6.1-sol', theme: 'dark' };
  const read = async file => JSON.parse(await fs.readFile(path.join(home, '.pi/agent', file + '.json')));
  await put(home, '.pi/agent/auth.json', JSON.stringify(auth));
  await put(home, '.pi/agent/settings.json', JSON.stringify(settings));
  const next = { ...value, models: [{ id: 'new/gpt-6.1-sol' }] };
  assert.deepEqual((await applyAgents(['pi'], next, { home })).failures, []);
  assert.deepEqual(await read('auth'), { other: auth.other });
  assert.deepEqual(await read('settings'), { ...settings, defaultModel: 'new/gpt-6.1-sol' });
  await restoreAgents(['pi'], { home });
  assert.deepEqual(await read('auth'), auth);
  assert.deepEqual(await read('settings'), settings);
});

const ids = ['gpt-image-2', 'gpt-image-2.5', 'gpt-6.1-sol', 'deepseek-v4.1-flash', 'gemini-3.8-flash', 'glm-5.3'];
const value = { apiKey: 'fixture-private-key', baseUrl: 'https://api.wikivibe.dev/v1', models: ids.map(id => ({ id })) };
const directories = { codex: '.codex', opencode: '.config/opencode', claude: '.claude' };
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
async function homeFor(t) {
  const home = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'wikivibe-native-test-')));
  await fs.chmod(home, 0o700);
  t.after(() => fs.rm(home, { recursive: true, force: true }));
  return home;
}
async function put(home, rel, text) {
  const target = path.join(home, rel);
  await fs.mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  await fs.writeFile(target, text, { mode: 0o600 });
}
const readJSON = async (home, rel) => JSON.parse(await fs.readFile(path.join(home, rel), 'utf8'));
async function apply(home, selected = ['codex', 'opencode', 'omp', 'claude'], input = value) {
  const result = await applyAgents(selected, input, { home });
  assert.deepEqual(result.failures, []);
  return result;
}
// Windows fixtures use real ACLs, never the POSIX mode bits emulated by Node.
// The untrusted SID is synthetic, not a grant to Everyone on the test machine.
function windowsPermissions(action, ...files) {
  const system = process.env.SystemRoot;
  const powershell = path.join(system, 'System32/WindowsPowerShell/v1.0/powershell.exe');
  execFileSync(powershell, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', String.raw`
    $ErrorActionPreference = 'Stop'
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    foreach ($p in $env:FIXTURES.Split('|')) {
      $item = [IO.FileInfo]::new($p)
      if ([IO.Directory]::Exists($p)) { $item = [IO.DirectoryInfo]::new($p) }
      $acl = $item.GetAccessControl()
      if ($env:ACTION -eq 'verify') {
        $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        if (!$acl.AreAccessRulesProtected -or $acl.GetOwner($me.GetType()) -ne $me -or $rules.Count -ne 1 -or
            $rules[0].IdentityReference -ne $me -or $rules[0].IsInherited -or $rules[0].AccessControlType -ne 'Allow' -or
            $rules[0].FileSystemRights -ne 'FullControl') { throw 'Not private' }
        continue
      }
      if ($env:ACTION -eq 'protect') {
        $flags = if ($item -is [IO.DirectoryInfo]) { 'OICI' } else { '' }
        $acl.SetSecurityDescriptorSddlForm("O:$($me.Value)D:P(A;$flags;FA;;;$($me.Value))", 'Owner, Access')
      } else {
        $other = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-1001')
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($other, 'Modify', 'Allow'))
      }
      $item.SetAccessControl($acl)
    }
  `], { windowsHide: true, env: { SystemRoot: system, ACTION: action, FIXTURES: files.join('|') } });
}
const legacyPaths = agent => ['wikivibe-images.mjs', 'wikivibe-images.json'].map(name => `${directories[agent]}/${name}`);
function legacyLaunch(home, agent) {
  return { command: process.execPath, args: legacyPaths(agent).map(rel => path.join(home, rel)) };
}
async function legacy(home, agent, config, text, baseline = null) {
  const files = new Set();
  for (const rel of [...legacyPaths(agent), config]) {
    const applied = rel === config ? text : 'retired-private-fixture';
    const original = rel === config ? baseline : null;
    await put(home, rel, applied);
    const record = { version: 1, agentId: agent, rel, state: 'active', appliedHash: digest(applied),
      original: original === null ? null : { base64: Buffer.from(original).toString('base64'), hash: digest(original), mode: 0o600 } };
    const backup = path.join(path.dirname(rel), '.wikivibe-gateway-backups', path.basename(rel) + '.json');
    await put(home, backup, JSON.stringify(record));
    files.add(path.join(home, rel)).add(path.join(home, path.dirname(backup))).add(path.join(home, backup));
  }
  if (process.platform === 'win32') windowsPermissions('protect', ...files);
}

const runnerURL = new URL('../Sources/Resources/AgentSetup/runner.mjs', import.meta.url);
const runner = fileURLToPath(runnerURL);
function setup(home, operation, fingerprint, args = [runner]) {
  const input = { operation, agentIds: ['qwen'], fingerprint };
  if (operation === 'preview' || operation === 'apply') input.value = value;
  const output = execFileSync(process.execPath, args, { input: JSON.stringify(input), encoding: 'utf8',
    cwd: home, windowsHide: true, env: { USERPROFILE: home, HOME: home, SystemRoot: process.env.SystemRoot } });
  assert.ok(!output.includes(value.apiKey));
  return JSON.parse(output);
}

test('runner binds confirmation to both the configuration and the exact restore backup', async t => {
  const home = await homeFor(t);
  const target = path.join(home, '.qwen/settings.json');
  const folder = path.join(home, '.qwen/.wikivibe-gateway-backups');
  const backup = path.join(folder, 'settings.json.json');
  const preview = setup(home, 'preview');
  assert.deepEqual(preview.changes, [{ agentId: 'qwen', path: target, secretOnDisk: true }]);
  await assert.rejects(fs.stat(folder), { code: 'ENOENT' });
  const original = '{ "env": {"OTHER": "keep"} }\r\n';
  await put(home, '.qwen/settings.json', original);
  assert.deepEqual(setup(home, 'apply', preview.fingerprint), { ok: false, error: 'conflict' });
  assert.equal(await fs.readFile(target, 'utf8'), original);
  await assert.rejects(fs.stat(folder), { code: 'ENOENT' });
  const latest = setup(home, 'preview');
  assert.deepEqual(setup(home, 'apply', latest.fingerprint).failures, []);
  assert.equal((await readJSON(home, '.qwen/settings.json')).env.WIKIVIBE_API_KEY, value.apiKey);
  if (process.platform === 'win32') windowsPermissions('verify', target, folder, backup);
  else {
    assert.equal((await fs.stat(folder)).mode & 0o777, 0o700);
    for (const file of [target, backup]) assert.equal((await fs.stat(file)).mode & 0o777, 0o600);
  }
  const restore = setup(home, 'previewRestore');
  await fs.appendFile(backup, '\n'); // Still valid JSON, no target-file changes.
  assert.deepEqual(setup(home, 'restore', restore.fingerprint), { ok: false, error: 'conflict' });
  assert.equal((await readJSON(home, '.qwen/settings.json')).env.WIKIVIBE_API_KEY, value.apiKey);
  const retry = setup(home, 'previewRestore');
  assert.deepEqual(setup(home, 'restore', retry.fingerprint).failures, []);
  assert.equal(await fs.readFile(target, 'utf8'), original);
  await assert.rejects(fs.stat(backup), { code: 'ENOENT' });
  if (process.platform === 'win32') windowsPermissions('verify', target);
});

test('runner reads a split multibyte model ID but enforces the request limit in bytes', async t => {
  const home = await homeFor(t);
  const request = { operation: 'preview', agentIds: ['qwen'], value: { ...value, models: [{ id: '多语言' }] } };
  const json = JSON.stringify(request);
  const run = input => JSON.parse(execFileSync(process.execPath, [runner], { input, encoding: 'utf8',
    cwd: home, windowsHide: true, env: { USERPROFILE: home, HOME: home, SystemRoot: process.env.SystemRoot } }));
  // Place the first UTF-8 byte at the end of a 64 KiB pipe read.
  const padded = ' '.repeat(65535 - json.indexOf('多')) + json;
  const preview = run(padded);
  assert.deepEqual(preview.catalogs[0].added, ['多语言']);
  assert.deepEqual(run(JSON.stringify({ ...request, padding: '多'.repeat(700000) })), { ok: false, error: 'invalidConfiguration' });
});
test('profile, parent links and hard-linked configuration cannot redirect an agent write', async t => {
  const home = await homeFor(t);
  const other = path.join(home, 'other');
  const dir = path.join(home, '.qwen');
  await fs.mkdir(other);
  await fs.symlink(other, dir, process.platform === 'win32' ? 'junction' : 'dir');
  await assert.rejects(previewAgents(['qwen'], value, { home: dir }), /Небезопас/);
  const redirected = await applyAgents(['qwen'], value, { home });
  assert.deepEqual(redirected.applied, []);
  assert.equal(redirected.failures[0].agentId, 'qwen');
  assert.deepEqual(await fs.readdir(other), []);
  await fs.unlink(dir);
  await fs.mkdir(dir);
  await put(home, 'other/config.json', '{}');
  await fs.link(path.join(other, 'config.json'), path.join(dir, 'settings.json'));
  assert.deepEqual((await applyAgents(['qwen'], value, { home })).applied, []);
  assert.equal(await fs.readFile(path.join(other, 'config.json'), 'utf8'), '{}');
  await assert.rejects(fs.stat(path.join(dir, '.wikivibe-gateway-backups')), { code: 'ENOENT' });
});

test('Windows refuses unavailable protection, writable parents and altered backup ACLs', { skip: process.platform !== 'win32' }, async t => {
  const home = await homeFor(t);
  const dir = path.join(home, '.qwen');
  // Node itself needs the real SystemRoot during startup. Point only the
  // runner at an isolated directory without powershell.exe after startup.
  const noShell = ['--input-type=module', '--eval', 'process.env.SystemRoot = process.env.USERPROFILE; await import(process.argv[1])', runnerURL.href];
  assert.deepEqual(setup(home, 'preview', undefined, noShell), { ok: false, error: 'unsafePath' });
  await fs.mkdir(dir);
  windowsPermissions('share', dir);
  const unsafe = [{ agentId: 'qwen', error: 'unsafePath' }];
  assert.deepEqual(setup(home, 'preview').failures, unsafe);
  assert.deepEqual(await fs.readdir(dir), []);
  windowsPermissions('protect', dir);
  await apply(home, ['qwen']);
  const folder = path.join(dir, '.wikivibe-gateway-backups');
  const backup = path.join(folder, 'settings.json.json');
  for (const file of [backup, folder, path.join(dir, 'settings.json')]) {
    windowsPermissions('share', file);
    assert.deepEqual(setup(home, 'previewRestore').failures, unsafe);
    windowsPermissions('protect', file);
  }
  assert.equal((await readJSON(home, '.qwen/settings.json')).env.WIKIVIBE_API_KEY, value.apiKey);
});
test('oversized generated settings or base64 backup block the entire agent before the first write', async t => {
  const home = await homeFor(t);
  const settings = path.join(home, '.qwen/settings.json');
  const backupDir = path.join(home, '.qwen/.wikivibe-gateway-backups');
  const oversized = { ...value, models: Array.from({ length: 1300 }, (_, i) => ({ id: `${i}-${'测'.repeat(280)}` })) };
  for (const [original, input] of [['{}', oversized], [' '.repeat(1600000) + '{}', value]]) {
    await put(home, '.qwen/settings.json', original);
    const preview = await previewAgents(['qwen'], input, { home });
    assert.deepEqual(preview.changes, []);
    assert.equal(preview.failures[0].agentId, 'qwen');
    const result = await applyAgents(['qwen'], input, { home });
    assert.deepEqual(result.applied, []);
    assert.equal(result.failures[0].agentId, 'qwen');
    assert.equal(await fs.readFile(settings, 'utf8'), original);
    await assert.rejects(fs.stat(backupDir), { code: 'ENOENT' });
  }
});

test('Codex refuses unowned or manually edited image resources before changing any setup file', async t => {
  const home = await homeFor(t);
  const files = ['.codex/wikivibe-imagegen.mjs', '.codex/skills/wikivibe-images/SKILL.md'];
  const config = path.join(home, '.codex/config.toml');
  for (const rel of files) {
    await put(home, rel, 'local fixture');
    const result = await applyAgents(['codex'], value, { home });
    assert.deepEqual(result.applied, []);
    assert.equal(result.failures[0].agentId, 'codex');
    assert.equal(await fs.readFile(path.join(home, rel), 'utf8'), 'local fixture');
    await assert.rejects(fs.stat(config), { code: 'ENOENT' });
    await fs.unlink(path.join(home, rel));
  }
  await apply(home, ['codex']);
  const installed = await fs.readFile(config, 'utf8');
  const rotated = { ...value, apiKey: 'fixture-rotated-key' };
  for (const rel of files) {
    const file = path.join(home, rel);
    const bundled = await fs.readFile(file, 'utf8');
    await fs.appendFile(file, 'manual edit');
    const result = await applyAgents(['codex'], rotated, { home });
    assert.deepEqual(result.applied, []);
    assert.equal(result.failures[0].agentId, 'codex');
    assert.equal(await fs.readFile(file, 'utf8'), bundled + 'manual edit');
    assert.equal(await fs.readFile(config, 'utf8'), installed);
    await fs.writeFile(file, bundled);
  }
  await apply(home, ['codex'], rotated);
  assert.ok((await fs.readFile(config, 'utf8')).includes(rotated.apiKey));
});

test('Codex receives a plugin-owned image MCP that restores byte-exactly', async t => {
  const home = await homeFor(t);
  const original = 'model = "keep-me"\n\n[mcp_servers.user_tool]\ncommand = "user-binary"\n';
  await put(home, '.codex/config.toml', original);
  await apply(home, ['codex']);
  const applied = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  assert.equal((applied.match(/\[mcp_servers\.wikivibe_imagegen\]/g) ?? []).length, 1);
  assert.match(applied, /tool_timeout_sec = 300/);
  assert.match(applied, /wikivibe-imagegen\.mjs/);
  assert.ok(applied.includes('[mcp_servers.user_tool]'));
  const script = path.join(home, '.codex/wikivibe-imagegen.mjs');
  const source = await fs.readFile(script, 'utf8');
  assert.match(source, /generate_image/);
  assert.match(source, /\/responses/);
  assert.match(source, /image_generation/);
  assert.match(source, /view_image/);
  await apply(home, ['codex'], { ...value, apiKey: 'rotated-fixture-key' });
  const rotated = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  assert.equal((rotated.match(/\[mcp_servers\.wikivibe_imagegen\]/g) ?? []).length, 1);
  assert.ok(rotated.includes('[mcp_servers.user_tool]'));
  await restoreAgents(['codex'], { home });
  assert.equal(await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8'), original);
  await assert.rejects(fs.stat(script), { code: 'ENOENT' });
});

test('Codex gets a plugin-owned image skill and keeps the bundled one disabled', async t => {
  const home = await homeFor(t);
  const original = 'model = "keep-me"\n\n[[skills.config]]\nname = "mine"\nenabled = true\n';
  await put(home, '.codex/config.toml', original);
  await apply(home, ['codex']);
  const applied = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  assert.equal((applied.match(/\[\[skills\.config\]\]/g) ?? []).length, 2);
  assert.match(applied, /name = "imagegen"\nenabled = false/);
  assert.match(applied, /name = "mine"\nenabled = true/);
  const skill = await fs.readFile(path.join(home, '.codex/skills/wikivibe-images/SKILL.md'), 'utf8');
  assert.match(skill, /^---\r?\nname: wikivibe-images\r?\n/);
  assert.match(skill, /mcp__wikivibe_imagegen__generate_image/);
  // A rotation must not duplicate the gate and must keep the user's own rows.
  await apply(home, ['codex'], { ...value, apiKey: 'rotated-fixture-key' });
  const rotated = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  assert.equal((rotated.match(/name = "imagegen"/g) ?? []).length, 1);
  assert.match(rotated, /name = "mine"\nenabled = true/);
  await restoreAgents(['codex'], { home });
  assert.equal(await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8'), original);
  await assert.rejects(fs.stat(path.join(home, '.codex/skills/wikivibe-images/SKILL.md')), { code: 'ENOENT' });
});

test('a skills.config row the plugin does not own is never rewritten', async t => {
  const home = await homeFor(t);
  const original = 'model = "keep-me"\n\n[[skills.config]]\nname = "imagegen"\npath = "/opt/custom"\nenabled = true\n';
  await put(home, '.codex/config.toml', original);
  await apply(home, ['codex']);
  const applied = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  // The path-scoped row stays as written; the plugin adds its own name-scoped gate.
  assert.match(applied, /path = "\/opt\/custom"/);
  assert.equal((applied.match(/name = "imagegen"/g) ?? []).length, 2);
});

test('documented vision models expose image input in Codex, OpenCode and OMP', async t => {
  const home = await homeFor(t);
  await apply(home, ['codex', 'opencode', 'omp']);
  const codex = await readJSON(home, '.codex/wikivibe-models.json');
  const bySlug = new Map(codex.models.map(row => [row.slug, row]));
  assert.deepEqual(bySlug.get('gpt-6.1-sol').input_modalities, ['text', 'image']);
  assert.deepEqual(bySlug.get('gpt-image-2').input_modalities, ['text', 'image']);
  assert.deepEqual(bySlug.get('deepseek-v4.1-flash').input_modalities, ['text']);

  const oc = JSON.parse(await fs.readFile(path.join(home, '.config/opencode/opencode.json'), 'utf8'));
  assert.deepEqual(oc.provider.wikivibe.models['gpt-6.1-sol'].modalities, { input: ['text', 'image'], output: ['text'] });
  assert.deepEqual(oc.provider.wikivibe.models['gpt-image-2'].modalities, { input: ['text', 'image'], output: ['image'] });
  assert.equal(oc.provider.wikivibe.models['gpt-image-2'].tool_call, false);
  assert.equal(oc.provider.wikivibe.models['deepseek-v4.1-flash'].modalities, undefined);

  const omp = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS();
  const ompModels = new Map(omp.providers.wikivibe.models.map(row => [row.id, row]));
  assert.deepEqual(ompModels.get('gpt-6.1-sol').input, ['text', 'image']);
  assert.deepEqual(ompModels.get('gpt-image-2').input, ['text', 'image']);
  assert.equal(ompModels.get('gpt-image-2').kind, 'image');
  assert.equal(ompModels.get('deepseek-v4.1-flash').input, undefined);
});

test('an ID oh-my-pi does not know still gets documented reasoning levels and image input', async t => {
  const home = await homeFor(t);
  const kimi = { id: 'kimi-k3.1-pro' };
  await apply(home, ['codex', 'omp'], { ...value, models: [...value.models, kimi] });

  // oh-my-pi leaves an unrecognised model at reasoning:false, which disables the
  // Shift+Tab level cycle; the writer must declare the documented shape itself.
  const omp = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS();
  const row = omp.providers.wikivibe.models.find(model => model.id === 'kimi-k3.1-pro');
  assert.equal(row.reasoning, true);
  assert.deepEqual(row.thinking, { mode: 'effort', efforts: ['low', 'high', 'max'], defaultLevel: 'max' });
  assert.deepEqual(row.input, ['text', 'image']);
  assert.equal(omp.providers.wikivibe.models.find(model => model.id === 'glm-5.3').thinking.mode, 'effort');
  // oh-my-pi rejects 'none' and 'ultra'; one unknown effort disables every custom provider.
  const deepseek = omp.providers.wikivibe.models.find(model => model.id === 'deepseek-v4.1-flash');
  assert.deepEqual(deepseek.thinking.efforts, ['low', 'high', 'max']);
  assert.equal(omp.providers.wikivibe.models.find(model => model.id === 'gpt-6.1-sol').thinking.efforts.includes('ultra'), false);

  // The same preset must reach the Codex catalog, which otherwise shows no levels.
  const codex = await readJSON(home, '.codex/wikivibe-models.json');
  const slug = new Map(codex.models.map(model => [model.slug, model]));
  assert.equal(slug.get('kimi-k3.1-pro').default_reasoning_level, 'max');
  assert.deepEqual(slug.get('kimi-k3.1-pro').supported_reasoning_levels.map(level => level.effort), ['low', 'high', 'max']);
  assert.deepEqual(slug.get('kimi-k3.1-pro').input_modalities, ['text', 'image']);
  assert.equal(slug.get('deepseek-v4.1-flash').default_reasoning_level, 'high');
});

test('provider prefixes appear in model IDs and client-facing labels', async t => {
  const home = await homeFor(t);
  const id = 'ali/qwen3.8-max';
  await apply(home, ['codex', 'opencode', 'claude'], { ...value, models: [{ id }] });

  const codex = await readJSON(home, '.codex/wikivibe-models.json');
  assert.equal(codex.models[0].slug, id);
  assert.equal(codex.models[0].display_name, 'WikiVibe · ali/qwen3.8-max');

  const opencode = await readJSON(home, '.config/opencode/opencode.json');
  assert.equal(opencode.provider.wikivibe.models[id].name, 'ali/qwen3.8-max');
  assert.ok(Object.hasOwn(opencode.provider.wikivibe.models, id));

  const claude = await readJSON(home, '.claude/settings.json');
  assert.deepEqual(claude.modelPicker.options[0], { model: id, label: 'WikiVibe · ali/qwen3.8-max' });

  // A label this plugin wrote before prefixes were shown is ours and is
  // refreshed; a name the user chose is left alone.
  const file = path.join(home, '.config/opencode/opencode.json');
  const seeded = JSON.parse(await fs.readFile(file, 'utf8'));
  seeded.provider.wikivibe.models[id].name = 'qwen3.8-max';
  await fs.writeFile(file, JSON.stringify(seeded));
  await apply(home, ['opencode'], { ...value, models: [{ id }] });
  assert.equal((await readJSON(home, '.config/opencode/opencode.json')).provider.wikivibe.models[id].name, id);

  const renamed = JSON.parse(await fs.readFile(file, 'utf8'));
  renamed.provider.wikivibe.models[id].name = 'my fast model';
  await fs.writeFile(file, JSON.stringify(renamed));
  await apply(home, ['opencode'], { ...value, models: [{ id }] });
  assert.equal((await readJSON(home, '.config/opencode/opencode.json')).provider.wikivibe.models[id].name, 'my fast model');
});

test('native catalogs retain every ID, current image selection and user roles; restore returns exact originals', async t => {
  const home = await homeFor(t);
  const originals = {
    '.codex/config.toml': 'model = "gpt-image-2.5"\nmodel_provider = "wikivibe"\nmodel_reasoning_effort = "none"\n[mcp_servers.user_server]\ncommand = "user-tool"\nenabled = false\n',
    '.config/opencode/opencode.jsonc': '{\n // user comment\n "model":"user/chat","mcp":{"servers":{"user_server":{"type":"local","command":["user-tool"],"disabled":true}}}\n}',
    '.claude/settings.json': '{"model":"user-chat","env":{"USER_SETTING":"keep"}}',
    '.omp/agent/config.yml': 'modelRoles:\n  default: user/chat\n  image: user/image\ngenerate_image:\n  enabled: false\n'
  };
  for (const [rel, text] of Object.entries(originals)) await put(home, rel, text);
  await apply(home);
  const codex = await readJSON(home, '.codex/wikivibe-models.json');
  const oc = parseJSONC(await fs.readFile(path.join(home, '.config/opencode/opencode.jsonc'), 'utf8'));
  const omp = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS();
  const claude = await readJSON(home, '.claude/settings.json');
  for (const models of [codex.models.map(row => row.slug), Object.keys(oc.provider.wikivibe.models), omp.providers.wikivibe.models.map(row => row.id), claude.modelPicker.options.map(row => row.model)]) assert.deepEqual(new Set(models), new Set(ids));
  assert.match(await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8'), /model = "gpt-image-2.5"/);
  assert.equal(oc.model, 'user/chat');
  assert.deepEqual(oc.mcp.servers.user_server, parseJSONC(originals['.config/opencode/opencode.jsonc']).mcp.servers.user_server);
  assert.equal(await fs.readFile(path.join(home, '.omp/agent/config.yml'), 'utf8'), originals['.omp/agent/config.yml']);
  for (const model of omp.providers.wikivibe.models.filter(row => row.id.startsWith('gpt-image-'))) {
    assert.equal(model.kind, 'image');
    assert.equal(model.api, 'openai-responses');
  }
  for (const directory of Object.values(directories)) for (const name of ['wikivibe-images.mjs', 'wikivibe-images.json']) await assert.rejects(fs.stat(path.join(home, directory, name)), { code: 'ENOENT' });
  assert.deepEqual((await restoreAgents(['codex', 'opencode', 'omp', 'claude'], { home })).failures, []);
  for (const [rel, text] of Object.entries(originals)) assert.equal(await fs.readFile(path.join(home, rel), 'utf8'), text);
});

test('an image-only catalog does not replace an existing text route or an unrelated identically named MCP', async t => {
  const home = await homeFor(t);
  const original = 'model = "user-chat"\nmodel_provider = "other"\nprofile = "work"\n[mcp_servers.wikivibe_images]\ncommand = "user-owned-tool"\n';
  await put(home, '.codex/config.toml', original);
  await apply(home, ['codex'], { ...value, models: [{ id: 'gpt-image-2' }] });
  const text = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  for (const line of original.trim().split('\n')) assert.ok(text.split('\n').includes(line));
});

test('retired MCP resources and registrations are removed while later model, project and other-server edits survive', async t => {
  const home = await homeFor(t);
  const codexLaunch = legacyLaunch(home, 'codex');
  const codex = `model = "gpt-6.1-sol"\n[mcp_servers.wikivibe_images]\ncommand = ${JSON.stringify(codexLaunch.command)}\nargs = ${JSON.stringify(codexLaunch.args)}\nenabled = false\n[mcp_servers.user_server]\ncommand = "user-tool"\n`;
  await legacy(home, 'codex', '.codex/config.toml', codex, 'model = "user-chat"\n');
  await put(home, '.codex/config.toml', codex.replace('model = "gpt-6.1-sol"', 'model = "gpt-image-2.5"'));
  const ocLaunch = legacyLaunch(home, 'opencode');
  const oc = { model: 'user/chat', mcp: { timeout: { startup: 45000 }, servers: { wikivibe_images: { type: 'local', command: [ocLaunch.command, ...ocLaunch.args], disabled: true }, user_server: { type: 'local', command: ['user-tool'] } } } };
  await legacy(home, 'opencode', '.config/opencode/opencode.jsonc', JSON.stringify(oc), '{}');
  await put(home, '.config/opencode/opencode.jsonc', '// retain this comment\n' + JSON.stringify(oc));
  const claudeLaunch = legacyLaunch(home, 'claude');
  const claude = { mcpServers: { wikivibe_images: { type: 'stdio', ...claudeLaunch }, user_server: { command: 'user-tool' } } };
  await legacy(home, 'claude', '.claude.json', JSON.stringify(claude), '{"mcpServers":{"user_server":{"command":"user-tool"}}}');
  claude.projects = { '/user/project': { disabledMcpServers: ['external'] } };
  await put(home, '.claude.json', JSON.stringify(claude));
  await apply(home, ['codex', 'opencode', 'claude']);
  const codexAfter = await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8');
  assert.match(codexAfter, /model = "gpt-image-2.5"/);
  assert.equal(codexAfter.includes('mcp_servers.wikivibe_images'), false);
  assert.ok(codexAfter.includes('[mcp_servers.user_server]'));
  const ocText = await fs.readFile(path.join(home, '.config/opencode/opencode.jsonc'), 'utf8');
  const ocAfter = parseJSONC(ocText);
  assert.ok(ocText.includes('// retain this comment'));
  assert.equal(Object.hasOwn(ocAfter.mcp.servers, 'wikivibe_images'), false);
  assert.deepEqual(ocAfter.mcp.servers.user_server, oc.mcp.servers.user_server);
  assert.deepEqual(ocAfter.mcp.timeout, oc.mcp.timeout);
  assert.equal(ocAfter.model, oc.model);
  const claudeAfter = await readJSON(home, '.claude.json');
  assert.deepEqual(claudeAfter.projects, claude.projects);
  assert.deepEqual(claudeAfter.mcpServers, { user_server: { command: 'user-tool' } });
  for (const directory of Object.values(directories)) for (const name of ['wikivibe-images.mjs', 'wikivibe-images.json']) await assert.rejects(fs.stat(path.join(home, directory, name)), { code: 'ENOENT' });
});

test('a user-edited retired script blocks the whole agent instead of deleting user code or its registration', async t => {
  const home = await homeFor(t);
  const launch = legacyLaunch(home, 'codex');
  const text = `model = "gpt-image-2.5"\n[mcp_servers.wikivibe_images]\ncommand = ${JSON.stringify(launch.command)}\nargs = ${JSON.stringify(launch.args)}\n`;
  await legacy(home, 'codex', '.codex/config.toml', text, null);
  const edited = 'retired-private-fixture\n// user change\n';
  await put(home, '.codex/wikivibe-images.mjs', edited);
  const result = await applyAgents(['codex'], value, { home });
  assert.deepEqual(result.failures.map(row => row.agentId), ['codex']);
  assert.equal(await fs.readFile(path.join(home, '.codex/config.toml'), 'utf8'), text);
  assert.equal(await fs.readFile(path.join(home, '.codex/wikivibe-images.mjs'), 'utf8'), edited);
});

test('an unedited retired Claude config returns its exact original bytes and removes its backup', async t => {
  const home = await homeFor(t);
  const launch = legacyLaunch(home, 'claude');
  const original = '{ "mcpServers": {"user_server":{"command":"user-tool"}}, "theme":"dark" }\n';
  const applied = JSON.parse(original);
  applied.mcpServers.wikivibe_images = { type: 'stdio', ...launch };
  await legacy(home, 'claude', '.claude.json', JSON.stringify(applied), original);
  await apply(home, ['claude']);
  assert.equal(await fs.readFile(path.join(home, '.claude.json'), 'utf8'), original);
  await assert.rejects(fs.stat(path.join(home, '.wikivibe-gateway-backups/.claude.json.json')), { code: 'ENOENT' });
});

test('owned legacy resources never authorize removal of a changed launch command', async t => {
  const home = await homeFor(t);
  const original = '{"mcp":{"wikivibe_images":{"type":"local","command":["user-tool"]}}}';
  await legacy(home, 'opencode', '.config/opencode/opencode.json', original, '{}');
  await put(home, '.config/opencode/opencode.json', original + '\n');
  const result = await applyAgents(['opencode'], value, { home });
  assert.deepEqual(result.failures.map(row => row.agentId), ['opencode']);
  assert.equal(await fs.readFile(path.join(home, '.config/opencode/opencode.json'), 'utf8'), original + '\n');
  assert.equal(await fs.readFile(path.join(home, '.config/opencode/wikivibe-images.mjs'), 'utf8'), 'retired-private-fixture');
});

test('user-deleted created legacy files remain absent and their backup records retire', async t => {
  const home = await homeFor(t);
  await legacy(home, 'claude', '.claude.json', '{"mcpServers":{}}');
  for (const rel of ['.claude/wikivibe-images.mjs', '.claude/wikivibe-images.json', '.claude.json']) await fs.unlink(path.join(home, rel));
  await apply(home, ['claude']);
  for (const rel of ['.claude/wikivibe-images.mjs', '.claude/wikivibe-images.json', '.claude.json', '.claude/.wikivibe-gateway-backups/wikivibe-images.mjs.json']) await assert.rejects(fs.stat(path.join(home, rel)), { code: 'ENOENT' });
});

test('provider image type selects the native IMAGE role without guessing from its ID', async t => {
  const home = await homeFor(t);
  await apply(home, ['omp'], { ...value, models: [{ id: 'provider-art-model', type: 'image' }] });
  const config = parseDocument(await fs.readFile(path.join(home, '.omp/agent/config.yml'), 'utf8')).toJS();
  const catalog = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS();
  assert.equal(config.modelRoles.image, 'wikivibe/provider-art-model');
  assert.equal(catalog.providers.wikivibe.models[0].kind, 'image');
  assert.equal(catalog.providers.wikivibe.models[0].api, 'openai-responses');
});

test('context choices stay model-local, preserve output limits and restore the original baseline', async t => {
  const home = await homeFor(t);
  await put(home, '.config/opencode/opencode.json', JSON.stringify({ provider: { wikivibe: {
    npm: '@ai-sdk/openai-compatible', options: { baseURL: value.baseUrl, apiKey: value.apiKey },
    models: { 'gpt-6.1-sol': { limit: { context: 128000, output: 8192 } } }
  } } }));
  const input = { ...value, models: [{ id: 'gpt-6.1-sol', contextWindow: 1_500_000 }, { id: 'glm-5.3', contextWindow: 3_000_000 }] };
  await apply(home, ['codex', 'opencode', 'omp'], input);
  const oc = (await readJSON(home, '.config/opencode/opencode.json')).provider.wikivibe.models;
  assert.deepEqual(oc['gpt-6.1-sol'].limit, { context: 1_500_000, output: 8192 });
  assert.equal(oc['glm-5.3'].limit.context, 3_000_000);
  const codex = await readJSON(home, '.codex/wikivibe-models.json');
  assert.equal(codex.models.find(row => row.slug === 'gpt-6.1-sol').context_window, 1_500_000);
  assert.equal(codex.models.find(row => row.slug === 'glm-5.3').context_window, 3_000_000);
  const omp = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS();
  assert.equal(omp.providers.wikivibe.models.find(row => row.id === 'glm-5.3').contextWindow, 3_000_000);
  await apply(home, ['opencode'], { ...value, models: input.models.map(({ id }) => ({ id })) });
  const reset = (await readJSON(home, '.config/opencode/opencode.json')).provider.wikivibe.models;
  assert.deepEqual(reset['gpt-6.1-sol'].limit, { context: 128000, output: 8192 });
  assert.equal(reset['glm-5.3'].limit?.context, undefined);
});

test('no context override preserves a later manual context edit', async t => {
  const home = await homeFor(t);
  await apply(home, ['opencode'], { ...value, models: [{ id: 'gpt-6.1-sol', contextWindow: 1_000_000 }] });
  const config = await readJSON(home, '.config/opencode/opencode.json');
  config.provider.wikivibe.models['gpt-6.1-sol'].limit = { context: 777777, output: 4096 };
  await put(home, '.config/opencode/opencode.json', JSON.stringify(config));
  await apply(home, ['opencode'], { ...value, models: [{ id: 'gpt-6.1-sol' }] });
  assert.deepEqual((await readJSON(home, '.config/opencode/opencode.json')).provider.wikivibe.models['gpt-6.1-sol'].limit,
    { context: 777777, output: 4096 });
});

test('deeply nested YAML is refused without replacing the agent configuration', async t => {
  const home = await homeFor(t);
  const source = 'providers: ' + '['.repeat(15000) + '1' + ']'.repeat(15000) + '\n';
  await put(home, '.omp/agent/models.yml', source);
  const document = parseDocument(source);
  assert.ok(document.errors.some(error => error.code === 'RESOURCE_EXHAUSTION'));
  const result = await applyAgents(['omp'], value, { home });
  assert.equal(result.failures[0]?.agentId, 'omp');
  assert.deepEqual(result.applied, []);
  assert.equal(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8'), source);
});

test('Pi, Qwen and Droid receive only the selected key catalog and restore byte-exactly', async t => {
  const home = await homeFor(t);
  const originals = {
    '.pi/agent/models.json': JSON.stringify({ providers: { other: { apiKey: 'other-key', models: [{ id: 'keep' }] } } }),
    '.qwen/settings.json': JSON.stringify({ env: { OTHER: 'keep' }, modelProviders: { openai: [{ id: 'keep', baseUrl: 'https://example.invalid/v1' }] } }),
    '.factory/settings.json': JSON.stringify({ customModels: [{ model: 'keep', baseUrl: 'https://example.invalid/v1', apiKey: 'other-key', provider: 'openai' }] })
  };
  for (const [rel, text] of Object.entries(originals)) await put(home, rel, text);
  const input = { ...value, apiKey: 'chosen-fixture-key', protocols: ['openai_responses', 'openai_chat_completions'],
    models: [{ id: 'gpt-6.1-sol', contextWindow: 1_500_000 }, { id: 'ali/qwen3.8-max' }] };
  await apply(home, ['pi', 'qwen', 'droid'], input);
  const pi = (await readJSON(home, '.pi/agent/models.json')).providers;
  assert.equal(pi.other.apiKey, 'other-key');
  assert.equal(pi.wikivibe.apiKey, input.apiKey);
  assert.equal(pi.wikivibe.baseUrl, input.baseUrl);
  assert.deepEqual(pi.wikivibe.models.map(m => m.id), input.models.map(m => m.id));
  assert.equal(pi.wikivibe.models[0].contextWindow, 1_500_000);
  assert.equal(pi.wikivibe.models[0].api, 'openai-responses');
  const qwen = await readJSON(home, '.qwen/settings.json');
  assert.equal(qwen.env.WIKIVIBE_API_KEY, input.apiKey);
  assert.equal(qwen.env.OTHER, 'keep');
  assert.equal(qwen.providerProtocol.wikivibe, 'openai');
  assert.deepEqual(qwen.modelProviders.wikivibe.map(m => m.id), input.models.map(m => m.id));
  assert.equal(qwen.modelProviders.wikivibe[0].wireApi, 'responses');
  assert.equal(qwen.modelProviders.wikivibe[1].wireApi, 'chat-completions');
  assert.equal(qwen.modelProviders.openai[0].id, 'keep');
  const droid = (await readJSON(home, '.factory/settings.json')).customModels;
  assert.equal(droid[0].apiKey, 'other-key');
  assert.deepEqual(droid.slice(1).map(m => m.model), input.models.map(m => m.id));
  assert.ok(droid.slice(1).every(m => m.apiKey === input.apiKey && m.baseUrl === input.baseUrl));
  assert.equal(droid[1].provider, 'openai');
  assert.equal(droid[2].provider, 'generic-chat-completion-api');
  assert.equal(droid[1].maxContextLimit, 1_500_000);
  for (const rel of ['.codex/config.toml', '.claude/settings.json', '.config/opencode/opencode.json', '.omp/agent/models.yml']) {
    await assert.rejects(fs.stat(path.join(home, rel)), { code: 'ENOENT' });
  }
  await apply(home, ['pi', 'qwen', 'droid'], { ...input, apiKey: 'rotated-chosen-key', models: [input.models[1]] });
  assert.deepEqual((await readJSON(home, '.pi/agent/models.json')).providers.wikivibe.models.map(m => m.id), [input.models[1].id]);
  assert.equal((await readJSON(home, '.qwen/settings.json')).env.WIKIVIBE_API_KEY, 'rotated-chosen-key');
  assert.equal((await readJSON(home, '.factory/settings.json')).customModels[1].apiKey, 'rotated-chosen-key');
  assert.deepEqual((await restoreAgents(['pi', 'qwen', 'droid'], { home })).failures, []);
  for (const [rel, text] of Object.entries(originals)) assert.equal(await fs.readFile(path.join(home, rel), 'utf8'), text);
});

test('foreign Pi and Qwen providers are refused and unselected configs stay untouched', async t => {
  const home = await homeFor(t);
  const pi = JSON.stringify({ providers: { wikivibe: { baseUrl: 'https://example.invalid/v1', apiKey: 'keep' } } });
  const qwen = JSON.stringify({ modelProviders: { wikivibe: [{ id: 'keep', baseUrl: 'https://example.invalid/v1' }] } });
  await put(home, '.pi/agent/models.json', pi);
  await put(home, '.qwen/settings.json', qwen);
  const result = await applyAgents(['pi', 'qwen'], value, { home });
  assert.deepEqual(new Set(result.failures.map(row => row.agentId)), new Set(['pi', 'qwen']));
  assert.deepEqual(result.applied, []);
  assert.equal(await fs.readFile(path.join(home, '.pi/agent/models.json'), 'utf8'), pi);
  assert.equal(await fs.readFile(path.join(home, '.qwen/settings.json'), 'utf8'), qwen);
});

test('OpenCode consolidation is opt-in, preserves distinct routes, and warns about removed selections', async t => {
  const home = await homeFor(t);
  const original = JSON.stringify({ model: 'keep/old', small_model: 'alias/old', provider: {
    keep: { options: { baseURL: 'https://api.wikivibe.dev/v1' }, models: { old: { name: 'old' } } },
    alias: { options: { baseURL: 'https://api.wikivibe.dev/v1' }, models: { old: { name: 'old' } } },
    distinct: { options: { baseURL: 'https://vapi.wikivibe.dev/v1', timeout: 1000 }, models: { old: { name: 'old' } } }
  } });
  await put(home, '.config/opencode/opencode.json', original);
  const input = { ...value, mergeOpenCodeRoutes: true, models: [
    { id: 'gpt-image-2.6-flare', type: 'image', protocols: ['openai_responses'] },
    { id: 'chat-only', protocols: ['openai_chat_completions'] }
  ] };
  const ordinary = await previewAgents(['opencode'], { ...input, mergeOpenCodeRoutes: false }, { home });
  assert.deepEqual(ordinary.catalogs[0].mergedRoutes, []);
  const result = await previewAgents(['opencode'], input, { home });
  assert.deepEqual(result.failures, []);
  assert.deepEqual(result.catalogs[0].removed, ['old']);
  assert.deepEqual(result.catalogs[0].added, ['chat-only', 'gpt-image-2.6-flare']);
  assert.deepEqual(result.catalogs[0].mergedRoutes, ['alias']);
  assert.equal(result.catalogs[0].keptRoute, 'keep');
  assert.deepEqual(result.catalogs[0].staleSelections, ['alias/old', 'keep/old']);
  assert.equal(await fs.readFile(path.join(home, '.config/opencode/opencode.json'), 'utf8'), original);
  const applied = await applyAgents(['opencode'], input, { home });
  assert.deepEqual(applied.failures, []);
  const config = await readJSON(home, '.config/opencode/opencode.json');
  assert.deepEqual(Object.keys(config.provider), ['keep', 'distinct']);
  assert.deepEqual(Object.keys(config.provider.keep.models).sort(), ['chat-only', 'gpt-image-2.6-flare']);
  assert.equal(config.model, 'keep/old');
  assert.equal(config.small_model, 'keep/old');
  assert.equal(config.provider.keep.models['gpt-image-2.6-flare'].modalities.output[0], 'image');
  await apply(home, ['opencode'], { ...input, mergeOpenCodeRoutes: false });
  assert.deepEqual(Object.keys((await readJSON(home, '.config/opencode/opencode.json')).provider), ['keep', 'distinct']);
  assert.deepEqual((await restoreAgents(['opencode'], { home })).failures, []);
  assert.equal(await fs.readFile(path.join(home, '.config/opencode/opencode.json'), 'utf8'), original);
});

test('full routing IDs survive capability lookup and per-client protocol filtering', async t => {
  const home = await homeFor(t);
  const input = { ...value, protocols: ['openai_responses', 'openai_chat_completions', 'anthropic_messages'], models: [
    { id: 'cx/gpt-6.1-sol', protocols: ['openai_responses'] },
    { id: 'cx/gpt-image-2.6-flare', protocols: ['openai_responses'] },
    { id: 'cx/gpt-chat-only', protocols: ['openai_chat_completions'] },
    { id: 'fixture/claude-only', protocols: ['anthropic_messages'] },
    { id: 'fixture/image-only', type: 'image', protocols: ['openai_images_generations'] }
  ] };
  await apply(home, ['codex', 'omp', 'claude'], input);
  const codex = (await readJSON(home, '.codex/wikivibe-models.json')).models;
  assert.deepEqual(codex.map(m => m.slug), ['cx/gpt-6.1-sol', 'cx/gpt-image-2.6-flare']);
  assert.deepEqual(codex[0].input_modalities, ['text', 'image']);
  assert.ok(codex[0].supported_reasoning_levels.some(level => level.effort === 'high'));
  const omp = parseDocument(await fs.readFile(path.join(home, '.omp/agent/models.yml'), 'utf8')).toJS().providers.wikivibe.models;
  assert.deepEqual(omp.map(m => [m.id, m.kind, m.api]), [
    ['cx/gpt-6.1-sol', 'chat', 'openai-responses'],
    ['cx/gpt-image-2.6-flare', 'image', 'openai-responses'],
    ['cx/gpt-chat-only', 'chat', 'openai-completions']
  ]);
  assert.deepEqual((await readJSON(home, '.claude/settings.json')).modelPicker.options.map(m => m.model), ['fixture/claude-only']);
});

test('catalog diff and managed allowlists remove obsolete IDs but preserve later user edits', async t => {
  const home = await homeFor(t);
  const claude = '.claude/settings.json', omp = '.omp/agent/config.yml';
  await put(home, claude, '{"availableModels":["user-choice"]}');
  await put(home, omp, 'enabledModels: ["other/user-choice"]\nmodelRoles:\n  default: wikivibe/old\n');
  await apply(home, ['claude', 'omp', 'codex'], { ...value, models: [{ id: 'old' }, { id: 'keep' }] });
  const changed = await readJSON(home, claude);
  changed.availableModels.push('user-later');
  await put(home, claude, JSON.stringify(changed));
  await fs.appendFile(path.join(home, omp), '# user edit\n');
  const next = { ...value, models: [{ id: 'keep', contextWindow: 250000 }, { id: 'new' }] };
  const preview = await previewAgents(['claude', 'omp', 'codex'], next, { home });
  assert.deepEqual(preview.failures, []);
  const byAgent = Object.fromEntries(preview.catalogs.map(row => [row.agentId, row]));
  assert.deepEqual(byAgent.omp.removed, ['old']);
  assert.deepEqual(byAgent.omp.added, ['new']);
  assert.deepEqual(byAgent.omp.changed, ['keep']);
  assert.deepEqual(byAgent.omp.staleSelections, ['wikivibe/old']);
  await apply(home, ['claude', 'omp', 'codex'], next);
  assert.deepEqual((await readJSON(home, claude)).availableModels, ['user-choice', 'keep', 'user-later', 'new']);
  const text = await fs.readFile(path.join(home, omp), 'utf8');
  assert.match(text, /# user edit/);
  assert.deepEqual(parseDocument(text).toJS().enabledModels, ['other/user-choice', 'wikivibe/keep', 'wikivibe/new']);
  // Restoring the original after a merge would erase both users' later edits.
  const undo = await restoreAgents(['claude', 'omp'], { home });
  assert.deepEqual(undo.restored, []);
  assert.deepEqual(undo.failures.map(row => row.agentId).sort(), ['claude', 'omp']);
  assert.equal(await fs.readFile(path.join(home, omp), 'utf8'), text);
  assert.deepEqual((await readJSON(home, claude)).availableModels, ['user-choice', 'keep', 'user-later', 'new']);
});
