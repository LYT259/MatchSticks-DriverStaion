#!/bin/bash
# scripts/test-docs.sh — 对外文档、隐私与本地协作规则的一致性断言（不启动 App、不访问网络）
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - <<'PY'
from pathlib import Path
import re
import subprocess
import sys

failures = []
checks = 0


def require(condition, message):
    global checks
    checks += 1
    if not condition:
        failures.append(message)


def contains(path, text):
    require(text in Path(path).read_text(encoding="utf-8"), f"{path}: 缺少 {text!r}")


def absent(path, text):
    require(text not in Path(path).read_text(encoding="utf-8"), f"{path}: 不应包含 {text!r}")


def without_fences(text):
    lines = []
    fenced = False
    for line in text.splitlines():
        if line.startswith("```"):
            fenced = not fenced
            continue
        if not fenced:
            lines.append(line)
    return "\n".join(lines)


def heading_slugs(text):
    slugs = set()
    for line in text.splitlines():
        match = re.match(r"^#{1,6}\s+(.+?)\s*$", line)
        if match:
            heading = re.sub(r"[^\w\s-]", "", match.group(1).lower(), flags=re.UNICODE)
            slugs.add(re.sub(r"\s+", "-", heading))
    return slugs


readmes = ["README.md", "README.zh-CN.md", "README.zh-Hant.md", "README.es.md",
           "README.fr.md", "README.tr.md", "README.pt-BR.md", "README.he.md"]
readme = "README.md"
development = "docs/development.md"
release_kit = "docs/release-kit.md"
adr = "docs/decisions/0003-three-platform-validation.md"
adr19 = "docs/decisions/0019-docs-only-validation-exemption.md"
rule_docs = [development, release_kit, adr]
public_docs = readmes + rule_docs + [adr19]

for doc in public_docs:
    text = Path(doc).read_text(encoding="utf-8")
    prose = without_fences(text)
    for match in re.finditer(r"\[[^\]]+\]\(([^)\s]+)(?:\s+[^)]*)?\)", prose):
        target = match.group(1)
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        file_part, _, fragment = target.partition("#")
        if file_part:
            resolved = (Path(doc).parent / file_part).resolve()
            require(resolved.exists(), f"{doc}: 本地链接不存在：{target}")
        if fragment:
            anchor_doc = Path(doc) if not file_part else Path(doc).parent / file_part
            if anchor_doc.exists():
                require(fragment in heading_slugs(anchor_doc.read_text(encoding="utf-8")),
                        f"{doc}: 链接锚点不存在：{target}")

contains(development, "发布线当前 v0.2.0-alpha.1")
absent(development, "发布线当前 v0.1.0-alpha.7")
contains(development, "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer")
absent(development, "Xcode-beta.app")

# 8 份 README：语言集合与 PathBlender 一致（ADR-0009）；面向用户，不承载开发者内容。
for name in readmes:
    text = Path(name).read_text(encoding="utf-8")
    head = "\n".join(text.splitlines()[:5])
    for other in readmes:
        if other != name:  # 当前语言按 PathBlender 写法加粗显示，不链接自身
            contains(name, f"]({other})")
    absent(name, "DEVELOPER_DIR=")
    absent(name, "scripts/validate-all.sh")
    absent(name, "scripts/test-*.sh")
    contains(name, "MatchSticks-DriverStaion-<")
    contains(name, "Apache-2.0")
    contains(name, "Input Monitoring")
    contains(name, "Secure Event Input")
    require(len(text.splitlines()) <= 70, f"{name}: README 超过 70 行（{len(text.splitlines())} 行）")
contains(readme, "automated loopback simulator probes")
contains("README.zh-CN.md", "输入监控")
contains(readme, "Not available")
contains("README.zh-CN.md", "不提供 Windows / Linux 版 App")

for doc in rule_docs:
    contains(doc, "自动发现")
    contains(doc, "scripts/test-*.sh")
    contains(doc, "同一 SHA")
    contains(doc, "完整 `DSCoreTests`")
    contains(doc, "当前 Latest Release")
    contains(doc, "<sparkle:channel>beta</sparkle:channel>")
    contains(doc, "明确授权")
    contains(doc, "匿名")
    contains(doc, "镜像尚未部署")
    contains(doc, "生产自动更新可用性前提")
    contains(doc, "不得宣称现网应用内更新可用")
    contains(doc, "ADR-0004")

