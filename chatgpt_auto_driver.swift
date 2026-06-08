import ApplicationServices
import AppKit
import Foundation

// ============================================================
// ChatGPT Auto-Driver Bot
// 1. 自动点击 Allow 授权按钮
// 2. 当对话完成（无授权卡片）时，自动发送"请继续完成并提交"
// 按 Ctrl+C 停止
// ============================================================

guard AXIsProcessTrusted() else {
    fputs("❌ 没有辅助功能权限\n", stderr)
    exit(1)
}

let CHECK_INTERVAL: useconds_t = 2_000_000  // 2秒检查一次
let PROMPT_TEXT = "请继续完成并提交"
let IDLE_THRESHOLD = 8  // 连续8次(16秒)没发现 Allow 且没在生成，就发消息推动
let MIN_SEND_INTERVAL: TimeInterval = 20  // 两次自动发送最短间隔20秒

var clickCount = 0
var sendCount = 0
var lastSendTime: Date = .distantPast
var idleCount = 0
var lastActionTime = Date()

fputs("🤖 ChatGPT Auto-Driver Bot 已启动\n", stdout)
fputs("   功能1: 自动点击 Allow 授权按钮\n", stdout)
fputs("   功能2: 对话停滞时自动发送 \"\(PROMPT_TEXT)\"\n", stdout)
fputs("   按 Ctrl+C 停止\n\n", stdout)
fflush(stdout)

// --- 工具函数 ---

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

// 找右侧聊天面板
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

// 递归找 Allow 按钮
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

// 找"Stop generating"按钮（说明正在生成中）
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

// 找输入框 TextArea
func findInputArea(_ elem: AXUIElement, depth: Int) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = getStringAttr(elem, kAXRoleAttribute as String)
    let size = getCGSizeAttr(elem, kAXSizeAttribute as String)
    
    // 输入框是 AXTextArea，且宽度较大（>500）
    if role == "AXTextArea" && size != nil && size!.width > 500 {
        return elem
    }
    for kid in getChildren(elem) {
        if let found = findInputArea(kid, depth: depth + 1) { return found }
    }
    return nil
}

// 找 Send 按钮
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

// 在输入框输入文字
func typeText(_ text: String, into elem: AXUIElement) -> Bool {
    // 方法1: 通过 AXValue 设置
    let err = AXUIElementSetAttributeValue(elem, kAXValueAttribute as CFString, text as CFTypeRef)
    if err == .success { return true }
    
    // 方法2: 先聚焦，再用 CGEvent 模拟键盘输入
    // 聚焦
    AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200000)
    
    // 清空已有内容
    let source = CGEventSource(stateID: .hidSystemState)
    
    // Cmd+A 全选
    let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true)
    let aDown = CGEvent(keyboardEventSource: source, virtualKey: 0x00, keyDown: true)
    aDown?.flags = .maskCommand
    
    let aUp = CGEvent(keyboardEventSource: source, virtualKey: 0x00, keyDown: false)
    aUp?.flags = .maskCommand
    let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
    
    cmdDown?.post(tap: .cghidEventTap)
    aDown?.post(tap: .cghidEventTap)
    aUp?.post(tap: .cghidEventTap)
    cmdUp?.post(tap: .cghidEventTap)
    usleep(100000)
    
    // 逐字输入
    for char in text {
        let keyCode = char.utf16.first ?? 0
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(keyCode), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(keyCode), keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
        usleep(30000)
    }
    
    return true
}

// 用粘贴板方式输入（更可靠）
func pasteText(_ text: String, into elem: AXUIElement) -> Bool {
    // 保存剪贴板
    let pasteboard = NSPasteboard.general
    let oldContent = pasteboard.string(forType: .string)
    
    // 写入新内容
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    
    // 聚焦输入框
    AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, true as CFTypeRef)
    usleep(200000)
    
    // Cmd+V 粘贴
    let source = CGEventSource(stateID: .hidSystemState)
    let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true)
    let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
    vDown?.flags = .maskCommand
    let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
    vUp?.flags = .maskCommand
    let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
    
    cmdDown?.post(tap: .cghidEventTap)
    vDown?.post(tap: .cghidEventTap)
    vUp?.post(tap: .cghidEventTap)
    cmdUp?.post(tap: .cghidEventTap)
    usleep(300000)
    
    // 恢复剪贴板
    if let old = oldContent {
        pasteboard.clearContents()
        pasteboard.setString(old, forType: .string)
    }
    
    return true
}

