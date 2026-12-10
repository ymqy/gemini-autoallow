# gemini-autoallow

Mac 上为 **Gemini 桌面版**（`com.google.GeminiMacOS`）自动审批并无感点击 Run Command 卡片（Deny / Allow）的原生菜单栏守护应用。  
设计目标：**稳态 0 轮询、0 常驻定时器、空闲 CPU ~0%**，只在审批卡片真实出现或点击菜单栏时工作。

## 背景与实测结论

Gemini 桌面版没有暴露 CLI 的 `--approval-mode=yolo` 自动放行开关，Agent 每跑一条命令都需要手动点击 Allow。

| 场景（Agent 空闲等输入） | Gemini CPU |
| :--- | :--- |
| 无 AX 查询基线 | 3~12% |
| `cua-driver` `waitFor` 高频轮询 | 83~89% |
| `gemini-autoallow` 事件驱动守护 | ~0.0% |

### Phase 1 探针实证结论（`probe/phase1.log`）

1. **真实底层技术栈**：Gemini 桌面版（`com.google.GeminiMacOS`）为 **AppKit + SwiftUI（`NSHostingView`）+ `WKWebView`** 原生混合架构（惰性无障碍树合成，单次全树拉取约 0.8s CPU），必须采用事件驱动而非轮询。
2. **无需开启 `AXEnhancedUserInterface`**：默认 `AXEnhancedUserInterface = false` 下系统仍会原生推送 `AXWindowCreated`、`AXFocusedUIElementChanged` 与容器层（`AXHostingView`）`AXLayoutChanged` 通知。
3. **主信号链路**：卡片出现时焦点保留在输入框而非按钮，因此采用 **`AXWindowCreated` + 容器层 `AXLayoutChanged` → 300ms 尾随防抖 → 尾优先有界子树扫描** 作为主路径。
4. **词边界配对校验**：真实按钮描述为 `"Allow, keyboard shortcut Command Return"`，采用词边界匹配并校验同卡片内配对的 `Deny` 按钮，杜绝误触普通按钮。

## 菜单栏状态与交互设计

程序默认以无 Dock 图标的原生 macOS 菜单栏应用（`.accessory` / `LSUIElement`）运行，菜单仅在点开时按需构建（`menuNeedsUpdate`），**不引入任何后台刷新定时器**：

| 菜单栏图标 (SF Symbol) | 徽标 | 含义与触发条件 |
| :--- | :--- | :--- |
| `bolt.shield.fill`（高亮实心盾） | 可选放行计数 / `演练` | **正在守护 Gemini**：已挂载目标 PID，实时监听审批卡片 |
| `checkmark.shield.fill`（对勾盾） | 闪现 1.5 秒 | **刚刚完成自动放行**：`AXPress` 成功触发后的瞬时视觉反馈 |
| `exclamationmark.shield.fill`（感叹号盾） | `!` | **高危命令已拦截**：卡片命中安全护栏未自动点击，提醒切回窗口人工确认（点开菜单自动消警） |
| `bolt.shield`（半透明空心盾） | 无 | **待机中（0% CPU）**：Gemini 尚未启动，等待 `NSWorkspace` 启动通知 |
| `pause.circle`（半透明暂停） | 无 | **已暂停**：手动关闭自动放行（快捷键 `⌘E` 一键恢复） |
| `lock.shield`（锁盾） | `!` | **缺少辅助功能权限**：菜单顶部提供一键跳转系统设置授权，授权后点开菜单即自动挂载，不会触发 LaunchAgent 崩溃重启循环 |

### 下拉菜单功能结构

