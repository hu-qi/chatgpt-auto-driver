import ApplicationServices
import AppKit
import Foundation

// ============================================================
// ChatGPT Auto-Driver Bot
// 1. 自动点击 Allow 授权按钮
// 2. 当对话完成（无授权卡片）时，自动发送推动消息
// 按 Ctrl+C 停止
// ============================================================

guard AXIsProcessTrusted() else {
    fputs("❌ 没有辅助功能权限，请在系统设置中授权\n", stderr)
    exit(1)
}

let CHECK_INTERVAL: useconds_t = 2_000_000  // 2秒
let PROMPT_TEXT = "请继续完成并提交"
let IDLE_THRESHOLD = 8       // 连续8次(16秒)空闲 -> 触发推动
let MIN_SEND_INTERVAL: TimeInterval = 20     // 两次自动发送最短间隔20秒

var clickCount = 0
var sendCount = 0
var lastSendTime: Date = .distantPast
var idleCount = 0
var lastActionTime = Date()
var isRunning = true

// SIGINT (Ctrl+C) 优雅退出
signal(SIGINT) { _ in
    fputs("\n🛑 收到退出信号，正在停止...\n", stdout)
    fflush(stdout)
    isRunning = false
}

// 全局 CGEventSource（复用，避免重复创建）
let eventSource = CGEventSource(stateID: .hidSystemState)

fputs("🤖 ChatGPT Auto-Driver Bot v1.1 已启动\n", stdout)
fputs("   功能1: 自动点击 Allow 授权按钮\n", stdout)
fputs("   功能2: 对话停滞时自动发送 \"\(PROMPT_TEXT)\"\n", stdout)
fputs("   按 Ctrl+C 停止\n\n", stdout)
fflush(stdout)

// MARK: - 辅助功能 API 工具

func getStringAttr(_ elem: AXUIElement, _ attr: String) -> String {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    guard err == .success else { return "" }
    return val as? String ?? ""
}

func getChildren(_ elem: AXUIElement) -> [AXUIElement] {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &val)
    guard err == .success, let kids = val as? [AXUIElement] else { return [] }
    return kids
}

func getCGPointAttr(_ elem: AXUIElement, _ attr: String) -> CGPoint? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    guard err == .success else { return nil }
    var point = CGPoint.zero
    let axVal = val as! AXValue
    guard AXValueGetType(axVal) == .cgPoint else { return nil }
    AXValueGetValue(axVal, .cgPoint, &point)
    return point
}

func getCGSizeAttr(_ elem: AXUIElement, _ attr: String) -> CGSize? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    guard err == .success else { return nil }
    var size = CGSize.zero
    let axVal = val as! AXValue
    guard AXValueGetType(axVal) == .cgSize else { return nil }
    AXValueGetValue(axVal, .cgSize, &size)
    return size
}

// MARK: - 窗口/元素查找

func findChatGPTApp() -> AXUIElement? {
    let apps = NSWorkspace.shared.runningApplications
    for app in apps {
        if app.localizedName == "ChatGPT" {
            return AXUIElementCreateApplication(app.processIdentifier)
        }
    }
    return nil
}

func getMainWindow(_ appElem: AXUIElement) -> AXUIElement? {
    var winList: AnyObject?
    let err = AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &winList)
    guard err == .success, let windows = winList as? [AXUIElement] else { return nil }
    return windows.first
}

/// 找右侧聊天面板（ChatGPT 的 SplitGroup 右侧区域）
func findRightPanel(_ elem: AXUIElement) -> AXUIElement? {
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    if role == "AXSplitGroup" {
        let kids = getChildren(elem)
        var groups: [AXUIElement] = []
        for kid in kids {
            let kr = getStringAttr(kid, kAXRoleAttribute as String)
            if kr == "AXGroup" { groups.append(kid) }
        }
        if groups.count >= 2 { return groups[1] }
    }
    for kid in getChildren(elem) {
        if let found = findRightPanel(kid) { return found }
    }
    return nil
}

