import { test } from 'node:test'
import assert from 'node:assert/strict'
import { classify } from '../src/label.ts'
import type { EndInput } from '../src/label.ts'

const baseline: EndInput = {
  reason: 'operatorDisable',
  summary: {
    enabledMs: 3000, enabledTicks: 150, enabledResponses: 150, sendFailures: 0, tickGaps: 0, maxTickGapMs: 0,
    wallGaps: 0, linkLostWhileEnabled: 0, firstLinkLostAtMs: -1, uiStalls: 0, maxUiStallMs: 0,
    maxLossPercent: 0, highLossSeconds: 0, robotWatchdogNotFedSeconds: 0, brownoutSeconds: 0,
    estop: false, reconnectMs: -1, uncleanExit: false,
  },
}

function withSummary(patch: Record<string, unknown>, reason = baseline.reason): EndInput {
  return { reason, summary: { ...baseline.summary, ...patch } }
}

test('什么都没发生的操作员失能是 ok，归因为操作员', () => {
  const result = classify(baseline)
  assert.deepEqual(result, { label: 'ok', reasons: [], attribution: ['operator'] })
})

test('problem：使能期间断链', () => {
  const result = classify(withSummary({ linkLostWhileEnabled: 1, firstLinkLostAtMs: 1020, reconnectMs: 4490 }, 'autoDisable'))
  assert.equal(result.label, 'problem')
  assert.deepEqual(result.reasons, ['link-lost-while-enabled'])
  // 我方照发、无应答：提示网络或机器人侧
  assert.deepEqual(result.attribution, ['network-or-robot-side'])
})

test('problem：UI 看门狗触发，提示 DS 侧', () => {
  const result = classify(withSummary({ uiStalls: 1, maxUiStallMs: 210 }, 'watchdog'))
  assert.equal(result.label, 'problem')
  assert.deepEqual(result.reasons, ['ui-watchdog'])
  assert.deepEqual(result.attribution, ['ds-side'])
})

test('problem：使能中异常退出；缺失的指标按未知处理，不当成 0 也不崩', () => {
  const result = classify({ reason: 'uncleanExit', summary: { uncleanExit: true } })
  assert.equal(result.label, 'problem')
  assert.deepEqual(result.reasons, ['unclean-exit'])
  assert.deepEqual(result.attribution, ['ds-side'])
})

test('problem：自动失能却没断链（连接目标变更 / 网卡绑定失败）', () => {
  const result = classify(withSummary({}, 'autoDisable'))
  assert.equal(result.label, 'problem')
  assert.deepEqual(result.reasons, ['auto-disable-other'])
})

test('problem 与 suspect 同时命中时取 problem，原因都列出', () => {
  const result = classify(withSummary({ linkLostWhileEnabled: 2, highLossSeconds: 5, reconnectMs: 20000 }, 'autoDisable'))
  assert.equal(result.label, 'problem')
  assert.deepEqual(result.reasons, ['link-lost-while-enabled', 'high-loss', 'slow-reconnect'])
})

test('suspect：急停、发送失败、节拍中断、丢包、机器人未喂狗、掉压、使能中退出、睡眠、重连慢', () => {
  const cases: [Record<string, unknown>, string, string][] = [
    [{ estop: true }, 'estop', 'estop'],
    [{ sendFailures: 3 }, 'operatorDisable', 'send-failures'],
    [{ tickGaps: 1, maxTickGapMs: 120 }, 'operatorDisable', 'tick-gaps'],
    [{ highLossSeconds: 1 }, 'operatorDisable', 'high-loss'],
    [{ maxLossPercent: 45 }, 'operatorDisable', 'high-loss'],
    [{ robotWatchdogNotFedSeconds: 2 }, 'operatorDisable', 'robot-watchdog-not-fed'],
    [{ brownoutSeconds: 1 }, 'operatorDisable', 'brownout'],
    [{}, 'appQuit', 'app-quit-while-enabled'],
    [{ wallGaps: 1 }, 'operatorDisable', 'sleep'],
    [{ reconnectMs: 12000 }, 'autoDisable', 'slow-reconnect'],
  ]
  for (const [patch, reason, expected] of cases) {
    const result = classify(withSummary(patch, reason))
    assert.equal(result.label, reason === 'autoDisable' ? 'problem' : 'suspect', `${expected}: label`)
    assert.ok(result.reasons.includes(expected), `${expected}: reasons=${result.reasons}`)
  }
})

test('归因提示可以同时成立；练习时序失能归操作员', () => {
  const result = classify(withSummary({ tickGaps: 1, linkLostWhileEnabled: 1, brownoutSeconds: 1 }, 'autoDisable'))
  assert.deepEqual(result.attribution, ['ds-side', 'network-or-robot-side', 'robot-side'])
  assert.deepEqual(classify(withSummary({}, 'practiceDisable')).attribution, ['operator'])
})

test('指标是非法值时按未知处理，不会误判也不会抛错', () => {
  const result = classify(withSummary({ linkLostWhileEnabled: '1', uiStalls: Number.NaN, highLossSeconds: null }))
  assert.equal(result.label, 'ok')
})
