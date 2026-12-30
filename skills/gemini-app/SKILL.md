---
name: gemini-app
description: 把独立的代码编写、重构、调研或排查任务派给本机 Gemini 桌面版（Task 模式）在后台执行，拿回结果或在同一对话里追问。
---

# 用本机 Gemini App 当子代理

当需要把一件独立的活（如实现功能、写测试、代码审查、仓内调研）分派给本机 `/Applications/Gemini.app` 的 Task 模式处理时，使用 `gemini-app-run`（或已配置的 `gemini-app` MCP 工具）。

## 适用与限制
- **适用**：目标目录已关联到 Gemini App（或其父目录已预连，如 `~/work`），任务可独立在项目目录内读写文件并跑本地命令。
- **不适用**：
  - 目标目录不在任何已连接父目录内（先跑 `gemini-app-run resolve-mount --dir <目录>` 确认，或让用户在 Gemini App「设置 → 已连接的文件夹」添加父目录）。
  - 任务需要联网（`curl`、装包、`git push`）或本机钥匙串/登录态命令（`gh`、`ssh` 等），且尚未按 `MAIN-USE.md` 配置好 `desktop-commander` MCP。

## 怎么写任务书（brief.md）
把完整要求写进一个临时 `.md` 文件（例如 `/tmp/gemini-brief.md`），包含：
1. **目标与背景**：要改什么、解决什么问题。
2. **明确范围与约束**：允许改哪些文件/目录、禁止做什么。
3. **验收标准**：要求它跑哪些测试或检查，并把实测结果写进交付。
4. **交接约定**（`gemini-app-run` 开场词会自动补充，任务书里也可重申）：把结果写进任务目录的 `result.md`，全部完成后最后一行写 `DONE`。

## 怎么派活、读结果与追问
1. **派一件新活并等待结果**（默认超时 15 分钟，退出码 0 时 stdout 最后一行就是 `result.md` 绝对路径；可用 `--model` 指定模型、用 `--slot-key` 绑定会话专属隔离槽）：
   ```bash
   gemini-app-run --dir /path/to/project --brief /tmp/gemini-brief.md --timeout 20 [--model Neon] [--slot-key <session>:plan]
   ```
   拿到输出的 `result.md` 路径后直接读取内容验收。若使用 `gemini-app` MCP，直接调 `dispatch(dir, brief_text, timeout_min, model, slot_key, allow_folder_menu, background, wait_seconds)`；长任务若返回 `status: "running"` 与 `task_id`，**切勿重派**，稍后调用 `status(task_id=...)` 回收结果即可。

   - **会话专属槽与三级分槽命名**：
     - 同会话两阶段隔离：`<session>:plan` / `<session>:diff`（如 `89755f5d:plan`、`89755f5d:diff`），使方案评审与 diff 终审物理落入不同 `conv_id`；
     - 多任务 / 波次 / Swarm 并行：三级命名 `<session>:<lane>:<task_or_wave>`（如 `89755f5d:diff:wave2-a`、`89755f5d:diff:wave2-b`），避免同键并发撞忙（`slot_busy_timeout`）；
     - 同一 `slot_key` 跨不同挂载目录派发会立即退码 `2`（请先 `release_slot` 或换键）；单槽默认上限 `12` 轮（完成后自动摘池换新槽，未写 `DONE` 留 30 分钟 `+2` 轮 `followup` 抢救窗）；
     - 阶段收尾请主动释放或摘池：MCP 调 `release_slot(slot_key="<key>", action="retire")`（或 `action="release"` 归还共享池），CLI 跑 `gemini-app-run pool-release --slot-key=<key> --action=retire --json`。
     - **物理分桶与按需扩槽**：共享空闲默认保留 3 槽（`GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT`），专属空闲独立保留 16 槽（`GEMINI_APP_RUN_MAX_DEDICATED_IDLE_PER_MOUNT`）互不挤压；高并发需更多共享槽时先运行 `GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT=<N> gemini-app-run prepare-pool --dir <挂载根> --count <N>` 按需扩槽。

2. **在同一对话里继续追问**（补改、接着修测试、要求补充说明）：
   从 `gemini-app-run status --all` 或状态文件里拿到该任务的 `conv_id`，把追问写进新文件再调：
   ```bash
   gemini-app-run --dir /path/to/project --conv-id <conv_id> --brief /tmp/followup.md
   ```
   或直接调 MCP 的 `followup(conv_id, dir, text, model, background, wait_seconds)`。

3. **查运行状态与按 ID 回收结果**：
   ```bash
   gemini-app-run status --all
   ```
   MCP 下可调 `status(task_id="<task_id>")` 直接拿到结构化状态与最新 `result.md`。

## 常见退出码处理
- `0`：成功完成，读 stdout 返回的 `result.md`。
- `10`：缺少 macOS 辅助功能权限，提示用户到「系统设置 → 隐私与安全性 → 辅助功能」勾选终端和 `gemini-ax-helper`。
- `13`：目录未关联到 Gemini App、暂无可用共享空闲槽，或专属槽忙等待超时（`reason=slot_busy_timeout`）；先按日志诊断跑 `gemini-app-run prepare-pool --dir <已连父目录> --count 2`、`release_slot` 释放闲置槽，或为并发任务使用三级 `slot_key`（`<session>:<lane>:<task>`）。
- `18`：目标 `conv_id` 已退休摘池、超轮数上限、仍在运行中或不可用，无法 `followup` / `release_slot`，请改用新派或等待完成。
- `16` / `17` / `124`：对话未写完 `DONE` / 等人工确认超时 / 总超时，可先读已生成的 `result.md` 看做到哪，再用 `--conv-id` 追问续跑。
