// 只声明本服务用到的 Workers 运行时类型（结构化，够用即可）。
// 完整类型见 @cloudflare/workers-types；这里不依赖它，是为了让测试在纯 Node 下零依赖运行。

export interface D1Result<T = unknown> {
  success: boolean
  results: T[]
  meta: { changes?: number; duration?: number } & Record<string, unknown>
}

export interface D1PreparedStatement {
  bind(...values: unknown[]): D1PreparedStatement
  first<T = unknown>(): Promise<T | null>
  run(): Promise<D1Result>
  all<T = unknown>(): Promise<D1Result<T>>
}

export interface D1Database {
  prepare(query: string): D1PreparedStatement
}

export interface Env {
  DB: D1Database
  /** 清单页与复核接口的访问口令（Worker secret）。未配置时所有查看入口一律拒绝 */
  ACCESS_KEY?: string
}
