import { test } from 'node:test'
import assert from 'node:assert/strict'
import { gzipSync } from 'node:zlib'
import { parseUpload, encodeUpload, validateManifest, UploadError, MAX_MANIFEST_BYTES, MAX_UPLOAD_BYTES } from '../src/upload.ts'
import { manifestOf, sampleSession, uploadBody } from './helpers.ts'

test('封帧 → 解析：清单与 gzip 原样取回', () => {
  const session = sampleSession()
  const parsed = parseUpload(uploadBody(session).buffer as ArrayBuffer)
  assert.equal(parsed.manifest.id, '11111111-2222-3333-4444-555555555555')
  assert.equal(parsed.manifest.begin.team, 254)
  assert.equal(parsed.manifest.begin.simulator, true)
  assert.equal(parsed.manifest.end.reason, 'operatorDisable')
  assert.deepEqual(parsed.manifest.end.summary?.enabledMs, 3000)
  assert.deepEqual(Buffer.from(parsed.log), gzipSync(Buffer.from(session, 'utf8')))
})

test('清单只保留白名单字段：没校验过的键、汇总里的字符串都不带走', () => {
  const manifest = manifestOf(sampleSession())
  ;(manifest.begin as Record<string, unknown>).hostname = 'someones-mac.local'
  ;(manifest.begin as Record<string, unknown>).notes = { nested: true }
  ;(manifest.end as Record<string, unknown>).summary = { enabledMs: 1, note: 'x', evil: { a: 1 }, 'bad key': 2 }
  const parsed = parseUpload(encodeUpload(manifest, new Uint8Array(gzipSync('x'))).buffer as ArrayBuffer)
  assert.equal('hostname' in parsed.manifest.begin, false)
  assert.equal('notes' in parsed.manifest.begin, false)
  assert.equal('type' in parsed.manifest.begin, false)
  assert.deepEqual(parsed.manifest.end.summary, { enabledMs: 1 })
})

test('拒绝：格式版本不对、id 不合法、缺 begin / end、协议不认识、队伍号越界', () => {
  const base = manifestOf(sampleSession())
  const bad: [unknown, string][] = [
    [{ ...base, format: 2 }, 'format'],
    [{ ...base, id: '../etc' }, 'id'],
    [{ ...base, id: 'short' }, 'id'],
    [{ ...base, end: undefined }, 'begin'],
    [{ ...base, begin: { ...(base.begin as object), protocol: 'can' } }, 'protocol'],
    [{ ...base, begin: { ...(base.begin as object), team: 100000 } }, 'begin.team'],
    [{ ...base, begin: { ...(base.begin as object), simulator: 'yes' } }, 'begin.simulator'],
    [{ ...base, end: { reason: 'because' } }, 'end.reason'],
    [{ ...base, begin: { ...(base.begin as object), appVersion: 'x'.repeat(100) } }, 'begin.appVersion'],
    [{ ...base, begin: { ...(base.begin as object), osVersion: 'a\u0000b' } }, 'begin.osVersion'],
  ]
  for (const [value, word] of bad) {
    assert.throws(() => validateManifest(value), (error: unknown) => error instanceof UploadError && error.status === 400 && error.message.includes(word),
      JSON.stringify(value).slice(0, 80))
  }
})

test('异常退出的补标记也能上传：end 只有 reason 与最小 summary', () => {
  const manifest = { format: 1, id: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', begin: manifestOf(sampleSession()).begin,
    end: { reason: 'uncleanExit', detectedAt: 1_764_000_000_000, summary: { uncleanExit: true } } }
  const parsed = validateManifest(manifest)
  assert.equal(parsed.end.reason, 'uncleanExit')
  assert.deepEqual(parsed.end.summary, { uncleanExit: true })
  assert.equal(parsed.end.detectedAt, 1_764_000_000_000)
})

test('拒绝：上传体过短 / 截断 / 清单长度越界 / 不是 JSON / 不是 gzip / 超过 4 MB', () => {
  const expectStatus = (body: Uint8Array, status: number, word: string): void => {
    assert.throws(() => parseUpload(body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength) as ArrayBuffer),
      (error: unknown) => error instanceof UploadError && error.status === status && error.message.includes(word))
  }
  expectStatus(new Uint8Array(10), 400, '过短')
  expectStatus(uploadBody(sampleSession()).slice(0, 30), 400, '截断')

  const huge = new Uint8Array(40) // 先得够长，才会走到清单长度这一步
  new DataView(huge.buffer).setUint32(0, MAX_MANIFEST_BYTES + 1)
  expectStatus(huge, 400, '清单长度')
  expectStatus(new Uint8Array(MAX_UPLOAD_BYTES + 1), 413, '4 MB')

  const notJson = new Uint8Array(4 + 5 + 30)
  new DataView(notJson.buffer).setUint32(0, 5)
  notJson.set([0x7b, 0x7d, 0x7d, 0x7d, 0x7d], 4) // "{}}}}"
  expectStatus(notJson, 400, 'JSON')

  const notGzip = encodeUpload(manifestOf(sampleSession()), new Uint8Array(40))
  expectStatus(notGzip, 400, 'gzip')
})
