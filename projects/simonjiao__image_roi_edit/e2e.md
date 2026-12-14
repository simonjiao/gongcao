- **必须产出可人工看图的并排对比图**：执行真实 CLI（`scripts/roi_image_edit_cli.py`）或 Web/Pipe 入口跑完 `e2e_checks` 要求的场景后，必须将以下图像保存到 `$ARTIFACTS_DIR`：
  1. 清晰的并排对比图（横向拼接 `原图 | ROI 标注(可选) | 成图`，顶部标明标签与 case 名），文件名包含 `compare`（如 `compare-case1.png`、`compare-case2.png`），系统会自动将其优先内嵌到 PR 评论中并生成 `visual-review.html`；
  2. 对应的最终成图（`final-*.png`）及关键运行指标 JSON（如 `metrics.json`、`run.log`）。
- **如实暴露视觉瑕疵，不替人工拍板**：即使脚本退出码为 0、单测全绿或本地启发式分数通过，也必须在报告的 `summary` / `remaining_risks` 中客观说明本次测试的样例来源、是否启用了真实 VLM、以及客观观察到的细节风险（如边缘伪影、色差、文字截断/偏移），把最终视觉合格判断明确留给 Owner 看图裁决。
- **无真实样例或外部依赖缺失时如实上报**：若目标场景明确要求外部 VLM API 或未提供的私有样例图且宿主机未配置，不得伪造输出糊弄通过，按实情给出 `blocked` 或在报告中明确标注离线降级边界。