- **实时状态头**：当前守护状态（含目标 `PID`）、累计放行 / 拦截 / 演练计数与当前模式
- **一键开关与扫描**：`启用自动审批放行 (⌘E)`、`立即扫描当前窗口 (⌘R)`、`在菜单栏显示放行次数`
- **安全护栏模式热切换**（自动持久化至 `~/.config/gemini-autoallow/ui-state.json`）：
  - **标准模式**：拦截高危黑名单（`sudo`、非 `/tmp` 的 `rm -rf`、`sh -c` 嵌套危险命令、`curl|sh`、`git push -f`、`git reset --hard`、敏感凭证目录等）
  - **严格模式**：命令首程序必须命中安全开发工具白名单 **且** 通过高危黑名单
  - **演练模式（Dry-Run）**：仅识别卡片并记录判定日志，不实际点击 `Allow`
- **最近审批记录（最近 8 条）**：显示时间戳、放行/拦截图标、命令摘要与拦截原因；**点击任意记录即可将完整命令与判定原因复制到剪贴板**

## 核心事件闭环

```svg
<svg viewBox="0 0 680 312" xmlns="http://www.w3.org/2000/svg">
  <defs>
    <marker id="arrow" viewBox="0 0 10 10" refX="8" refY="5" markerUnits="userSpaceOnUse" markerWidth="10" markerHeight="10" orient="auto">
      <path d="M 2.5 1.5 L 8 5 L 2.5 8.5" fill="none" stroke="#a1a1aa" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>
    </marker>
    <marker id="arrow-warn" viewBox="0 0 10 10" refX="8" refY="5" markerUnits="userSpaceOnUse" markerWidth="10" markerHeight="10" orient="auto">
      <path d="M 2.5 1.5 L 8 5 L 2.5 8.5" fill="none" stroke="#fbbf24" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>
    </marker>
    <marker id="arrow-ok" viewBox="0 0 10 10" refX="8" refY="5" markerUnits="userSpaceOnUse" markerWidth="10" markerHeight="10" orient="auto">
      <path d="M 2.5 1.5 L 8 5 L 2.5 8.5" fill="none" stroke="#34d399" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>
    </marker>
  </defs>

  <rect x="4" y="4" width="672" height="304" rx="16" fill="#18181b" stroke="#2e2e34" stroke-width="1"/>

  <rect x="24" y="28" width="172" height="80" rx="40" fill="#27272a" stroke="#3f3f46" stroke-width="1.2"/>
  <rect x="254" y="28" width="172" height="80" rx="40" fill="#172554" stroke="#3b82f6" stroke-width="1.5"/>
  <rect x="484" y="28" width="172" height="80" rx="40" fill="#27272a" stroke="#3f3f46" stroke-width="1.2"/>

  <rect x="24" y="204" width="172" height="80" rx="40" fill="#052e16" stroke="#10b981" stroke-width="1.5"/>
  <rect x="254" y="204" width="172" height="80" rx="40" fill="#172554" stroke="#3b82f6" stroke-width="1.5"/>
  <rect x="484" y="204" width="172" height="80" rx="40" fill="#27272a" stroke="#3f3f46" stroke-width="1.2"/>

  <rect x="292" y="144" width="96" height="24" rx="12" fill="#292524" stroke="#f59e0b" stroke-width="1"/>

  <line x1="204" y1="68" x2="246" y2="68" fill="none" stroke="#a1a1aa" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow)"/>
  <line x1="434" y1="68" x2="476" y2="68" fill="none" stroke="#a1a1aa" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow)"/>
  <line x1="570" y1="116" x2="570" y2="196" fill="none" stroke="#a1a1aa" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow)"/>
  <line x1="476" y1="244" x2="434" y2="244" fill="none" stroke="#a1a1aa" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow)"/>
  <line x1="246" y1="244" x2="204" y2="244" fill="none" stroke="#34d399" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow-ok)"/>

  <line x1="340" y1="196" x2="340" y2="172" fill="none" stroke="#fbbf24" stroke-width="1.6" stroke-dasharray="4 4"/>
  <line x1="340" y1="138" x2="340" y2="116" fill="none" stroke="#fbbf24" stroke-width="1.6" stroke-dasharray="4 4" marker-end="url(#arrow-warn)"/>

  <text x="110" y="59" text-anchor="middle" dominant-baseline="central" fill="#f4f4f5" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">1. 按需事件挂载</text>
  <text x="110" y="81" text-anchor="middle" dominant-baseline="central" fill="#a1a1aa" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="12">NSWorkspace + AX</text>

  <text x="340" y="59" text-anchor="middle" dominant-baseline="central" fill="#eff6ff" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">2. 防抖与冷却缓存</text>
  <text x="340" y="81" text-anchor="middle" dominant-baseline="central" fill="#93c5fd" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="12">Debounce 300ms</text>

  <text x="570" y="59" text-anchor="middle" dominant-baseline="central" fill="#f4f4f5" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">3. 受限子树搜索</text>
  <text x="570" y="81" text-anchor="middle" dominant-baseline="central" fill="#a1a1aa" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="12">尾优先遍历 (≤600)</text>

  <text x="570" y="235" text-anchor="middle" dominant-baseline="central" fill="#f4f4f5" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">4. 解析审批卡片</text>
  <text x="570" y="257" text-anchor="middle" dominant-baseline="central" fill="#a1a1aa" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="12">Allow 按钮 + 命令原文</text>

  <text x="340" y="235" text-anchor="middle" dominant-baseline="central" fill="#eff6ff" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">5. 双层安全护栏</text>
  <text x="340" y="257" text-anchor="middle" dominant-baseline="central" fill="#93c5fd" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="12">白名单放行 / 黑名单拦</text>

  <text x="110" y="235" text-anchor="middle" dominant-baseline="central" fill="#ecfdf5" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="14" font-weight="600">6. 后台无感点击</text>
  <text x="110" y="257" text-anchor="middle" dominant-baseline="central" fill="#6ee7b7" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="12">AXPress + 菜单栏状态</text>

  <text x="340" y="156" text-anchor="middle" dominant-baseline="central" fill="#fcd34d" font-family="-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif" font-size="12">拦截记入指纹</text>
</svg>
```

