# ChatGPT Auto-Driver 🤖

自动驱动 ChatGPT macOS 客户端对话持续进行的工具。

## 功能

| 功能 | 说明 |
|---|---|
| **自动点击授权** | 当 ChatGPT 弹出 Allow / Always Allow 授权按钮时，自动点击同意 |
| **自动推动对话** | 当对话停滞（无授权、无生成活动）时，自动发送"请继续完成并提交"推动对话继续 |

## Demo

**自动点击授权卡片：** 机器人每 2 秒扫描 ChatGPT 窗口，发现 Allow 按钮立即点击

<img src="assets/demo-chatgpt.png" width="400" alt="ChatGPT 授权卡片弹窗">

**运行日志：** 终端实时显示自动点击记录

<img src="assets/demo-terminal.png" width="700" alt="自动点击 Allow 按钮的终端日志">

**实际效果：** ChatGPT 在机器人驱动下自动完成了 199 次代码提交

<img src="assets/demo-commits.png" width="700" alt="AtomGit 项目 199 次 commits">

## 工作机制

```
每 2 秒扫描一次 ChatGPT 窗口
  │
  ├─ 发现 Allow 按钮 → 立即点击 ✅
  │
  ├─ 发现 "Stop generating" → 正在生成，等待 ⏳
  │
  └─ 都没有 → 空闲计数+1
       │
       └─ 连续 8 次(16秒)空闲 → 自动发送"请继续完成并提交" 📤
          （两次自动发送间隔至少 20 秒）
```

## 前提条件

- macOS 12.0+
- ChatGPT macOS 客户端（从 Mac App Store 安装）
- 辅助功能权限（必须）

## 安装

### 1. 编译

```bash
git clone https://github.com/hu-qi/chatgpt-auto-driver.git
cd chatgpt-auto-driver
swiftc chatgpt_auto_driver.swift -o chatgpt_auto_driver
```

### 2. 授予辅助功能权限

**这一步必须做，否则脚本无法操控 ChatGPT 窗口。**

1. 打开 **系统设置 → 隐私与安全 → 辅助功能**
2. 点 🔒 解锁
3. 点 **+** 号，添加你运行此脚本的终端 App（如 Terminal.app、iTerm2、Alacritty 等）
4. 确保开关 ✅ 打开

> ⚠️ 如果你用 IDE 内置终端运行，需要给 IDE 本身授权（如 Cursor、VS Code 等）。

## 使用

### 方式一：在终端中直接运行

```bash
./chatgpt_auto_driver
```

运行后保持终端窗口打开，脚本会持续运行直到你按 `Ctrl+C`。

### 方式二：在独立终端窗口运行

```bash
osascript -e 'tell application "Terminal" to do script "/path/to/chatgpt_auto_driver"'
```

这样会打开一个新的终端窗口，关闭该窗口即可停止。

## 自定义配置

打开 `chatgpt_auto_driver.swift`，修改以下常量：

| 常量 | 默认值 | 说明 |
|---|---|---|
| `CHECK_INTERVAL` | 2 秒 | 扫描间隔 |
| `PROMPT_TEXT` | "请继续完成并提交" | 停滞时发送的推动文字 |
| `IDLE_THRESHOLD` | 8 次（16 秒） | 连续空闲多少次后发送推动消息 |
| `MIN_SEND_INTERVAL` | 20 秒 | 两次自动发送最短间隔 |

修改后重新编译即可。

## 停止

- 在运行脚本的终端中按 `Ctrl+C`
- 或执行 `pkill -f chatgpt_auto_driver`

## 原理

脚本使用 macOS Accessibility API（辅助功能 API）：

1. 通过 `AXUIElement` 遍历 ChatGPT 窗口的 UI 元素树
2. 检测 `AXButton` 中描述包含 "Allow" 等关键词的按钮 → 调用 `AXPress` 或模拟鼠标点击
3. 检测 `AXButton` 中描述包含 "Stop" 的按钮 → 判断是否正在生成回复
4. 找到聊天输入框 `AXTextArea` → 设置 `AXValue` 写入文本 → 按 Enter 发送

所有操作均在本地完成，不读取、不上传任何聊天内容。

## 常见问题

### Q: 运行后提示"没有辅助功能权限"

按照 [安装第2步](#2-授予辅助功能权限) 操作。如果已添加但仍报错，尝试：
- 完全退出终端 App 后重新打开
- 在辅助功能列表中先删除再重新添加

### Q: Allow 按钮没有被自动点击

1. 确认 ChatGPT 窗口在前台
2. 确认按钮文字确实是 "Allow"（中文界面可能是"允许"）
3. 如果按钮文字不同，修改 `findAllowButtons` 函数中的 `allowKeywords` 数组

### Q: 自动发送消息不生效

1. 确认对话确实已停滞（GPT 已完成回复，没有在生成中）
2. 等待 16 秒以上的空闲时间
3. 检查终端窗口中脚本的日志输出

## License

MIT