/// 递归查找 Allow 授权按钮
func findAllowButtons(_ elem: AXUIElement, depth: Int) -> [AXUIElement] {
    var results: [AXUIElement] = []
    if depth > 15 { return results }
    
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    let title = getStringAttr(elem, kAXTitleAttribute as String)
    let desc = getStringAttr(elem, kAXDescriptionAttribute as String)
    let value = getStringAttr(elem, kAXValueAttribute as String)
    let combined = "\(title) \(desc) \(value)".lowercased()
    
    let clickableRoles: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuButton"]
    let allowKeywords = ["allow", "always allow", "agree", "confirm", "continue"]
    
    if clickableRoles.contains(role) && allowKeywords.contains(where: { combined.contains($0) }) {
        results.append(elem)
    }
    
    for kid in getChildren(elem) {
        results.append(contentsOf: findAllowButtons(kid, depth: depth + 1))
    }
    return results
}

/// 查找 Stop generating 按钮（用于判断是否正在生成）
func findStopButton(_ elem: AXUIElement, depth: Int) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    let desc = getStringAttr(elem, kAXDescriptionAttribute as String)
    
    if role == "AXButton" && desc.lowercased().contains("stop") {
        return elem
    }
    for kid in getChildren(elem) {
        if let found = findStopButton(kid, depth: depth + 1) { return found }
    }
    return nil
}

/// 查找聊天输入框
func findInputArea(_ elem: AXUIElement, depth: Int) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    let size = getCGSizeAttr(elem, kAXSizeAttribute as String)
    
    if role == "AXTextArea" && size != nil && size!.width > 500 {
        return elem
    }
    for kid in getChildren(elem) {
        if let found = findInputArea(kid, depth: depth + 1) { return found }
    }
    return nil
}

/// 查找发送按钮
func findSendButton(_ elem: AXUIElement, depth: Int) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    let desc = getStringAttr(elem, kAXDescriptionAttribute as String)
    let title = getStringAttr(elem, kAXTitleAttribute as String)
    let combined = "\(desc) \(title)".lowercased()
    
    if role == "AXButton" && (combined.contains("send") || combined.contains("submit")) {
        return elem
    }
    for kid in getChildren(elem) {
        if let found = findSendButton(kid, depth: depth + 1) { return found }
    }
    return nil
}

// MARK: - 键盘/鼠标操作

/// 发送键盘组合键（如 Cmd+A, Cmd+V）
func sendKeyCombo(_ keyCode: UInt16, modifier: CGEventFlags = []) {
    let modDown: CGEvent?
    if modifier.contains(.maskCommand) {
        modDown = CGEvent(keyboardEventSource: eventSource, virtualKey: 0x37, keyDown: true)
        modDown?.post(tap: .cghidEventTap)
    }
    
    let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true)
    keyDown?.flags = modifier
    let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false)
    keyUp?.flags = modifier
    
    keyDown?.post(tap: .cghidEventTap)
    keyUp?.post(tap: .cghidEventTap)
    
    if modifier.contains(.maskCommand) {
        let modUp = CGEvent(keyboardEventSource: eventSource, virtualKey: 0x37, keyDown: false)
        modUp?.post(tap: .cghidEventTap)
    }
}

/// 按 Enter
func pressEnter() {
    let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: 0x24, keyDown: true)
    let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: 0x24, keyDown: false)
    keyDown?.post(tap: .cghidEventTap)
    keyUp?.post(tap: .cghidEventTap)
}

/// 通过剪贴板粘贴文字到输入框
@discardableResult
func pasteText(_ text: String, into elem: AXUIElement) -> Bool {
    let pasteboard = NSPasteboard.general
    let oldContent = pasteboard.string(forType: .string)
    
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    
    // 聚焦输入框
    AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200_000)
    
    // Cmd+V
    sendKeyCombo(0x09, modifier: .maskCommand)
    usleep(300_000)
    
    // 恢复剪贴板
    if let old = oldContent {
        pasteboard.clearContents()
        pasteboard.setString(old, forType: .string)
    }
    
    return true
}