// 按 Enter 发送
func pressEnter() {
    let source = CGEventSource(stateID: .hidSystemState)
    let enterDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true)
    let enterUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)
    enterDown?.post(tap: .cghidEventTap)
    enterUp?.post(tap: .cghidEventTap)
}

// 点击元素
func clickElement(_ elem: AXUIElement) -> Bool {
    let err = AXUIElementPerformAction(elem, kAXPressAction as CFString)
    if err == .success { return true }
    
    guard var point = getCGPointAttr(elem, kAXPositionAttribute as String) else { return false }
    if let size = getCGSizeAttr(elem, kAXSizeAttribute as String) {
        point.x += size.width / 2
        point.y += size.height / 2
    }
    
    let source = CGEventSource(stateID: .hidSystemState)
    let mouseDown = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
    let mouseUp = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
    mouseDown?.post(tap: .cghidEventTap)
    usleep(50000)
    mouseUp?.post(tap: .cghidEventTap)
    return true
}

// --- 主循环 ---

let dateFormatter = DateFormatter()
dateFormatter.dateFormat = "HH:mm:ss"
var heartbeat = 0

while true {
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
            // 正在生成中，重置计数
            idleCount = 0
            lastActionTime = now
        } else {
            // 没在生成，也没发现 Allow
            idleCount += 1
            
            if idleCount >= IDLE_THRESHOLD {
                let timeSinceLastSend = now.timeIntervalSince(lastSendTime)
                
                if timeSinceLastSend > MIN_SEND_INTERVAL {
                    // 对话停滞，发送推动消息
                    if let inputArea = findInputArea(panel, depth: 0) {
                        fputs("[\(ts)] 📝 对话停滞，发送推动消息: \"\(PROMPT_TEXT)\"\n", stdout)
                        fflush(stdout)
                        
                        // 聚焦输入框
                        AXUIElementSetAttributeValue(inputArea, kAXFocusedAttribute as CFString, true as CFTypeRef)
                        usleep(300000)
                        
                        // 清空输入框
                        AXUIElementSetAttributeValue(inputArea, kAXValueAttribute as CFString, "" as CFTypeRef)
                        usleep(100000)
                        
                        // 用 AXValue 设置文本
                        let setErr = AXUIElementSetAttributeValue(inputArea, kAXValueAttribute as CFString, PROMPT_TEXT as CFTypeRef)
                        
                        if setErr == .success {
                            usleep(200000)
                            
                            // 先尝试点击 Send 按钮
                            if let sendBtn = findSendButton(panel, depth: 0) {
                                clickElement(sendBtn)
                                fputs("[\(ts)] ✅ 已点击发送按钮\n", stdout)
                            } else {
                                // 按 Enter 发送
                                pressEnter()
                                fputs("[\(ts)] ✅ 已按 Enter 发送\n", stdout)
                            }
                            
                            sendCount += 1
                            lastSendTime = now
                            lastActionTime = now
                        } else {
                            // AXValue 设置失败，用粘贴板方式
                            fputs("[\(ts)] ⚠️ AXValue设置失败，尝试粘贴板方式\n", stdout)
                            fflush(stdout)
                            
                            if pasteText(PROMPT_TEXT, into: inputArea) {
                                usleep(300000)
                                if let sendBtn = findSendButton(panel, depth: 0) {
                                    clickElement(sendBtn)
                                } else {
                                    pressEnter()
                                }
                                sendCount += 1
                                lastSendTime = now
                                lastActionTime = now
                                fputs("[\(ts)] ✅ 粘贴板发送成功\n", stdout)
                            }
                        }
                        fflush(stdout)
                    }
                }
                
                idleCount = 0  // 重置，等下一个周期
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
