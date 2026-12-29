# ADR-0019：纯文档改动合入 beta 免三平台全量验证

- 状态：已采纳（2026-12-06）。日常 beta 验证时机已由 [ADR-0033](0033-validation-coordination.md) 局部取代。
- 取代 / 补充：局部取代 [ADR-0003](0003-three-platform-validation.md) 第 2 节中「纯文档改动合入 `beta` 不设豁免」条款；其余三平台验证、失败判定与发版门禁不变
- 关联：[development.md](../development.md)、[release-kit.md](../release-kit.md)
- 编号核查：新建前检查全部分支与并行工作树 `docs/decisions/`，`0017` 已合入 `beta`，`0018` 已被并行工作树占用，本条取 `0019`；若合并撞号按先合入者保留。

## 背景

[ADR-0003](0003-three-platform-validation.md) 原先要求所有合入 `beta` 的改动无一例外都要跑完整三平台全量验证（Mac 全部脚本 + Linux `DSCoreTests` + Windows Actions）。对于只改文档或 `.gitignore` 规则的提交，这一要求会额外消耗本机测试端口、实体 Linux 队列和 Windows Actions 配额，但并不覆盖任何新的运行期风险。

2026-12-06 用户明确指示调整规则：像文档或忽略规则这类纯文档修改，合入 `beta` 时不需要跑三平台全量验证。

## 决策

1. **合入 `beta` 的纯文档改动豁免**：当本次改动范围**仅限**文档（`*.md`）、`.gitignore` 或 `scripts/test-docs.sh`（不涉及任何源码、资源、`Package.swift`、构建/打包/安装脚本、非文档测试脚本或 CI 工作流）时，合入 `beta` 后**不需要跑三平台全量验证**，只需在本机静音运行 `bash scripts/test-docs.sh` 且全部断言通过。
2. **非纯文档改动不变**：凡涉及代码、非文档测试、构建/打包脚本或 CI 工作流的改动，合入 `beta` 后仍必须执行完整三平台全量验证（`scripts/validate-all.sh`）。
3. **`stable` 合并与发版门禁不放宽**：`beta` → `stable` 合并与任何发版前，无论此前 `beta` 合入了多少纯文档提交，仍必须在待合并的 `beta` 树上重新跑完整三平台全量验证，三端实际全过才可合并或发版。纯文档改动不触发 beta Pre-release。

## 影响

- `docs/development.md`、`docs/release-kit.md` 与本地协作规则同步更新合并触发口径，并保留 `scripts/test-docs.sh` 门禁。
- `scripts/test-docs.sh` 更新一致性断言，检查开发文档、发版操作单与 `ADR-0019` 的口径对齐，以及 `ADR-0003` 头部对 `ADR-0019` 的修订索引。
