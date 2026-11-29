// 测试公用：用 Node 自带的 sqlite 驱动生产代码里的同一份 SQL（D1 就是 SQLite），
// 不装依赖、不联网、不占端口。

import { readFileSync } from 'node:fs'
import { DatabaseSync } from 'node:sqlite'
import type { D1Database, D1PreparedStatement, D1Result } from '../src/types.ts'
import { gzipSync } from 'node:zlib'
import { encodeUpload } from '../src/upload.ts'

class SqliteStatement implements D1PreparedStatement {
  statement: DatabaseSync
  sql: string
  values: unknown[] = []

  constructor(statement: DatabaseSync, sql: string) {
    this.statement = statement
    this.sql = sql
  }

  bind(...values: unknown[]): D1PreparedStatement {
    this.values = values
    return this
  }

  async first<T = unknown>(): Promise<T | null> {
    const row = this.statement.prepare(this.sql).get(...this.values)
    return (row ?? null) as T | null
  }

  async run(): Promise<D1Result> {
    const outcome = this.statement.prepare(this.sql).run(...this.values)
    return { success: true, results: [], meta: { changes: Number(outcome.changes) } }
  }

  async all<T = unknown>(): Promise<D1Result<T>> {
    const rows = this.statement.prepare(this.sql).all(...this.values)
    return { success: true, results: rows as T[], meta: {} }
  }
}

class SqliteD1 implements D1Database {
  raw: DatabaseSync

  constructor(raw: DatabaseSync) {
    this.raw = raw
  }

  prepare(query: string): D1PreparedStatement {
    return new SqliteStatement(this.raw, query)
  }
}

/** 一份按 schema.sql 建好的内存库 */
export function openDatabase(): { db: D1Database; raw: DatabaseSync } {
  const raw = new DatabaseSync(':memory:')
  // 整份脚本一次交给 exec：注释由 SQLite 自己忽略
  raw.exec(readFileSync(new URL('../schema.sql', import.meta.url), 'utf8'))
  return { db: new SqliteD1(raw), raw }
}

/** 一份最小的合法 .mssession 文本（begin + end 两行） */
export function sampleSession(overrides: Partial<{ id: string; team: number; reason: string; summary: Record<string, unknown> }> = {}): string {
  const begin = {
    type: 'begin', format: 1, id: overrides.id ?? '11111111-2222-3333-4444-555555555555', startedAt: 1_764_000_003_020,
    appVersion: '0.1.0-test', build: '7', osVersion: 'Version 26.1', architecture: 'arm64', cpuCores: 10, memoryGB: 32,
    language: 'system', protocol: 'ni', simulator: true, team: overrides.team ?? 254, manualIP: '127.0.0.1',
    candidates: ['127.0.0.1'], connectedHost: '127.0.0.1', mode: 'teleoperated', alliance: 'red1', practice: false,
    controlPeriodMs: 20, silenceLimitMs: 1250, heartbeatLimitMs: 200, connectedBeforeMs: 20,
  }
  const end = {
    type: 'end', t: 3.0, endedAt: 1_764_000_006_020, enabledEndedAt: 1_764_000_006_020,
    reason: overrides.reason ?? 'operatorDisable', summary: overrides.summary ?? {
      enabledMs: 3000, enabledTicks: 150, enabledResponses: 150, sendFailures: 0, tickGaps: 0, maxTickGapMs: 0,
      wallGaps: 0, linkLostWhileEnabled: 0, firstLinkLostAtMs: -1, uiStalls: 0, maxUiStallMs: 0,
      maxLossPercent: 0, highLossSeconds: 0, robotWatchdogNotFedSeconds: 0, brownoutSeconds: 0,
      estop: false, reconnectMs: -1, uncleanExit: false,
    },
  }
  return [begin, { type: 'ticks', runs: [[150, 7, 0.02]] }, end].map((row) => JSON.stringify(row)).join('\n') + '\n'
}

/** 客户端的清单 = 记录文件里的 begin 行与 end 行 */
export function manifestOf(sessionText: string): Record<string, unknown> {
  const rows = sessionText.trim().split('\n').map((line) => JSON.parse(line) as Record<string, unknown>)
  return { format: 1, id: rows[0]?.id, begin: rows[0], end: rows[rows.length - 1] }
}

export function gz(bytes: string): Uint8Array {
  return new Uint8Array(gzipSync(Buffer.from(bytes, 'utf8')))
}

/** 一次上传的请求体（4 字节清单长度 + 清单 JSON + gzip） */
export function uploadBody(sessionText: string): Uint8Array {
  return encodeUpload(manifestOf(sessionText), gz(sessionText))
}
