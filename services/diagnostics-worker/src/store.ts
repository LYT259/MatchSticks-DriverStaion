// 存取层：D1（SQLite）。SQL 只写在这里，其余模块只认这里的接口；
// 测试用 Node 自带的 sqlite 驱动同一份 SQL，不需要真连 Cloudflare。

import type { D1Database } from './types.ts'
import type { Label, LabelResult } from './label.ts'
import type { Manifest } from './upload.ts'

/** ok 记录的原始数据保留天数；之后只留清单 */
export const OK_BLOB_DAYS = 30
/** suspect / problem 记录的原始数据保留天数 */
export const FLAGGED_BLOB_DAYS = 180
/** 每个来源每天最多收多少份（一支队伍一天使能 300 次已经很离谱） */
export const DAILY_UPLOAD_LIMIT = 300
export const MAX_LIST_ROWS = 500
export const REVIEW_VERDICTS = ['confirmed', 'false_alarm', 'follow_up'] as const
export type ReviewVerdict = (typeof REVIEW_VERDICTS)[number]

export interface SessionView {
  id: string
  receivedAt: number
  team: number
  appVersion: string
  build: string
  osVersion: string
  protocol: string
  simulator: boolean
  practice: boolean
  endReason: string
  startedAt: number
  enabledMs: number
  reconnectMs: number
  label: Label
  reasons: string[]
  attribution: string[]
  reviewVerdict: ReviewVerdict | null
  reviewNote: string | null
  reviewedAt: number | null
  hasLog: boolean
}

export interface SessionDetail extends SessionView {
  manifest: string
}

export interface ListFilter {
  label?: Label
  team?: number
  version?: string
  /** none = 只看还没复核的 */
  review?: 'none'
  limit: number
}

interface Row {
  id: string
  received_at: number
  team: number
  app_version: string
  build: string
  os_version: string
  protocol: string
  simulator: number
  practice: number
  end_reason: string
  started_at: number
  enabled_ms: number
  reconnect_ms: number
  label: string
  reasons: string
  attribution: string
  review_verdict: string | null
  review_note: string | null
  reviewed_at: number | null
  has_log: number
  manifest?: string
}

const COLUMNS = `id, received_at, team, app_version, build, os_version, protocol, simulator, practice,
  end_reason, started_at, enabled_ms, reconnect_ms, label, reasons, attribution,
  review_verdict, review_note, reviewed_at, LENGTH(log) AS has_log`

function parseList(text: string): string[] {
  try {
    const value: unknown = JSON.parse(text)
    return Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : []
  } catch {
    return []
  }
}

function toView(row: Row): SessionView {
  return {
    id: row.id,
    receivedAt: row.received_at,
    team: row.team,
    appVersion: row.app_version,
    build: row.build,
    osVersion: row.os_version,
    protocol: row.protocol,
    simulator: row.simulator !== 0,
    practice: row.practice !== 0,
    endReason: row.end_reason,
    startedAt: row.started_at,
    enabledMs: row.enabled_ms,
    reconnectMs: row.reconnect_ms,
    label: row.label as Label,
    reasons: parseList(row.reasons),
    attribution: parseList(row.attribution),
    reviewVerdict: row.review_verdict as ReviewVerdict | null,
    reviewNote: row.review_note,
    reviewedAt: row.reviewed_at,
    hasLog: row.has_log > 0,
  }
}

export class Store {
  db: D1Database

  constructor(db: D1Database) {
    this.db = db
  }

  async insert(manifest: Manifest, label: LabelResult, log: Uint8Array, receivedAt: number): Promise<'inserted' | 'duplicate'> {
    const begin = manifest.begin
    const end = manifest.end
    const summary = (end.summary ?? {}) as Record<string, unknown>
    const result = await this.db.prepare(
      `INSERT OR IGNORE INTO sessions (
         id, received_at, team, app_version, build, os_version, protocol, simulator, practice,
         end_reason, started_at, enabled_ms, reconnect_ms, label, reasons, attribution, manifest, log
       ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)`,
    ).bind(
      manifest.id, receivedAt, begin.team, begin.appVersion, String(begin.build ?? ''),
      String(begin.osVersion ?? ''), begin.protocol, begin.simulator ? 1 : 0, begin.practice ? 1 : 0,
      end.reason, begin.startedAt ?? 0,
      typeof summary.enabledMs === 'number' ? summary.enabledMs : 0,
      typeof summary.reconnectMs === 'number' ? summary.reconnectMs : -1,
      label.label, JSON.stringify(label.reasons), JSON.stringify(label.attribution),
      JSON.stringify(manifest), log,
    ).run()
    return (result.meta.changes ?? 0) > 0 ? 'inserted' : 'duplicate'
  }

