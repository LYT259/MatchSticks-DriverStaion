import { test } from 'node:test'
import assert from 'node:assert/strict'
import { gzipSync } from 'node:zlib'
import worker from '../src/index.ts'
import type { Env } from '../src/types.ts'
import { openDatabase, sampleSession, uploadBody } from './helpers.ts'

function makeEnv(): Env {
  return { DB: openDatabase().db, ACCESS_KEY: 'correct horse battery staple' }
}

function upload(env: Env, body: Uint8Array, ip = '203.0.113.9'): Promise<Response> {
  return worker.fetch(new Request('http://diag.test/v1/sessions', {
    method: 'POST',
    body: body as unknown as BodyInit,
    headers: { 'content-type': 'application/octet-stream', 'cf-connecting-ip': ip },
  }), env)
}

async function login(env: Env): Promise<string> {
  const response = await worker.fetch(new Request('http://diag.test/login', {
    method: 'POST', body: new URLSearchParams({ key: env.ACCESS_KEY ?? '' }),
  }), env)
  assert.equal(response.status, 303)
  return /msdiag=([^;]+)/.exec(response.headers.get('set-cookie') ?? '')?.[1] ?? ''
}

test('healthz 不需要口令', async () => {
  const response = await worker.fetch(new Request('http://diag.test/healthz'), makeEnv())
  assert.equal(response.status, 200)
  assert.equal(await response.text(), 'ok\n')
})

test('上传 → 入库 → 贴标签；重复上传按 id 去重', async () => {
  const env = makeEnv()
  const first = await upload(env, uploadBody(sampleSession()))
  assert.equal(first.status, 200)
  assert.deepEqual(await first.json(), { accepted: true, id: '11111111-2222-3333-4444-555555555555', label: 'ok', duplicate: false })
  const second = await upload(env, uploadBody(sampleSession()))
  assert.equal(second.status, 200)
  assert.equal(((await second.json()) as { duplicate: boolean }).duplicate, true)
  const cookie = await login(env)
  const page = await worker.fetch(new Request('http://diag.test/', { headers: { cookie: `msdiag=${cookie}` } }), env)
  const text = await page.text()
  assert.equal(page.status, 200)
  assert.match(text, /<td class="num">254<\/td>/)
  assert.match(text, /chip ok/)
})

test('使能期间断链的记录被标成有问题，页面写明原因与归因提示', async () => {
  const env = makeEnv()
  const response = await upload(env, uploadBody(sampleSession({
    id: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', team: 8, reason: 'autoDisable',
    summary: { linkLostWhileEnabled: 1, reconnectMs: 4500 },
  })))
  assert.equal(((await response.json()) as { label: string }).label, 'problem')
  const cookie = await login(env)
  const page = await worker.fetch(new Request('http://diag.test/?label=problem', { headers: { cookie: `msdiag=${cookie}` } }), env)
  const text = await page.text()
  assert.match(text, /chip problem/)
  assert.match(text, /使能期间断链/)
  assert.match(text, /网络或机器人侧/)
})

test('不合法的上传被拒，并说明原因；GET 不允许', async () => {
  const env = makeEnv()
  const bad = await upload(env, new Uint8Array(40))
  assert.equal(bad.status, 400)
  assert.match(((await bad.json()) as { error: string }).error, /清单|gzip|JSON|截断|过短/)
  const get = await worker.fetch(new Request('http://diag.test/v1/sessions'), env)
  assert.equal(get.status, 405)
})