contains(release_kit, "不运行 Windows / Linux App")
contains(adr, "不意味着 Windows / Linux 上有可用的 App")
contains(development, "可移植性 ADR")
contains(adr, "可移植性 ADR")
contains(development, "[ADR-0004](decisions/0004-update-channels-and-connectivity.md)")
contains(release_kit, "[ADR-0004](decisions/0004-update-channels-and-connectivity.md)")
contains(adr, "[ADR-0004](0004-update-channels-and-connectivity.md)")
contains(development, "[ADR-0005](decisions/0005-portable-dscore-validation.md)")
contains(adr, "[ADR-0005](0005-portable-dscore-validation.md)")
contains(development, "[ADR-0009](decisions/0009-release-format-and-doc-languages.md)")
contains(release_kit, "[ADR-0009](decisions/0009-release-format-and-doc-languages.md)")
contains(development, "[ADR-0019](decisions/0019-docs-only-validation-exemption.md)")
contains(release_kit, "[ADR-0019](decisions/0019-docs-only-validation-exemption.md)")
contains(adr, "[ADR-0019](0019-docs-only-validation-exemption.md)")
for doc in [development, release_kit, adr19]:
    contains(doc, "纯文档")
    contains(doc, "scripts/test-docs.sh")
    contains(doc, "stable")
contains(development, "简体中文 / English")
contains(release_kit, "简体中文 / English")
# 可行性研究报告属内部文档：不得被跟踪，也不得被公开文档链接
contains(development, "内部文档，不入公开库")
# 可行性研究报告与项目红皮书不得被 git 跟踪（2026-11-29 曾因误 add 回索引而漏删；2026-12-06 补入项目红皮书）
_gitignore_lines = Path(".gitignore").read_text(encoding="utf-8").splitlines()
for _private_doc in ["可行性研究报告.md", "项目红皮书.md"]:
    _tracked = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--", _private_doc],
                              check=False, capture_output=True, text=True)
    require(not _tracked.stdout.strip(), f"{_private_doc} 仍被 git 跟踪：必须 git rm --cached 并加入 .gitignore")
    require(_private_doc in _gitignore_lines, f".gitignore 必须包含 {_private_doc}")
    _ignored = subprocess.run(["git", "check-ignore", "-q", _private_doc], check=False)
    require(_ignored.returncode == 0, f"{_private_doc} 必须被 .gitignore 忽略")
for doc in public_docs:
    absent(doc, "](可行性研究报告.md)")
    absent(doc, "](项目红皮书.md)")
for doc in rule_docs:
    absent(doc, "文件随对应功能分支合入")
    absent(doc, "本页暂不预设链接")
    absent(doc, "编号与文件路径以并行任务最终报告为准")
absent(adr, "暂不设链接")
absent(adr, "由并行任务交付")
contains(adr, "`git archive HEAD`")
contains(adr, "`mktemp -d`")
contains(adr, "读取 `headSha`")
contains(adr, "至多 dispatch 一次")
absent(adr, "`rsync` 同一 SHA")
absent(adr, "`gh workflow run")
contains(adr, "不声称三平台验证已经通过")

