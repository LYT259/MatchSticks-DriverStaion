// 规则初筛：只看客户端随上传附带的汇总指标，不解析时序。
//
// 标签只是筛子，不是结论（ADR-0011）：有疑点一律标可疑 / 有问题，由人复核原始记录。
// 队伍自己关机、拔线造成的断链会被标成 problem，这是已知且接受的误报。

export type Label = 'ok' | 'suspect' | 'problem'

export interface EndInput {
  reason: string
  summary: Record<string, unknown>
}

export interface LabelResult {
  label: Label
  /** 触发标签的原因，稳定的小写短横线标识 */
  reasons: string[]
  /** 归因提示，仅供复核参考 */
  attribution: string[]
}

export const LABELS: Label[] = ['ok', 'suspect', 'problem']

/** 汇总指标是数字才是已知；缺失或非数字按未知（-1）处理，异常退出补标记的记录就是这种情况 */
function count(summary: Record<string, unknown>, key: string): number {
  const value = summary[key]
  return typeof value === 'number' && Number.isFinite(value) ? value : -1
}

function has(summary: Record<string, unknown>, key: string): boolean {
  return summary[key] === true
}

export function isLabel(value: unknown): value is Label {
  return typeof value === 'string' && (LABELS as string[]).includes(value)
}

export function classify(end: EndInput): LabelResult {
  const summary = end.summary ?? {}
  const reasons: string[] = []
  const attribution: string[] = []

  const unclean = end.reason === 'uncleanExit' || has(summary, 'uncleanExit')
  const linkLost = count(summary, 'linkLostWhileEnabled')
  const uiStalls = count(summary, 'uiStalls')
  const tickGaps = count(summary, 'tickGaps')
  const sendFailures = count(summary, 'sendFailures')
  const reconnectMs = count(summary, 'reconnectMs')

  // problem：有一项就说明这次使能出了状况
  if (unclean) reasons.push('unclean-exit')
  if (linkLost > 0) reasons.push('link-lost-while-enabled')
  if (uiStalls > 0) reasons.push('ui-watchdog')
  // 自动失能却没断链：连接目标变更、机器人网卡绑定失败之类
  if (end.reason === 'autoDisable' && linkLost <= 0 && !unclean) reasons.push('auto-disable-other')

  // suspect：值得看一眼，但不一定是问题
  const suspects: string[] = []
  if (end.reason === 'estop' || has(summary, 'estop')) suspects.push('estop')
  if (sendFailures > 0) suspects.push('send-failures')
  if (tickGaps > 0) suspects.push('tick-gaps')
  if (count(summary, 'highLossSeconds') > 0 || count(summary, 'maxLossPercent') > 20) suspects.push('high-loss')
  if (count(summary, 'robotWatchdogNotFedSeconds') > 0) suspects.push('robot-watchdog-not-fed')
  if (count(summary, 'brownoutSeconds') > 0) suspects.push('brownout')
  if (end.reason === 'appQuit') suspects.push('app-quit-while-enabled')
  if (count(summary, 'wallGaps') > 0) suspects.push('sleep')
  if (reconnectMs >= 10000) suspects.push('slow-reconnect')

  // 归因提示：可以同时成立
  const dsSide = unclean || end.reason === 'appQuit' || uiStalls > 0 || tickGaps > 0 || sendFailures > 0
  if (dsSide) attribution.push('ds-side')
  if (linkLost > 0) attribution.push('network-or-robot-side')
  if (count(summary, 'robotWatchdogNotFedSeconds') > 0 || count(summary, 'brownoutSeconds') > 0) {
    attribution.push('robot-side')
  }
  if (end.reason === 'operatorDisable' || end.reason === 'practiceDisable' || end.reason === 'estop') {
    attribution.push('operator')
  }

  return {
    label: reasons.length > 0 ? 'problem' : suspects.length > 0 ? 'suspect' : 'ok',
    reasons: [...reasons, ...suspects],
    attribution,
  }
}
