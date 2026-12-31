// 固定绑定个人 Cloudflare 账号 LYT，防止 Wrangler 误把诊断接收端发到校队账号。
import { spawnSync } from 'node:child_process'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

export const EXPECTED_ACCOUNT_ID = '4e0ccd3aa96796ce80153e6741f1bb8b'
export const EXPECTED_ACCOUNT_NAME = 'LYT'

export function resolveAccountEnv(env = process.env) {
  const configured = env.CLOUDFLARE_ACCOUNT_ID?.trim()
  if (configured && configured !== EXPECTED_ACCOUNT_ID) {
    throw new Error(
      `拒绝向非目标 Cloudflare 账号执行命令：当前 CLOUDFLARE_ACCOUNT_ID=${configured}，` +
      `本服务固定归属个人账号 ${EXPECTED_ACCOUNT_NAME}（${EXPECTED_ACCOUNT_ID}）。`
    )
  }
  return { ...env, CLOUDFLARE_ACCOUNT_ID: EXPECTED_ACCOUNT_ID }
}

export function parseArgs(argv) {
  let cwd = null
  const wranglerArgs = []
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--dir' && i + 1 < argv.length) {
      cwd = argv[i + 1]
      i += 1
    } else {
      wranglerArgs.push(argv[i])
    }
  }
  return { cwd, wranglerArgs }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { cwd, wranglerArgs } = parseArgs(process.argv.slice(2))
  if (wranglerArgs.length === 0) {
    console.error('用法：node scripts/run-wrangler.mjs [--dir <子目录>] <wrangler 参数...>')
    process.exit(2)
  }
  let env
  try {
    env = resolveAccountEnv(process.env)
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error))
    process.exit(1)
  }
  const serviceRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
  const binName = process.platform === 'win32' ? 'wrangler.cmd' : 'wrangler'
  const wranglerBin = path.join(serviceRoot, 'node_modules', '.bin', binName)
  const result = spawnSync(wranglerBin, wranglerArgs, {
    cwd: cwd ? path.resolve(serviceRoot, cwd) : serviceRoot,
    env,
    stdio: 'inherit',
  })
  if (result.error) {
    console.error(`启动 wrangler 失败：${result.error.message}`)
    process.exit(1)
  }
  process.exit(result.status ?? 1)
}
