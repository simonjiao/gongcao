# 项目专属配置与插件目录（`projects/<owner>__<repo>/`）

每个受管 GitHub 仓库在 `projects/` 下拥有独立子目录（命名与 `REPO_SLUG` 一致，例如 `simonjiao__airdb/`、`simonjiao__image_roi_edit/`），由本仓库 Git 追踪，支持**声明式工作流配置**、**可插拔宿主机钩子**与**分阶段 Prompt 规则**。

可使用脚手架快速接入新项目：

```bash
./init-project.sh <owner/repo> --preset standard --stack python
./init-project.sh <owner/repo> --preset human-eval --stack python
```

## 目录与文件约定（全部可选，按需放置）

| 路径 | 生效阶段 | 说明 |
| --- | --- | --- |
| `workflow.env` | 全链路 | 声明 `WORKFLOW_PRESET` / `WORKFLOW_STAGES`、`TASK_BACKEND`（默认 `hybrid` 混跑，可选 `local` / `github`）、`DEV_GATE_MODE`、`DEV_CONCURRENCY`、`DIFF_*_GLOBS`、`E2E_INLINE_IMAGE_PREVIEWS`、`REQUIRE_OWNER_MERGE_APPROVAL` 等配置 |
| `hooks/worktree-setup.sh` | Dev / Review / E2E | worktree 准备完成后的环境挂载（如软链共享 `.venv` / `node_modules` / 字体目录） |
| `hooks/dev-gate.sh` | Dev (`DEV_GATE_MODE=hook`) | 宿主机确定性交接门禁（运行单测/构建，输出 `GATE_REPORT_FILE` 与 `GATE_SUMMARY_FILE` 供 Review 复核） |
| `hooks/dev-gate-cleanup.sh` | Cleanup | 合并清理 worktree 前的 Dev 门禁资源回收钩子 |
| `hooks/e2e-preflight.sh` | E2E | 零 Token 宿主机轻量预检（`0`=通过，`10`=退 Dev，`11`=退 Review，其他=`blocked`） |
| `hooks/e2e-prepare.sh` | E2E | 独立计时的宿主机预构建/同 SHA 制品准备钩子 |
| `hooks/e2e-cleanup.sh` | E2E | 幂等清理临时服务/容器/目录 |
| `hooks/release-build.sh` | Release | 自定义发布候选构建钩子（不配置时沿用仓库内置发布入口）；须输出 `$OUTPUT_DIR/candidate.json`（含匹配的 `candidate_sha` 与非空 `artifacts` 实际文件列表）及 `$REPORT_FILE`（含匹配的 `candidate_sha` 与非空 `decision`） |
| `hooks/release-acceptance.sh` | Release | 自定义发布验收执行器 |
| `e2e-env.md` | E2E | 项目私有 E2E 环境说明（兼容旧路径 `~/.gongcao/e2e/<slug>.md`） |
| `review-plan.md` | Review | 项目专属评审测试计划补充规则（兼容旧路径 `~/.gongcao/e2e/<slug>.review-plan.md`） |
| `common.md` | 全部阶段（精简！） | 项目核心能力边界、安全与兼容不变量、命名准则 |
| `dev.md` | `issue-loop.sh` | 技术栈实现约束、本地验证与返工约定 |
| `review.md` | `review-loop.sh` | 项目专属评审红线、测试层级与 `e2e_checks` 要求 |
| `e2e.md` | `e2e-loop.sh` | 真实端到端验收纪律、对比图/产物命名与资源清理约束 |
| `final-gate.md` | `final-gate-loop.sh` | 合入核对清单、人工看图裁决或发版保护门禁 |

## 内置 `WORKFLOW_PRESET` 预设

| Preset | 启用阶段 (`WORKFLOW_STAGES`) | 典型适用场景 |
| --- | --- | --- |
| `full-delivery` | `dev,review,e2e,final-gate,release,monitor` | 含完整封版/发版候选构建流水的交付仓库（如 `airdb`） |
| `standard` | `dev,review,e2e,final-gate,monitor` | 标准研发流水线（无独立 release 窗口） |
| `human-eval` | `dev,review,e2e,final-gate,monitor` | 强视觉/主观质量评估项目（如 `image_roi_edit`）：自动开启 `E2E_INLINE_IMAGE_PREVIEWS=1`（PR 评论内嵌对比图 + 生成 `visual-review.html`）与 `REQUIRE_OWNER_MERGE_APPROVAL=1`（Final Gate 暂停于 `agy:ready-to-merge`，自动轮询 Owner 评论 `/approve-merge <sha>` 放行或 `/request-changes <sha> <原因>` 退回 Dev） |
| `fast-track` | `dev,review,final-gate,monitor` | 轻量库/工具/文档仓库（跳过独立 E2E 窗口，Review 通过直达 Final Gate） |
| `pr-gate` | `review,e2e,final-gate,monitor` | 仅对人工提交的 PR 运行评审、E2E 与终审门禁（不启动 Dev worker） |
| `custom` | 由 `WORKFLOW_STAGES` 显式指定 | 任意阶段组合 |

## 配置优先级与本机私有覆写（不入 Git）

配置加载优先级（高 -> 低）：

1. 命令行 / 调用方显式传入的环境变量
2. 本机私有覆写：`${PROJECT_RULES_DIR:-~/.gongcao/projects}/<repo_slug>/workflow.env` 及同目录 `hooks/`、`*.md`
3. 本仓库追踪配置：`projects/<repo_slug>/workflow.env` 及 `hooks/`、`*.md`
4. `WORKFLOW_PRESET` 预设默认值
5. 脚本内置默认值

- 兼容既有本机钩子路径 `~/.gongcao/e2e/<repo_slug>.{md,preflight.sh,prepare.sh,cleanup.sh,review-plan.md,release-acceptance.sh}`。
- **严禁**将密码、Token、API Key、私钥或内部私有主机凭据提交到本目录。