## 自动构建与固定下载链接

每次推送到 `main` 分支（或手动触发 `Build & Release` 工作流）时，GitHub Actions（`macos-15`）会自动运行 `swift test` 并打包最新产物覆盖更新至滚动 [`latest` Release](https://github.com/ymqy/gemini-autoallow/releases/tag/latest)，下载链接固定不变：

- **DMG 安装镜像（arm64）**：`https://github.com/ymqy/gemini-autoallow/releases/download/latest/GeminiAutoAllow-arm64.dmg`
- **App 压缩包（arm64）**：`https://github.com/ymqy/gemini-autoallow/releases/download/latest/GeminiAutoAllow-arm64.app.zip`
- **SHA256 校验文件**：`https://github.com/ymqy/gemini-autoallow/releases/download/latest/SHA256SUMS.txt`

> 提示：CI 产物使用 ad-hoc 签名。首次从浏览器下载后若 macOS Gatekeeper 提示“已损坏”或无法打开，可执行一次清除隔离属性：
> ```sh
> xattr -dr com.apple.quarantine /Applications/GeminiAutoAllow.app
> ```

## 快速构建与安装

```sh
# 本地编译与运行全部单元测试
swift build
swift test

# 直接启动菜单栏应用（默认在右上角状态栏显示盾牌图标）
.build/debug/gemini-autoallow

# 打包为 ~/Applications/GeminiAutoAllow.app 并注册开机自启 LaunchAgent
./scripts/install-launchagent.sh

# 卸载服务与应用包
./scripts/uninstall-launchagent.sh
```

### 自定义安全规则（可选）

编辑 `~/.config/gemini-autoallow/config.json` 可扩展自定义拦截关键词或严格模式白名单程序：

```json
{
  "mode": "standard",
  "extraBlockedSubstrings": ["kubectl delete", "terraform destroy"],
  "extraAllowedExecutables": ["uv", "ruff", "bun"]
}
```
