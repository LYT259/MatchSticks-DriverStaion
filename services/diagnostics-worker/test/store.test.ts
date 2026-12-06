import { test } from 'node:test'
import assert from 'node:assert/strict'
import { gzipSync } from 'node:zlib'
import { Store, DAILY_UPLOAD_LIMIT, OK_BLOB_DAYS, FLAGGED_BLOB_DAYS } from '../src/store.ts'
import { classify } from '../src/label.ts'
import { openDatabase, sampleSession, gz } from './helpers.ts'

const DAY = 86_400_000
const NOW = Date.UTC(2026, 10, 29, 12, 0, 0)

async function insertSample(store: Store, id: string, overrides: Parameters<typeof sampleSession>[0] = {}, receivedAt = NOW): Promise<void> {
  const session = sampleSession({ id, ...overrides })
  const text = session.split('\n').filter((line) => line.trim().length > 0)
  const begin = JSON.parse(text[0] ?? '{}') as Record<string, unknown>
  const end = JSON.parse(text[text.length - 1] ?? '{}') as Record<string, unknown>
  const manifest = { format: 1 as const, id, begin, end }
  const label = classify({ reason: String(end.reason), summary: end.summary as Record<string, unknown> })
  const outcome = await store.insert(manifest, label, gz(session), receivedAt)
  assert.equal(outcome, 'inserted', `${id} 应首次插入成功`)
}