  /** 记一次上传并返回该来源今天的累计数（先记后判，被拒的请求也计数） */
  async takeUploadQuota(day: string, source: string): Promise<number> {
    const row = await this.db.prepare(
      `INSERT INTO uploads_by_day (day, source, count) VALUES (?1, ?2, 1)
       ON CONFLICT(day, source) DO UPDATE SET count = count + 1
       RETURNING count`,
    ).bind(day, source).first<{ count: number }>()
    return row?.count ?? 0
  }

  async list(filter: ListFilter): Promise<SessionView[]> {
    const where: string[] = []
    const values: unknown[] = []
    if (filter.label) { where.push('label = ?'); values.push(filter.label) }
    if (filter.team !== undefined) { where.push('team = ?'); values.push(filter.team) }
    if (filter.version) { where.push('app_version = ?'); values.push(filter.version) }
    if (filter.review === 'none') { where.push('review_verdict IS NULL') }
    const sql = `SELECT ${COLUMNS} FROM sessions ${where.length > 0 ? 'WHERE ' + where.join(' AND ') : ''}
      ORDER BY received_at DESC LIMIT ?`
    values.push(filter.limit)
    const result = await this.db.prepare(sql).bind(...values).all<Row>()
    return result.results.map(toView)
  }

  async get(id: string): Promise<SessionDetail | null> {
    const row = await this.db.prepare(`SELECT ${COLUMNS}, manifest FROM sessions WHERE id = ?1`).bind(id).first<Row>()
    return row ? { ...toView(row), manifest: row.manifest ?? '' } : null
  }

  async getLog(id: string): Promise<Uint8Array | null> {
    const row = await this.db.prepare('SELECT log FROM sessions WHERE id = ?1').bind(id).first<{ log: Uint8Array | ArrayBuffer }>()
    if (!row?.log) return null
    // 按保留策略置空后存的是空 BLOB：对调用方来说等同于不存在
    const log = row.log instanceof Uint8Array ? row.log : new Uint8Array(row.log)
    return log.byteLength > 0 ? log : null
  }

  async setReview(id: string, verdict: ReviewVerdict, note: string, at: number): Promise<boolean> {
    const result = await this.db.prepare(
      'UPDATE sessions SET review_verdict = ?1, review_note = ?2, reviewed_at = ?3 WHERE id = ?4',
    ).bind(verdict, note, at, id).run()
    return (result.meta.changes ?? 0) > 0
  }

  /**
   * 每天最多跑一次的保留清理：ok 的原始数据过了 OK_BLOB_DAYS 置空，
   * suspect / problem 的过了 FLAGGED_BLOB_DAYS 置空；清单与复核结论永久保留。
   * 顺带清掉两天前的来源计数。挂在上传路径上，不需要额外的定时器。
   */
  async cleanupIfDue(now: number): Promise<{ ran: boolean; okBlanked: number; flaggedBlanked: number }> {
    const day = new Date(now).toISOString().slice(0, 10)
    const last = await this.db.prepare("SELECT value FROM meta WHERE key = 'cleanup_day'").first<{ value: string }>()
    if (last?.value === day) return { ran: false, okBlanked: 0, flaggedBlanked: 0 }
    const ok = await this.db.prepare("UPDATE sessions SET log = X'' WHERE label = 'ok' AND LENGTH(log) > 0 AND received_at < ?1")
      .bind(now - OK_BLOB_DAYS * 86_400_000).run()
    const flagged = await this.db.prepare("UPDATE sessions SET log = X'' WHERE label != 'ok' AND LENGTH(log) > 0 AND received_at < ?1")
      .bind(now - FLAGGED_BLOB_DAYS * 86_400_000).run()
    await this.db.prepare("INSERT INTO meta (key, value) VALUES ('cleanup_day', ?1) ON CONFLICT(key) DO UPDATE SET value = ?1")
      .bind(day).run()
    await this.db.prepare('DELETE FROM uploads_by_day WHERE day < ?1').bind(day).run()
    return { ran: true, okBlanked: ok.meta.changes ?? 0, flaggedBlanked: flagged.meta.changes ?? 0 }
  }
}