# GitHub Release 标题格式 / 正文边界 / Pre-release 时机与 Latest 边界（2026-11-24 用户规则）。
# 开发者文档 / 发版操作单与私有协作规则（AGENTS.md / CLAUDE.md）措辞一致，避免规则与操作单漂移。
# 2026-11-29（ADR-0009）：标题 = 产品名 + 版本号（= tag），不带改动描述。
TAG = r"v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?"
rule_files = [name for name in ["AGENTS.md", "CLAUDE.md"] if Path(name).exists()]
for doc in [development, release_kit] + rule_files:
    text = Path(doc).read_text(encoding="utf-8")
    contains(doc, "标题 = 产品名 + 版本号（= tag）")
    contains(doc, "`v0.1.0-alpha.8`")
    contains(doc, "MatchSticks Driver Station v0.1.0-alpha.8")
    for match in re.finditer(r"标题[^\n`]{0,40}`(v[^`\n]+)`", text):
        require(re.fullmatch(TAG, match.group(1)),
                f"{doc}: 标题示例不是纯版本号 / tag：{match.group(1)!r}")
    require(not re.search(r"v\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)*`?\s*[—–]", text),
            f"{doc}: 出现「版本号 — 说明」式的 Release 标题写法")
    # 正文边界
    contains(doc, "不得在标题写改动内容、功能名、Phase、摘要或破折号")
    contains(doc, "改动内容只放 Release 正文")
    absent(doc, "标题写明 beta")
    # Pre-release 时机与门禁
    contains(doc, "功能合入 `beta` 且三端全量通过后")
    contains(doc, "决定是否创建对应 beta Pre-release")
    contains(doc, "合并和全量通过均不自动触发发布")
    contains(doc, "目标 SHA 的三端全量结果")
    absent(doc, "两条都满足即按 5.1")
    absent(doc, "每个合入 `beta` 且三端全量通过的功能")
    contains(doc, "未全绿不得发布")
    # Latest 边界
    contains(doc, "不标记为 Latest")
    contains(doc, "stable Latest 仍需用户批准 stable 链")
    # 可见性
    contains(doc, "只突出 Latest")
    contains(doc, "完整列表才会展示所有带 Pre-release 标记的版本")
    # 历史 Release
    contains(doc, "历史 Release")
    contains(doc, "批量改历史须另行点名")
    # beta → stable 之后复查对外物料（ADR-0009）
    contains(doc, "About")
    # 双渠道 appcast 与 beta Pre-release 是同一次操作
    contains(doc, "同一次 beta 发布操作")
    contains(doc, "stable 默认条目原样不动")
    # 仓库可见性现状：Public、匿名 Latest appcast 为 200（取代私有期口径）
    contains(doc, "仓库现为 Public")
    contains(doc, "匿名 Latest appcast 返回 200")
    for label, pattern in [
        ("仓库为 Private 的现状描述", r"仓库(?:目前|现已|现|当前)?(?:为|是)\s*Private"),
        ("Private 期间的限制", r"Private\s*期间"),
        ("私有期匿名 404", r"私有(?:仓库)?期[^\n。；]{0,24}404"),
        ("匿名 404 的现状 / 预期", r"匿名[^\n。；]{0,24}404"),
    ]:
        require(not re.search(pattern, text),
                f"{doc}: 仍含{label}（仓库已 Public，匿名 Latest appcast 为 200）")

contains(release_kit, "勾选 **Set as a pre-release**")
contains(release_kit, "Release 正文写改动内容")
# 并发发布会话不得用旧 appcast 快照覆盖线上新增条目。
contains(release_kit, "gh release download v0.2.0-alpha.1 -p appcast.xml")
absent(release_kit, "gh release download v0.1.0-alpha.8")
contains(release_kit, "SUStandardVersionComparator")
contains(release_kit, "临上传前")
contains(release_kit, "旧条目数只增不减")
contains(release_kit, "逐项断言")
contains(release_kit, "stable 第一项")
contains(release_kit, "gh release download")
contains(release_kit, "公开 URL")
contains(release_kit, "sparkle:edSignature")
adr4 = "docs/decisions/0004-update-channels-and-connectivity.md"
contains(adr4, "2026-11-24 更正")

for doc in public_docs:
    text = Path(doc).read_text(encoding="utf-8")
    for label, pattern in [
        ("个人绝对路径", r"/Users/|/home/"),
        ("SSH 主机别名", r"dkc-home"),
        ("个人邮箱", r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}"),
    ]:
        require(not re.search(pattern, text), f"{doc}: 公开文档包含{label}")

if rule_files:
    require(len(rule_files) == 2, "AGENTS.md 与 CLAUDE.md 必须同时存在或同时缺失")
    for rule_file in rule_files:
        contains(rule_file, "自动发现")
        contains(rule_file, "scripts/test-*.sh")
        contains(rule_file, "同一 SHA")
        contains(rule_file, "完整 `DSCoreTests`")
        contains(rule_file, "匿名")
        contains(rule_file, "镜像尚未部署")
        contains(rule_file, "生产自动更新可用性前提")
        contains(rule_file, "ADR-0019")
        contains(rule_file, "纯文档")
        tracked = subprocess.run(
            ["git", "ls-files", "--", rule_file], check=False, capture_output=True, text=True
        )
        require(not tracked.stdout.strip(), f"{rule_file}: 私有协作规则不得进入提交")
        ignored = subprocess.run(
            ["git", "check-ignore", "-q", rule_file], check=False
        )
        require(ignored.returncode == 0, f"{rule_file}: 必须被 .gitignore 忽略")

    identical = subprocess.run(["cmp", "-s", "AGENTS.md", "CLAUDE.md"], check=False)
    require(identical.returncode == 0, "AGENTS.md 与 CLAUDE.md 必须字节一致")
else:
    print("提示：干净 clone 无私有 AGENTS.md / CLAUDE.md，跳过本地规则一致性断言")

if failures:
    for failure in failures:
        print(f"  ✗ {failure}", file=sys.stderr)
    print(f"文档一致性：{len(failures)} 项失败（共 {checks} 项断言）", file=sys.stderr)
    sys.exit(1)
print(f"文档一致性：{checks} 项断言通过")
PY
