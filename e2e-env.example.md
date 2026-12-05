# 项目私有 E2E 环境配置模板
# 复制为 ~/.gongcao/e2e/<owner>__<repo>.md（例如 ~/.gongcao/e2e/simonjiao__airdb.md）
# 该文件只保存在本机 ~/.gongcao/e2e/，不会提交到 GitHub；codex-e2e-loop.sh 会自动读取并注入 Prompt。

## 目标验收环境
- Docker / 远端验收主机：`<填写连接方式，例如本机直连 docker / docker context use zapto / ssh zapto>`
- 首选验收入口：`<例如优先按仓库 qa/README.md 使用 ./qa/env.sh，或按 qa/dind/README.md 使用 qa/dind/run.py>`
- 已有基线 `QA_ROOT`：`<例如 /home/simon/.local/state/workspace-qa（已含 base 基线时优先复用）>`
- 场景启动参数：`<例如验收某场景时，在目标 QA 主机为本场景设置 QA_BROWSER_BACKEND 及对应路径，再执行预检、运行和回收命令>`。Review 在 `e2e_plan` 指定该场景的入口和参数。只在目标 QA 环境可完成的预检一并列入必验项，由独立 E2E 在目标主机执行并留证。

## Windows 原生浏览器驱动配置（如仓库需要 Edge Guest 验收）
- `QA_WINDOWS_NODE`：`<例如 C:\Program Files\nodejs\node.exe>`
- `QA_PLAYWRIGHT`：`<例如 C:\Users\simon\AppData\Local\.../@playwright/test>`
- `QA_BROWSER_PARENT`：`<例如 C:\Users\simon\AppData\Local\Temp\qa-browser>`
- WSL 发行版名称（`distribution`）：`<例如 Ubuntu>`

## 清理要求与宿主机钩子（推荐配置）
- 验收结束后必须按仓库规范 `stop`/`destroy` 本次拉起的临时测试实例与浏览器进程（严禁执行全局 `docker prune`）。
- 原始截图、服务端日志和报告汇总按场景与尝试序号写入外层指定的 `${artifacts_dir}/runs/<scenario_id>/attempt-<N>/`（严禁复跑覆盖 `attempt-1` 首跑产物；注意脱敏，勿保存 `secrets.json` 或明文口令）；从远端拉回多文件证据时使用单次打包或批量传输（如 `tar` 管道或单次 `scp -r`），禁止逐文件循环 `scp`。
- 可通过环境变量或 `~/.gongcao/e2e/<owner>__<repo>.preflight.sh` / `~/.gongcao/e2e/<owner>__<repo>.cleanup.sh` 接入宿主机自动钩子：
  - `E2E_PREFLIGHT_CMD`（宿主机轻量预检，拉起 Codex 前执行）：
    - 接收环境变量：`PR_NUM`、`ISSUE_NUM`、`HEAD_SHA`、`E2E_INSTANCE_ID`、`E2E_WT`、`E2E_PLAN_FILE`、`PREFLIGHT_OUT`、`ARTIFACTS_DIR`。
    - 退出码契约：`0`=预检通过；`10`=仓库 QA 入口/脚本缺口（零 Token 直接 `return_to_dev`）；`11`=候选版本能力不支持（零 Token 直接 `return_to_review`）；其他非零=外部环境不可达（零 Token 直接 `blocked`）。
  - `E2E_CLEANUP_CMD`（宿主机幂等资源清理，验收正常结束、超时崩溃、启动前补偿、重启恢复与 `start-gongcao.sh stop` 时触发）：
    - 接收环境变量：`PR_NUM`、`ISSUE_NUM`、`HEAD_SHA`、`E2E_INSTANCE_ID`、`E2E_WT`、`E2E_LEASE_FILE`、`CLEANUP_REASON`（`normal|crash|pre-run-recovery|startup-recovery|shutdown`）。
    - `E2E_INSTANCE_ID` 是主实例 ID。项目钩子按项目的归属记录回收本轮主实例和所有派生实例，核对资源终态后返回 `0`。
    - **防旧提交残留死锁契约**：`normal` 清理继续严格执行空闲/活动操作检查，不掩盖当轮清理缺口；在 `crash`、`pre-run-recovery` 或 `startup-recovery` 阶段，若旧实例仅因活动操作/未收口探针记录被拦，且已满足任一作废/留证条件（旧实例提交已被新 `HEAD_SHA` 取代、旧提交证据已归档，或旧租约来自 `crash`），应先将残留活动明细写入清理日志留痕，再自动回收该作废实例并严格校验归属一致与资源归零（避免旧提交 bug 永久卡死新提交或自动重试）。
    - 返回非零时租约记为 `cleanup_failed`，阻止同一 PR 叠加启动。场景已通过但资源清理失败时，整轮记为 `blocked`，原场景证据继续归档。

## 快速 Blocked 条件（满足任一条即直接返回 verdict=blocked，不要长时间重试）
- 目标 Docker daemon / 远端 SSH 主机不可达
- 缺少必需的基线镜像、Windows Node 或 Playwright 依赖
- 验收依赖的外部数据库/服务未启动且当前权限不允许自动拉起

### 纯验收 Issue

Dev 在干净基线上将已有入口、前置条件、操作与预期结果交给 E2E，Issue 进入 `agy:ready-for-e2e`。三类预算均为零时，正文另起一行写 `<!-- acceptance-only -->`。有实现改动的任务仍走开发 PR。

Issue 验收要求启用 `PUBLISH_EVIDENCE=1`。钩子读取 `ISSUE_NUM`、`HEAD_SHA` 和 `E2E_INSTANCE_ID=gongcao-issue-<编号>`，此时 `PR_NUM` 为空。worker 按固定提交执行，证据归档在 `issue-<编号>/`。实测通过并完成清理和归档后，宿主机关闭 Issue；写回失败会续传已保存结果。

前置条件未满足时，E2E 记录阻塞。确认行为缺陷或维护入口缺口时，同一 Issue 退回 Dev。Dev 先提交生产代码、内部测试和长期 QA 的修复预算，再按该预算修复；修复 PR 通过 Lite 和独立评审后，在新提交上复验原场景。
