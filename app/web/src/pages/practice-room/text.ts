// Use the system locale, as in the Phase 1 UI port. Both sets of labels have the same keys.
const zh = {
  page: "联机练习赛", preview: "本机预览", previewHint: "房间操作仅在这台电脑演示。",
  create: "创建房间", createHint: "担任房主，分配联盟站位并统一开赛。", createAction: "创建练习房间",
  join: "加入房间", joinHint: "输入任意六位数字，以队员身份体验。", code: "房间码",
  host: "房主", local: "本机", lobby: "练习大厅", leave: "离开房间",
  red: "红方", blue: "蓝方", free: "空位", station: "站位",
  ready: "已准备", notReady: "未准备", readyUp: "准备就绪", unready: "取消准备",
  start: "开始比赛预览", startHint: "准备本机后即可开始。", waiting: "等待房主开始",
  readyCount: "已准备", allReady: "全员已准备", simulate: "模拟房主开始", roster: "联盟站位",
  schedule: "共同时间表", total: "总时长", seconds: "秒", readOnly: "只读",
  auto: "自动", transition: "过渡", teleop: "遥控",
  permissions: "时长编辑权限", stationColumn: "驾驶站", localStation: "本机站位",
  running: "比赛预览", remaining: "阶段剩余", manual: "预览按按钮手动推进。",
  next: "下一阶段", finish: "结束预览", participants: "本轮参赛",
  finished: "本轮已结束", again: "返回大厅", againHint: "站位和时间表已保留，可重新准备下一轮。",
  range: "请输入 1–999 之间的整数。", field: "阶段时长",
  joinDigits: (n: number) => '还需 ' + n + ' 位数字',
};
const en: typeof zh = {
  page: "Multiplayer Practice", preview: "Local preview", previewHint: "Room actions run on this computer only.",
  create: "Host a room", createHint: "Assign alliance stations and start the match.", createAction: "Create practice room",
  join: "Join a room", joinHint: "Enter any six digits to preview the participant view.", code: "Room code",
  host: "Host", local: "You", lobby: "Practice lobby", leave: "Leave room",
  red: "Red", blue: "Blue", free: "Open", station: "Station",
  ready: "Ready", notReady: "Not ready", readyUp: "Ready up", unready: "Cancel ready",
  start: "Start match preview", startHint: "Ready your station to start.", waiting: "Waiting for the host",
  readyCount: "Ready", allReady: "All stations ready", simulate: "Simulate host start", roster: "Alliance stations",
  schedule: "Shared schedule", total: "Total", seconds: "s", readOnly: "Read only",
  auto: "Auto", transition: "Transition", teleop: "Teleop",
  permissions: "Timing permissions", stationColumn: "Driver station", localStation: "Your station",
  running: "Match preview", remaining: "Phase remaining", manual: "Advance the preview manually.",
  next: "Next phase", finish: "End preview", participants: "Match lineup",
  finished: "Round complete", again: "Back to lobby", againHint: "Stations and timings are saved for the next ready check.",
  range: "Enter a whole number from 1 to 999.", field: "Phase duration",
  joinDigits: (n: number) => n + (n === 1 ? ' more digit' : ' more digits'),
};

export const roomLanguage = typeof navigator !== "undefined" && /^zh\b/i.test(navigator.language) ? "zh" : "en";
export const t = roomLanguage === "zh" ? zh : en;