test('同一个来源一天超过上限后返回 429', async () => {
  const env = makeEnv()
  // 先把该来源今天的计数顶到上限：day + IP 的摘要
  const day = new Date().toISOString().slice(0, 10)
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(`${day}:198.51.100.7`))
  const source = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('')
  await env.DB.prepare('INSERT INTO uploads_by_day (day, source, count) VALUES (?1, ?2, ?3)').bind(day, source, 300).run()
  const response = await upload(env, uploadBody(sampleSession({ id: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee2' })), '198.51.100.7')
  assert.equal(response.status, 429)
})

test('没登录：页面跳登录，接口与文件返回 401', async () => {
  const env = makeEnv()
  const page = await worker.fetch(new Request('http://diag.test/'), env)
  assert.equal(page.status, 303)
  assert.equal(page.headers.get('location'), '/login')
  assert.equal((await worker.fetch(new Request('http://diag.test/api/records'), env)).status, 401)
  assert.equal((await worker.fetch(new Request('http://diag.test/records/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1/log'), env)).status, 401)
})

test('登录：口令不对 401；口令对拿到 Cookie；Bearer 口令也能看接口', async () => {
  const env = makeEnv()
  const wrong = await worker.fetch(new Request('http://diag.test/login', { method: 'POST', body: new URLSearchParams({ key: 'nope' }) }), env)
  assert.equal(wrong.status, 401)
  const cookie = await login(env)
  assert.notEqual(cookie, '')
  assert.equal(cookie.includes('correct'), false, 'Cookie 里不是口令本身')
  const bearer = await worker.fetch(new Request('http://diag.test/api/records', {
    headers: { authorization: `Bearer ${env.ACCESS_KEY}` },
  }), env)
  assert.equal(bearer.status, 200)
  assert.deepEqual(await bearer.json(), { records: [] })
  const forged = await worker.fetch(new Request('http://diag.test/api/records', { headers: { authorization: 'Bearer nope' } }), env)
  assert.equal(forged.status, 401)
})

test('原始记录可下载（解压后与上传的一致）；清单与 gzip 原件也可取', async () => {
  const env = makeEnv()
  const session = sampleSession()
  await upload(env, uploadBody(session))
  const headers = { authorization: `Bearer ${env.ACCESS_KEY}` }
  const id = '11111111-2222-3333-4444-555555555555'
  const log = await worker.fetch(new Request(`http://diag.test/records/${id}/log`, { headers }), env)
  assert.equal(log.status, 200)
  assert.equal(await log.text(), session)
  const raw = await worker.fetch(new Request(`http://diag.test/records/${id}/log?raw=1`, { headers }), env)
  assert.ok(Buffer.from(await raw.arrayBuffer()).equals(gzipSync(Buffer.from(session, 'utf8'))), 'gzip 原件逐字节一致')
  const manifest = await worker.fetch(new Request(`http://diag.test/records/${id}/manifest`, { headers }), env)
  assert.equal(((await manifest.json()) as { begin: { team: number } }).begin.team, 254)
  assert.equal((await worker.fetch(new Request('http://diag.test/records/00000000-0000-0000-0000-000000000000/log', { headers }), env)).status, 404)
})

test('复核：JSON 与表单都能写，页面显示结论；verdict 不合法 400', async () => {
  const env = makeEnv()
  const id = '11111111-2222-3333-4444-555555555555'
  await upload(env, uploadBody(sampleSession()))
  const headers = { authorization: `Bearer ${env.ACCESS_KEY}`, 'content-type': 'application/json' }
  const bad = await worker.fetch(new Request(`http://diag.test/records/${id}/review`, {
    method: 'POST', headers, body: JSON.stringify({ verdict: 'yep' }),
  }), env)
  assert.equal(bad.status, 400)
  const ok = await worker.fetch(new Request(`http://diag.test/records/${id}/review`, {
    method: 'POST', headers, body: JSON.stringify({ verdict: 'false_alarm', note: '我自己拔的网线' }),
  }), env)
  assert.deepEqual(await ok.json(), { ok: true })
  const form = await worker.fetch(new Request(`http://diag.test/records/${id}/review`, {
    method: 'POST', headers: { authorization: `Bearer ${env.ACCESS_KEY}`, 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ verdict: 'confirmed', note: '' }),
  }), env)
  assert.equal(form.status, 303)
  const cookie = await login(env)
  const page = await worker.fetch(new Request('http://diag.test/?review=none', { headers: { cookie: `msdiag=${cookie}` } }), env)
  assert.match(await page.text(), /没有记录/, '已复核的不再出现在「只看未复核」')
})

test('服务端没配口令时，查看入口一律拒绝（fail closed），上传照常', async () => {
  const env: Env = { DB: openDatabase().db }
  assert.equal((await worker.fetch(new Request('http://diag.test/'), env)).status, 500)
  assert.equal((await worker.fetch(new Request('http://diag.test/api/records'), env)).status, 500)
  assert.equal((await upload(env, uploadBody(sampleSession()))).status, 200)
})

test('未知路径 404；清单页里的用户可控文本都被转义', async () => {
  const env = makeEnv()
  const headers = { authorization: `Bearer ${env.ACCESS_KEY}` }
  assert.equal((await worker.fetch(new Request('http://diag.test/nope', { headers }), env)).status, 404)
  const id = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee3'
  await upload(env, uploadBody(sampleSession({ id })))
  await worker.fetch(new Request(`http://diag.test/records/${id}/review`, {
    method: 'POST', headers: { ...headers, 'content-type': 'application/json' },
    body: JSON.stringify({ verdict: 'confirmed', note: '<script>alert(1)</script>' }),
  }), env)
  const cookie = await login(env)
  const page = await worker.fetch(new Request('http://diag.test/', { headers: { cookie: `msdiag=${cookie}` } }), env)
  const text = await page.text()
  assert.equal(text.includes('<script>'), false)
  assert.match(text, /&lt;script&gt;/)
})