test('插入、按主键去重；清单与原始记录能原样取回', async () => {
  const { db } = openDatabase()
  const store = new Store(db)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee')
  // 同一份内容再传一次：id 相同，按主键去重
  const session = sampleSession({ id: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' })
  const rows = session.split('\n').filter((line) => line.trim().length > 0)
  const end = JSON.parse(rows.at(-1) ?? '{}') as Record<string, unknown>
  const begin = JSON.parse(rows[0] ?? '{}') as Record<string, unknown>
  const again = await store.insert(
    { format: 1, id: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', begin, end },
    classify({ reason: 'operatorDisable', summary: {} }), gz(session), NOW + 1,
  )
  assert.equal(again, 'duplicate')

  const detail = await store.get('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee')
  assert.equal(detail?.team, 254)
  assert.equal(detail?.label, 'ok')
  assert.equal(detail?.enabledMs, 3000)
  assert.equal(detail?.hasLog, true)
  assert.equal(JSON.parse(detail?.manifest ?? '{}').id, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee')
  assert.ok(Buffer.from((await store.getLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee')) ?? new Uint8Array(0))
    .equals(gzipSync(Buffer.from(session, 'utf8'))), '原始记录逐字节一致')
  assert.equal(await store.get('00000000-0000-0000-0000-000000000000'), null)
})

test('列表：按标签、队伍、版本、未复核筛选，按收到时间倒序，行里不带原始记录', async () => {
  const { db, raw } = openDatabase()
  const store = new Store(db)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', {}, NOW - 3000)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee2', { team: 8, reason: 'estop' }, NOW - 2000)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee3', { team: 8, reason: 'autoDisable', summary: { linkLostWhileEnabled: 1 } }, NOW - 1000)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee4', { team: 8, reason: 'autoDisable', summary: { linkLostWhileEnabled: 1 } }, NOW)

  const all = await store.list({ limit: 10 })
  assert.deepEqual(all.map((row) => row.id.slice(-1)), ['4', '3', '2', '1'])
  assert.deepEqual(all.map((row) => row.label), ['problem', 'problem', 'suspect', 'ok'])
  assert.deepEqual((await store.list({ label: 'problem', limit: 10 })).map((row) => row.id.slice(-1)), ['4', '3'])
  assert.deepEqual((await store.list({ team: 8, limit: 10 })).map((row) => row.id.slice(-1)), ['4', '3', '2'])
  assert.deepEqual((await store.list({ version: '0.1.0-test', limit: 10 })).length, 4)
  assert.deepEqual((await store.list({ version: '9.9.9', limit: 10 })), [])
  const problem = all[0]
  assert.ok(problem)
  assert.deepEqual(problem.reasons, ['link-lost-while-enabled'])
  assert.deepEqual(problem.attribution, ['network-or-robot-side'])
  assert.equal('log' in problem, false)
  const columns = raw.prepare("SELECT COUNT(*) AS n FROM sessions WHERE log IS NULL").get() as { n: number }
  assert.equal(columns.n, 0)
})

test('复核结论可写入、可改写；列表的「只看未复核」随之变化', async () => {
  const { db } = openDatabase()
  const store = new Store(db)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', { reason: 'watchdog', summary: { uiStalls: 1 } })
  assert.equal((await store.list({ review: 'none', limit: 10 })).length, 1)
  assert.equal(await store.setReview('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', 'false_alarm', '测试时拔了网线', NOW), true)
  assert.equal(await store.setReview('00000000-0000-0000-0000-000000000000', 'confirmed', '', NOW), false)
  assert.equal((await store.list({ review: 'none', limit: 10 })).length, 0)
  const row = (await store.list({ limit: 10 }))[0]
  assert.equal(row?.reviewVerdict, 'false_alarm')
  assert.equal(row?.reviewNote, '测试时拔了网线')
  assert.equal(row?.reviewedAt, NOW)
})

test('每日来源上限：先记后判，被拒的也计数；跨天从零开始', async () => {
  const { db } = openDatabase()
  const store = new Store(db)
  assert.equal(await store.takeUploadQuota('2026-11-29', 'source-a'), 1)
  assert.equal(await store.takeUploadQuota('2026-11-29', 'source-a'), 2)
  assert.equal(await store.takeUploadQuota('2026-11-29', 'source-b'), 1)
  assert.equal(await store.takeUploadQuota('2026-11-30', 'source-a'), 1)
  assert.equal(DAILY_UPLOAD_LIMIT, 300)
})

test('保留清理：每天最多跑一次；ok 的原始数据 30 天后置空，可疑 / 有问题的 180 天后置空；清单与复核结论保留', async () => {
  const { db } = openDatabase()
  const store = new Store(db)
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', {}, NOW - (OK_BLOB_DAYS + 1) * DAY)                 // 旧 ok
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee2', {}, NOW - (OK_BLOB_DAYS - 1) * DAY)                 // 新 ok
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee3', { reason: 'watchdog', summary: { uiStalls: 1 } },
    NOW - (FLAGGED_BLOB_DAYS + 1) * DAY)                                                                     // 旧 problem
  await insertSample(store, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee4', { reason: 'watchdog', summary: { uiStalls: 1 } },
    NOW - (OK_BLOB_DAYS + 1) * DAY)                                                                          // 31 天的 problem：保留
  await store.setReview('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1', 'false_alarm', 'no', NOW)
  await store.takeUploadQuota('2026-10-01', 'stale')

  const first = await store.cleanupIfDue(NOW)
  assert.deepEqual(first, { ran: true, okBlanked: 1, flaggedBlanked: 1 })
  const hasLog = async (id: string): Promise<boolean> => (await store.get(id))?.hasLog ?? false
  assert.equal(await hasLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1'), false)
  assert.equal(await hasLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee2'), true)
  assert.equal(await hasLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee3'), false)
  assert.equal(await hasLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee4'), true)

  // 行都还在，清单与复核结论没丢
  assert.equal((await store.list({ limit: 10 })).length, 4)
  const reviewed = (await store.get('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1'))?.reviewVerdict
  assert.equal(reviewed, 'false_alarm')
  assert.equal(await store.getLog('aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeee1'), null)

  // 同一天不再跑；隔天再跑一次，什么都不用清
  assert.deepEqual(await store.cleanupIfDue(NOW + 1000), { ran: false, okBlanked: 0, flaggedBlanked: 0 })
  assert.deepEqual(await store.cleanupIfDue(NOW + DAY), { ran: true, okBlanked: 0, flaggedBlanked: 0 })
})