/// 点击 UI 元素
@discardableResult
func clickElement(_ elem: AXUIElement) -> Bool {
    let err = AXUIElementPerformAction(elem, kAXPressAction as CFString)
    if err == .success { return true }
    
    guard var point = getCGPointAttr(elem, kAXPositionAttribute as String) else { return false }
    if let size = getCGSizeAttr(elem, kAXSizeAttribute as String) {
        point.x += size.width / 2
        point.y += size.height / 2
    }
    
    let mouseDown = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
    let mouseUp = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
    mouseDown?.post(tap: .cghidEventTap)
    usleep(50_000)
    mouseUp?.post(tap: .cghidEventTap)
    return true
}

// MARK: - 主循环

let dateFormatter = DateFormatter()
dateFormatter.dateFormat = "HH:mm:ss"
var heartbeat = 0

while isRunning {
    let now = Date()
    let ts = dateFormatter.string(from: now)
    
    if let chatApp = findChatGPTApp(),
       let win = getMainWindow(chatApp),
       let panel = findRightPanel(win) {
        
        // ====== 功能1: 自动点击 Allow ======
        let allowButtons = findAllowButtons(panel, depth: 0)
        if !allowButtons.isEmpty {
            idleCount = 0
            lastActionTime = now
            
            for btn in allowButtons {
                let desc = getStringAttr(btn, kAXDescriptionAttribute as String)
                let title = getStringAttr(btn, kAXTitleAttribute as String)
                fputs("[\(ts)] 🎯 发现授权按钮: \"\(desc)\(title)\"\n", stdout)
                
                if clickElement(btn) {
                    clickCount += 1
                    fputs("[\(ts)] ✅ 已点击授权 (第\(clickCount)次)\n", stdout)
                }
                fflush(stdout)
            }
        }
        
        // ====== 功能2: 检测对话停滞，自动发消息推动 ======
        let isGenerating = findStopButton(panel, depth: 0) != nil
        
        if isGenerating {
            idleCount = 0
            lastActionTime = now
        } else {
            idleCount += 1
            
            if idleCount >= IDLE_THRESHOLD {
                let timeSinceLastSend = now.timeIntervalSince(lastSendTime)
                
                if timeSinceLastSend > MIN_SEND_INTERVAL {
                    if let inputArea = findInputArea(panel, depth: 0) {
                        fputs("[\(ts)] 📝 对话停滞，发送推动消息: \"\(PROMPT_TEXT)\"\n", stdout)
                        fflush(stdout)
                        
                        // 聚焦输入框
                        AXUIElementSetAttributeValue(inputArea, kAXFocusedAttribute as CFString, true as CFTypeRef)
                        usleep(300_000)
                        
                        // 清空并写入文本
                        let setErr = AXUIElementSetAttributeValue(inputArea, kAXValueAttribute as CFString, "" as CFTypeRef)
                        if setErr == .success {
                            usleep(100_000)
                            AXUIElementSetAttributeValue(inputArea, kAXValueAttribute as CFString, PROMPT_TEXT as CFTypeRef)
                            usleep(200_000)
                        } else {
                            // 退路：粘贴板方式
                            pasteText(PROMPT_TEXT, into: inputArea)
                        }
                        
                        // 发送
                        if let sendBtn = findSendButton(panel, depth: 0) {
                            clickElement(sendBtn)
                            fputs("[\(ts)] ✅ 已点击发送按钮\n", stdout)
                        } else {
                            pressEnter()
                            fputs("[\(ts)] ✅ 已按 Enter 发送\n", stdout)
                        }
                        
                        sendCount += 1
                        lastSendTime = now
                        lastActionTime = now
                        fflush(stdout)
                    }
                }
                
                idleCount = 0
            }
        }
    }
    
    // 心跳
    heartbeat += 1
    if heartbeat % 15 == 0 {
        fputs("[\(ts)] 💓 运行中 | 授权点击:\(clickCount) | 推动发送:\(sendCount) | 空闲计数:\(idleCount)\n", stdout)
        fflush(stdout)
    }
    
    usleep(CHECK_INTERVAL)
}

fputs("\n🛑 机器人已停止，共点击授权 \(clickCount) 次，推动发送 \(sendCount) 次\n", stdout)
