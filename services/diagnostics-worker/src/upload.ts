// 上传体的解析与校验（ADR-0011）：4 字节大端清单长度 + 清单 JSON + 记录文件的 gzip。
//
// Worker 免费版每次调用只有 10ms CPU，所以这里只做定长读取与字段校验：不解压、不解析时序。
// 客户端无处藏密钥（公开二进制），所以上传不设口令，靠格式校验、体积上限与按来源的每日上限挡滥用。

export const MAX_UPLOAD_BYTES = 4 * 1024 * 1024
export const MAX_MANIFEST_BYTES = 64 * 1024
/** gzip 头尾固定 10 + 8 字节，再短不可能是任何有效内容 */
export const MIN_LOG_BYTES = 20
export const MAX_TEXT = 200
export const MAX_CANDIDATES = 16

export const END_REASONS = [
  'operatorDisable', 'practiceDisable', 'autoDisable', 'watchdog',
  'estop', 'appQuit', 'uncleanExit',
] as const

export interface Manifest {
  format: 1
  id: string
  begin: Record<string, unknown>
  end: Record<string, unknown>
}

export interface ParsedUpload {
  manifest: Manifest
  /** 记录文件（.mssession）的 gzip 原样字节 */
  log: Uint8Array
}

export class UploadError extends Error {
  status: number
  constructor(status: number, message: string) {
    super(message)
    this.status = status
  }
}

const ID_PATTERN = /^[A-Za-z0-9-]{8,64}$/

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function text(value: unknown, field: string, max = MAX_TEXT): string {
  if (typeof value !== 'string') throw new UploadError(400, `${field} 必须是字符串`)
  if (value.length > max) throw new UploadError(400, `${field} 过长`)
  // 不许带控制字符：清单会原样显示在网页上
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(value)) throw new UploadError(400, `${field} 含控制字符`)
  return value
}

function integer(value: unknown, field: string, min: number, max: number): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < min || value > max) {
    throw new UploadError(400, `${field} 须为 ${min}–${max} 的整数`)
  }
  return value
}

/**
 * 清单 = 记录文件的 begin 行与 end 行（含汇总指标）。
 * 返回的是**只含白名单字段**的新对象：清单会进库、上页面，不带任何没校验过的东西。
 */
export function validateManifest(value: unknown): Manifest {
  if (!isRecord(value)) throw new UploadError(400, '清单必须是 JSON 对象')
  if (value.format !== 1) throw new UploadError(400, '不支持的 format 版本')
  if (typeof value.id !== 'string' || !ID_PATTERN.test(value.id)) throw new UploadError(400, 'id 不合法')
  if (!isRecord(value.begin) || !isRecord(value.end)) throw new UploadError(400, '清单须含 begin 与 end')

  const raw = value.begin
  const begin: Record<string, unknown> = {
    team: integer(raw.team, 'begin.team', 0, 99999),
    protocol: raw.protocol,
    simulator: raw.simulator,
    startedAt: integer(raw.startedAt, 'begin.startedAt', 0, Number.MAX_SAFE_INTEGER),
    appVersion: text(raw.appVersion, 'begin.appVersion', 64),
  }
  if (begin.protocol !== 'ni' && begin.protocol !== 'mrc') throw new UploadError(400, 'begin.protocol 只能是 ni / mrc')
  if (typeof begin.simulator !== 'boolean') throw new UploadError(400, 'begin.simulator 必须是布尔')
  for (const field of ['build', 'osVersion', 'connectedHost', 'manualIP', 'language', 'mode'] as const) {
    if (raw[field] !== undefined) begin[field] = text(raw[field], `begin.${field}`, field === 'osVersion' ? MAX_TEXT : 64)
  }
  if (raw.practice !== undefined) {
    if (typeof raw.practice !== 'boolean') throw new UploadError(400, 'begin.practice 必须是布尔')
    begin.practice = raw.practice
  }
  if (raw.candidates !== undefined) {
    if (!Array.isArray(raw.candidates) || raw.candidates.length > MAX_CANDIDATES) {
      throw new UploadError(400, 'begin.candidates 不合法')
    }
    begin.candidates = raw.candidates.map((candidate, index) => text(candidate, `begin.candidates[${index}]`, 64))
  }

  const rawEnd = value.end
  if (typeof rawEnd.reason !== 'string' || !(END_REASONS as readonly string[]).includes(rawEnd.reason)) {
    throw new UploadError(400, 'end.reason 不在已知取值内')
  }
  const end: Record<string, unknown> = { reason: rawEnd.reason }
  if (rawEnd.enabledEndedAt !== undefined) end.enabledEndedAt = integer(rawEnd.enabledEndedAt, 'end.enabledEndedAt', 0, Number.MAX_SAFE_INTEGER)
  if (rawEnd.detectedAt !== undefined) end.detectedAt = integer(rawEnd.detectedAt, 'end.detectedAt', 0, Number.MAX_SAFE_INTEGER)
  if (rawEnd.summary !== undefined) {
    if (!isRecord(rawEnd.summary)) throw new UploadError(400, 'end.summary 必须是对象')
    end.summary = sanitizeSummary(rawEnd.summary)
  }

  return { format: 1, id: value.id, begin, end }
}

/** 汇总指标只保留有限数值与布尔；字符串、嵌套对象一律丢弃 */
function sanitizeSummary(summary: Record<string, unknown>): Record<string, number | boolean> {
  const clean: Record<string, number | boolean> = {}
  for (const [key, value] of Object.entries(summary)) {
    if (!/^[A-Za-z][A-Za-z0-9]{0,47}$/.test(key)) continue
    if (typeof value === 'boolean') clean[key] = value
    else if (typeof value === 'number' && Number.isFinite(value) && Math.abs(value) <= Number.MAX_SAFE_INTEGER) clean[key] = value
  }
  return clean
}

/** 客户端与测试共用的封帧方式 */
export function encodeUpload(manifest: unknown, gzLog: Uint8Array): Uint8Array {
  const manifestBytes = new TextEncoder().encode(JSON.stringify(manifest))
  const body = new Uint8Array(4 + manifestBytes.length + gzLog.length)
  new DataView(body.buffer).setUint32(0, manifestBytes.length, false)
  body.set(manifestBytes, 4)
  body.set(gzLog, 4 + manifestBytes.length)
  return body
}

export function parseUpload(body: ArrayBuffer): ParsedUpload {
  if (body.byteLength > MAX_UPLOAD_BYTES) throw new UploadError(413, '上传体超过 4 MB')
  if (body.byteLength < 4 + 1 + MIN_LOG_BYTES) throw new UploadError(400, '上传体过短')
  const manifestLength = new DataView(body).getUint32(0, false)
  if (manifestLength < 2 || manifestLength > MAX_MANIFEST_BYTES) throw new UploadError(400, '清单长度不合法')
  if (4 + manifestLength + MIN_LOG_BYTES > body.byteLength) throw new UploadError(400, '上传体被截断')

  let parsed: unknown
  try {
    parsed = JSON.parse(new TextDecoder().decode(new Uint8Array(body, 4, manifestLength)))
  } catch {
    throw new UploadError(400, '清单不是合法 JSON')
  }
  const manifest = validateManifest(parsed)

  const log = new Uint8Array(body, 4 + manifestLength)
  if (log[0] !== 0x1f || log[1] !== 0x8b) throw new UploadError(400, '记录不是 gzip')
  return { manifest, log }
}
