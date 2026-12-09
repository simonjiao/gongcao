# 项目专属规则目录（`projects/<owner>__<repo>/`）

每个受管 GitHub 仓库在 `projects/` 下拥有独立子目录（命名与 `REPO_SLUG` 一致，例如 `simonjiao__airdb/`），由本仓库 Git 追踪并按流水线阶段精准注入到对应 worker 的 prompt 中，避免把工作流纪律、评审/验收红线和过程规范堆在目标产品仓库中。

## 文件约定（全部可选，按需放置）

| 文件 | 注入阶段 | 建议放置的内容 |
| --- | --- | --- |
| `common.md` | 全部阶段（精简！） | 项目核心能力边界、安全与兼容不变量、命名准则 |
| `dev.md` | `issue-loop.sh` / `lib/issue-loop.sh` | 技术栈实现约束、定位器契约、本地验证与轻量 QA 入口约定 |
| `review.md` | `review-loop.sh` | 项目专属评审红线、测试层级与 Test Finalization 要求 |
| `e2e.md` | `e2e-loop.sh` | 真实引擎/浏览器交互纪律、入口脚本复用与资源清理约束 |
| `final-gate.md` | `final-gate-loop.sh` | 发布手册、CHANGELOG 风格、单包交付与发版保护门禁 |

## 本机私有覆写（不入 Git）

- 若需存放本机/测试机私有地址、凭据路径或临时覆写规则，请放在 `${GONGCAO_HOME}/projects/<repo_slug>/`（或继续使用既有 `~/.gongcao/e2e/<repo_slug>.md` / `*.sh` 钩子）；宿主机脚本会在加载完本目录规则后再叠加本机私有覆写。
- **严禁**将密码、Token、私钥或内部私有主机凭据提交到本目录。
