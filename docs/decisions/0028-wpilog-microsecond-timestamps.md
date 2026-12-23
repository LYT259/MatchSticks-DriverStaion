# ADR-0028：WPILog 时间戳遵守微秒标准

- 状态：已接受
- 日期：2026-12-23
- 关联：#359

## 背景

WPILib DataLog 1.0 的记录头使用整数微秒。原实现把 Unix 毫秒原样写入该字段，第三方读取器因此把 1 秒间隔解释为约 1 毫秒。

独立复现使用 RobotPy `DataLogReader 2025.3.2.3`。真实等待 `1.050922250` 秒的两条记录，读出的时间差为 `1051 µs`。问题不是显示格式，而是文件中的时间单位错误。

## 决定

### 新文件

- `WPILogWriter` 无参默认时钟直接产生 Unix 微秒，记录头保存整数微秒。格式版本仍为 1.0。
- 现有 `timestampProvider` 和 `WPILogFormat.recordHeader(timestampMs:)` 继续接收毫秒，由格式边界换算为微秒。
- 新增 `timestampUsProvider`、`recordHeader(timestampUs:)` 和 `WPILogRecord.timestampUs`，用于精确保留微秒。`WPILogRecord.timestampMs` 继续表示物理毫秒；标准文件的该字段由微秒整除 1000，亚毫秒部分只由 `timestampUs` 承载。
- 毫秒换算使用饱和乘法，避免极端输入触发整数溢出。记录头对负时间戳沿用原有的归零行为。

### 旧文件与迁移

DataLog 1.0 没有本项目旧时间单位的标记。时间戳数值大小、文件日期和条目名称都不能可靠地区分两种单位，因此不做自动猜测，也不在打开或导出时改写文件。

- `WPILogFile` 默认按标准微秒读取，适用于新文件和其他厂商的标准文件。
- 已确认由旧版本项目写入的文件，必须显式传入 `.legacyMilliseconds`。该模式保留 `timestampMs` 原值，并在 `timestampUs` 中给出对应的微秒时间。
- `WPILogFile.migratingLegacyMillisecondsToMicroseconds(data:)` 返回一份标准微秒数据，保留记录顺序、载荷、条目和扩展头。调用方把结果写到新文件，原文件不覆盖。
- 迁移只允许明确指定的旧版毫秒输入。负值或乘 1000 超出 `Int64` 的记录会拒绝迁移，避免饱和转换造成数据损坏。
- 旧文件若直接交给标准第三方工具，仍会显示旧的错误时间轴；先显式迁移，再交给第三方工具。已经按标准微秒解释的数据不得再次按旧文件迁移。

### 日志导出

`logs export` 按标准格式解释原始时间戳。`timestampUnit` 固定报告 `microseconds`，新增 `firstTimestampUs` / `lastTimestampUs` 保存原始微秒；现有 `firstTimestampMs` / `lastTimestampMs` 保留字段名并报告换算后的物理毫秒。

本次只改变 WPILog 时间戳及其摘要，不改变 CAN 利用率、其他遥测字段、NT4 或其他日志格式。

## 验证

- 微秒和毫秒公开入口的金样本、精度、零值、负值、VarInt 边界及 `Int64` 边界。
- 默认微秒读取、显式旧版毫秒读取、迁移前后往返及溢出拒绝。
- RobotPy 独立读取修复前后的真实 1 秒间隔样本。
- `DSCoreTests`、AI 日志导出回归和三平台完整验证。

本机独立复测中，修复后样本的单调时钟间隔为 `1.051072166 s`，RobotPy 读取为 `1.050957 s`。修复前旧样本经显式迁移后由同一读取器得到 `1.051000 s`，与原单调时钟间隔 `1.050922250 s` 的旧时钟量化精度一致。迁移前的 93 字节原文件未修改，迁移结果为 96 字节。

本机 `swift build` 通过；带机器级锁的 `scripts/test-core.sh` 完整运行 `DSCoreTests`，结果 `16629 checks, 0 failures`。日志导出专项 `562/0`、无宿主 CLI 专项 `331/0`、文档检查 `472/0`。真实 CLI 对新文件与迁移文件的 `logs export` JSON 字段断言均通过。

## 参考

- [WPILib：Structure of Data Logs](https://docs.wpilib.org/en/stable/docs/software/telemetry/datalog.html#structure-of-data-logs)
- [RobotPy：DataLogRecord.getTimestamp](https://robotpy.readthedocs.io/projects/wpiutil/en/stable/wpiutil.log/DataLogRecord.html)
