# ADR-0009：Release 标题 / 正文格式与文档语言集合

- 状态：已采纳（2026-11-29）
- 取代 / 补充：[ADR-0003](0003-three-platform-validation.md) 第 7 节中「标题只写版本号（= tag）」的标题格式；其余 Pre-release 门禁与 Latest 边界不变
- 关联：[release-kit](../release-kit.md)「二」「五」「六」、[development.md](../development.md)

## 背景

- 2026-11-29 用户核对 GitHub Releases 后提出：标题里不要再带任何「介绍改了什么」的小标题；Release 正文的语言集合要与姊妹项目 PathBlender 一致；Assets 之上要有「什么系统下载哪个安装包」的对照表。
- PathBlender 的现状（2026-11-29 只读回读）：标题 = `PathBlender <tag>`（产品名 + 版本号，无改动描述）；正文英文在前，其后每种文档语言一个 `<details>` 折叠块；文档语言集合为 8 种——English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית；README 为 `README.md` + 7 个 `README.<lang>.md`，顶部一行语言切换。
- 本项目此前口径：标题只写 tag；README 仅中文；应用界面语言为简体中文 + English（`AppLanguage` 只有 `.chinese` / `.english`）。
- 同日用户还要求：README 面向 FIRST 用户介绍项目与功能，不放开发者内容；可行性研究报告属内部文档，不得留在公开仓库。

## 决策

1. **Release 标题 = 产品名 + 版本号（= tag）**，如 `MatchSticks Driver Station v0.1.0-beta.20261129.1`；不得在标题写改动内容、功能名、Phase、摘要或破折号——改动内容只放 Release 正文。2026-11-24 的「标题只写版本号（= tag）」口径由本条取代；历史 Release 标题已于 2026-11-29 按用户点名统一为本格式，今后批量改历史仍须另行点名。
2. **Release 正文结构**（用户向，参照 PathBlender）：英文在前——`What's new` / `Platforms & download`（平台 → 安装包对照表；本项目只有 macOS DMG，Windows / Linux 明确写「不提供，仅验证」）/ `Known issues & limitations` / `How to update`；其后每种其他文档语言一个 `<details><summary>…</summary>` 折叠块，内容与英文一致。
3. **文档语言集合 = PathBlender 的 8 种**（README 与 Release 正文）：English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית。README 为 `README.md` + `README.zh-CN.md` / `README.zh-Hant.md` / `README.es.md` / `README.fr.md` / `README.tr.md` / `README.pt-BR.md` / `README.he.md`，顶部语言切换行互链。
4. **应用界面语言不变**：仅简体中文与 English。
5. **README 面向用户**：介绍项目是什么、能做什么、怎么下载安装与更新、已知限制、隐私、反馈；分支模型、三平台验证门禁、构建与发版规则移入 `docs/development.md`（中文开发者文档），README 只留一行入口。ADR、release-kit、bench-checklist 等开发者文档保持中文，不要求 8 语翻译。
6. **beta → stable 之后复查对外物料**：合并 `stable` 并发布新的 Latest Release 后，重新检查 GitHub About（简介、homepage、topics）、8 份 README 与 Release 正文模板是否与现状一致（平台范围、语言、更新通道、下载对照表）。
7. **内部文档不入库**：《可行性研究报告》停止跟踪并加入 `.gitignore`；公开文档不得出现个人路径、SSH 主机别名、个人邮箱（`scripts/test-docs.sh` 已有断言）。

## 影响

- `docs/release-kit.md`「二」步骤 5、「五、5.1」步骤 2、「五、5.2」步骤 3、「六」与发版 checklist 按本决策改写，并新增正文模板。
- `scripts/test-docs.sh` 的 README 断言改为：8 份 README 存在、互链完整、面向用户（不得出现 `DEVELOPER_DIR=` 等开发者标记）、公开隐私模式为零；原开发断言改指向 `docs/development.md`。
- 历史Release 的 "Source code" 归档仍含 2026-11-29 之前树中的研究报告；彻底清除需删除 tag 或重写历史，属破坏性操作，须用户另行点名。
