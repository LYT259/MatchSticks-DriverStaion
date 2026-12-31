import { test } from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { EXPECTED_ACCOUNT_ID, parseArgs, resolveAccountEnv } from '../scripts/run-wrangler.mjs'

const SERVICE_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const REPO_ROOT = path.resolve(SERVICE_ROOT, '..', '..')

test('resolveAccountEnv 默认绑定个人账号 LYT，并拒绝其他账号 ID', () => {
  const fromEmpty = resolveAccountEnv({})
  assert.equal(fromEmpty.CLOUDFLARE_ACCOUNT_ID, EXPECTED_ACCOUNT_ID)

  const fromMatching = resolveAccountEnv({ CLOUDFLARE_ACCOUNT_ID: ` ${EXPECTED_ACCOUNT_ID} ` })
  assert.equal(fromMatching.CLOUDFLARE_ACCOUNT_ID, EXPECTED_ACCOUNT_ID)

  assert.throws(
    () => resolveAccountEnv({ CLOUDFLARE_ACCOUNT_ID: '00000000000000000000000000000000' }),
    /拒绝向非目标 Cloudflare 账号执行命令/,
  )
})

test('run-wrangler.mjs 命令行遇到非目标账号时直接拒绝且不调用 wrangler', () => {
  const scriptPath = path.join(SERVICE_ROOT, 'scripts', 'run-wrangler.mjs')
  const res = spawnSync(process.execPath, [scriptPath, 'whoami'], {
    env: { ...process.env, CLOUDFLARE_ACCOUNT_ID: '00000000000000000000000000000000' },
    encoding: 'utf8',
  })
  assert.equal(res.status, 1)
  assert.match(res.stderr, /拒绝向非目标 Cloudflare 账号执行命令/)
})

test('parseArgs 正确拆分 --dir 子目录与 wrangler 参数', () => {
  assert.deepEqual(parseArgs(['deploy']), { cwd: null, wranglerArgs: ['deploy'] })
  assert.deepEqual(
    parseArgs(['--dir', 'pages', 'pages', 'deploy', '.', '--branch', 'main']),
    { cwd: 'pages', wranglerArgs: ['pages', 'deploy', '.', '--branch', 'main'] },
  )
})

test('Workers、Pages 配置、package.json 与 build-app.sh 指向一致的 LYT 接收端资源', () => {
  const workerToml = fs.readFileSync(path.join(SERVICE_ROOT, 'wrangler.toml'), 'utf8')
  const pagesToml = fs.readFileSync(path.join(SERVICE_ROOT, 'pages', 'wrangler.toml'), 'utf8')
  const pkg = JSON.parse(fs.readFileSync(path.join(SERVICE_ROOT, 'package.json'), 'utf8'))
  const buildApp = fs.readFileSync(path.join(REPO_ROOT, 'scripts', 'build-app.sh'), 'utf8')

  const workerDbId = workerToml.match(/database_id\s*=\s*"([^"]+)"/)?.[1]
  const pagesDbId = pagesToml.match(/database_id\s*=\s*"([^"]+)"/)?.[1]
  const workerAccountId = workerToml.match(/account_id\s*=\s*"([^"]+)"/)?.[1]
  const pagesName = pagesToml.match(/name\s*=\s*"([^"]+)"/)?.[1]
  const workerName = workerToml.match(/name\s*=\s*"([^"]+)"/)?.[1]

  assert.equal(workerAccountId, EXPECTED_ACCOUNT_ID)
  assert.ok(workerDbId && workerDbId === pagesDbId, 'Workers 与 Pages 必须绑定同一个 D1 database_id')
  assert.equal(workerName, 'matchsticks-diagnostics')
  assert.equal(pagesName, 'matchsticks-diag')

  assert.match(pkg.scripts.deploy, /run-wrangler\.mjs/)
  assert.match(pkg.scripts['deploy:pages'], /run-wrangler\.mjs/)
  assert.match(pkg.scripts['secret:pages'], /--project-name matchsticks-diag\b/)
  assert.match(pkg.scripts['project:pages'], /project create matchsticks-diag\b/)

  assert.match(
    buildApp,
    /https:\/\/matchsticks-diag\.pages\.dev\/v1\/sessions https:\/\/matchsticks-diagnostics\.lyt-4e0\.workers\.dev\/v1\/sessions/,
  )
})
