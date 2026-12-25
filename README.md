# Agy Desktop

给 Antigravity 用的 macOS 原生桌面操控插件，包含菜单栏常驻端 `~/.agy-desktop/bin/AgyDesktop` 和对应的 MCP 插件。

## 组成

- **AgyDesktop**：编译后安装在 `~/.agy-desktop/bin/AgyDesktop`，负责权限承载、悬浮虚拟光标、窗口蓝框、顶部悬浮控制条、急停监听、UI 控件树读取和 `ScreenCaptureKit` 截图。
- **agy-desktop** 插件：安装在 `~/.gemini/config/plugins/agy-desktop/`，通过 `~/.agy-desktop/daemon.sock` 连接常驻端，向 Antigravity 暴露 8 个工具：`desktop_status`、`desktop_windows`、`desktop_snapshot`、`desktop_screenshot`、`desktop_click`、`desktop_type`、`desktop_mouse`、`desktop_batch`。

## 安装与构建

```bash
bash scripts/install.sh
```

`scripts/build.sh` 会先编译 release 二进制，默认用 ad-hoc 签名（`-`）安装到 `~/.agy-desktop/bin/AgyDesktop`；如你有有效且未吊销的开发者证书，可通过 `SIGN_IDENTITY="证书名" bash scripts/install.sh` 指定签名以减少重编后重复授权。

首次使用时需要点击菜单栏图标，手动开启两项权限：

- 辅助功能（`Accessibility`）：读取控件树、发送点击与按键、监听 `⌃⌥Esc` 急停热键。
- 屏幕录制（`Screen Recording`）：通过 `ScreenCaptureKit` 抓取窗口和区域截图。

## v0.3.1 改动

- 截图接口支持可选 `format: "png"`（常规 `desktop_screenshot` 仍默认 JPEG）；`desktop_autopilot` 改用 `image/png` 满足 Gemini Computer Use 模型 `function_result` 校验。
- `desktop_autopilot` 请求遇到临时 HTTP `503` 时自动等待 `600ms` 重试一次。

## v0.3.0 改动

- 新增 **`desktop_autopilot`**：在一次 MCP 调用内直连 Gemini Interactions API（`/v1/interactions`，默认 `gemini-helium`，`tools: [{ type: "computer_use", environment: "desktop" }]` + `open_app` / `yield_to_user`），通过 `previous_interaction_id` 串联多步，直接在本地驱动 `AgyDesktop` 执行 17 类桌面指令，顶部 HUD 实时显示当前 `intent`。
- 守护进程新增 `mouse_down`、`mouse_up`、`key_down`、`key_up`、`cursor_get`、`cursor_restore`、`hud_status` RPC；`autopilot` 启动前保存一次人类光标，结束时归位一次。
- 支持 Gemini `safety_decision: require_confirmation` 暂停回报与确认后续跑（`resume_interaction_id` / `approve_call_id` / `pending_call`）。
- 密钥读取顺序：`GEMINI_API_KEY` / `GOOGLE_API_KEY` 环境变量 → `~/.agy-desktop/autopilot.json`（不向工具输出或日志返回密钥）。

配置 `~/.agy-desktop/autopilot.json` 示例：

```bash
mkdir -p ~/.agy-desktop && chmod 700 ~/.agy-desktop
cat > ~/.agy-desktop/autopilot.json <<'EOF'
{
  "api_key": "YOUR_GEMINI_API_KEY",
  "model": "gemini-helium",
  "thinking_level": "low"
}
EOF
chmod 600 ~/.agy-desktop/autopilot.json
```

## v0.2.1 改动

- 窗口/区域/OCR 截图改用 `SCStreamConfiguration.sourceRect` 直裁（不再先抓整块 2x 屏幕再 CPU 裁剪），`annotate: true` 复用同一张图给 OCR，消除重复截屏；默认参数改为 `max_dimension: 960`、`quality: 0.65`。
- 启动后在后台线程用空白小图预热 `Vision` OCR（仍用支持中文的 `.accurate`），关闭长句纠错 `usesLanguageCorrection` 减少 UI 短词耗时。
- AX 遍历改用 `AXUIElementCopyMultipleAttributeValues` 批量读取，跳过纯容器节点坐标 IPC，`maxVisited` 收紧为 `1200`。
- `AXPress` 与 `hover` 改为零等待返回（光标动画异步播放）；前台点击跳过已在前台 App 的激活等待，滑行等待 `180ms` → `65ms`（batch 内 `45ms`）；中文粘贴改为带 `changeCount` 校验的异步恢复剪贴板；`scroll` 改为 2 步、`drag` 默认 `220ms`。
- `mcp-server.mjs` 改为持久 Unix Socket 连接复用；`rules/AGENTS.md` 默认用 `Model: "flash"` 拉起 `desktop` 子代理。

## v0.2.0 改动

- 接入 macOS 原生 `Vision` 离线中英文 OCR（`OCREngine.swift`）：`desktop_snapshot` 在 AX 有效控件少于 8 个时自动补齐可点击的 `[o1..oN]` 文本引用（跳过 `AXSecureTextField` 区域）。
- 前台窗口截图默认 `include_popups: true`（按窗口外扩 `16pt` 裁剪显示画面），覆盖悬停/右键浮窗菜单；新增 `grid: true` 在图上绘制 100px 坐标标尺网格。
- 默认截图参数改为 `max_dimension: 1024`、`quality: 0.72`；标注图中 OCR 框用玫红，AX 框用青/绿/琥珀/紫。
- `desktop_click` 新增 `hold_ms` 原地长按（不发 `mouseDragged`）；`desktop_batch` 改为整批动作结束后归位一次人类鼠标。
- 悬浮光标增加渐隐运动尾迹、140ms 点击按压缩放、长按进度环、目标窗口光框平滑插值；菜单栏增加悬浮层开关。

## 操控与安全机制

- 优先走 `AXPress` 后台触发原生控件（绿色涟漪，不抢真实鼠标）；遇到 Electron/网页区域或不支持后台动作的控件，才退回前台 `CGEventPost` 并瞬时归位人类鼠标。
- 中文、emoji、多行和超过 20 个字符的文本默认用剪贴板中转粘贴，结束后恢复原剪贴板内容。
- AI 执行期间，物理鼠标移动超过 `80pt`、物理点击鼠标，或按下 `⌃⌥Esc`，都会立刻暂停操控。
- 密码框（`AXSecureTextField`）跳过读取，统一返回 `<redacted>`。
- 截图保存于 `~/.agy-desktop/shots/`，只保留最新 50 张，且截图时自动排除 `AgyDesktop` 自己的悬浮层。

## 已知局限

- macOS 没有原生双硬件光标，悬浮光标是透明穿透层绘制的视觉指针，后台 `AXPress` 对自定义画布和部分 Electron 控件无效，只能切前台接管。
- MCP 走「快照/截图 → 决策 → 动作 → 复检」回合制循环，单步耗时取决于模型推理，不做视频流式微操。
- 刚创建新插件目录时，桌面端插件页缓存可能需要刷新或重启才会显示 `agy-desktop` 卡片，但 MCP 和 skill 会在下一轮对话自动被发现。
