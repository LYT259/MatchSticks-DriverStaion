# ADR-0016：AUTO_SIM 回环控制面与探针会话代次

- 状态：已接受（Accepted）
- 日期：2026-12-05
- 关系：补充 [ADR-0014](0014-global-stop-shortcuts.md) 的模拟会话例外和 [ADR-0015](0015-effective-control-safety-contract.md) 的正常退出验证，不放宽其安全门禁
- 编号核查：新建前检查全分支 `docs/decisions/`，最大号为 `0015`；本条取 `0016`

## 背景

AUTO_SIM 的 UDP 使能例外已经要求配置目标与已连接对端均为回环，但 MRC 的 NT4 服务仍绑定 `0.0.0.0`。同一台 Mac 的非回环地址因而可以接受连接并订阅带 Enable 位的 `ControlData`。

退出探针还有两段延迟操作。旧回调只检查了部分当前状态，没有标识它属于哪次连接。目标切换、断线重连，甚至切走后再连回同一地址，都可能让旧回调作用于新会话。使能失败也不能继续安排退出。

## 决策

1. `NT4Server.start(loopbackOnly:)` 默认保留普通 MRC 的通配 IPv4 监听。AUTO_SIM 下由 `DSModel` 选择 `SocketCompat.loopbackAddress`，启动时选择 MRC 与运行中切换到 MRC 共用这一入口。
2. `listeningEndpoint` 通过 `getsockname` 返回实际监听地址与端口。回环绑定失败、socket 创建失败或地址回读失败时清除运行状态并记录错误；不回退到通配地址。
3. `DSModel` 为 E2E 探针维护单调递增的会话代次。`manualIP` 与 `commState` 的每次写入都使既有回调失效，包括离开后再回到相同地址。
4. 安排探针、退出探针实际使能和实际退出都使用 `autoSimLoopbackDestination`：AUTO_SIM、配置目标回环、已连接对端回环缺一不可。普通使能/失能探针回调还校验捕获的代次。
5. 退出探针只有在实际使能成功后才安排第二段回调。退出前再次校验代次、完整回环资格、使能状态与急停锁存。
6. 测试可注入延迟调度与退出动作，避免真的终止测试进程。这些入口不改变生产默认调度或退出路径。

## 验证

- `NT4LoopbackTests` 使用真实 IPv4 socket：回环客户端能订阅预期值；本机非回环地址不能连接 AUTO_SIM 服务；占用回环端口时服务明确失败且不回退；普通 MRC 保留通配监听和本机 LAN 地址连接。
- `E2EProbeIsolationTests` 覆盖启动与运行时 MRC 配置、真实 `ControlData` 的正反订阅、正向正常退出、两段等待期间换目标、单端非回环、同地址切换与断线重连、使能拒绝和普通手动会话。
- 测试中的退出动作只是计数，不退出测试进程。全部网络流量只走本机回环或本机测试接口，不连接真实机器人。
- `scripts/test-e2e.sh` 保留有效本机模拟会话的使能后正常退出与末尾失能帧检查。真实 Input Monitoring、实体后台按键和隔离电机输出仍按 `docs/bench-checklist.md` 由 Tony 验收。
