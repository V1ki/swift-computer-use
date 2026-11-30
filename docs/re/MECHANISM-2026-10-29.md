# Codex / ChatGPT Computer Use：原生服务后台操作机制逆向（2026-10-29）

分析对象：`/Applications/ChatGPT.app`（`com.openai.codex`，26.1013.31256）
Computer Use 服务：`~/.codex/computer-use/Codex Computer Use.app`（`com.openai.sky.CUAService`，26.1013.1001501）
与安装包内 `@oai/sky/Codex Computer Use.app` 的 `SkyComputerUseService` **SHA-256 相同**（`f21c31c0…3d2e13`），本机只有这一份版本。

方法与限制：只做静态分析（`nm` + `swift-demangle`、`strings`、`dlopen`/`dlsym` 探测）+ 只读 AX 探测 + 我们自己构造的事件实验。
**未运行** OpenAI 的二进制，**未修改** `/Applications`，未改动 WeChat 数据。
服务端私有符号通过 SoftLink + SipHash 混淆，`nm -u` 看不到 `CGEventPost` 之类的直接引用；下文结论按证据强度分级。

---

## 1. 一句话结论

Codex CUA 的"后台操作"不是靠 `CGEventPostToPid` 一路走到底，而是：

> **定向 PID 事件 + 让目标 App「以为自己在前台」的合成激活（SyntheticAppFocusEnforcer）+ 用事件 tap 抑制这次激活对外产生的可见通知。**

它自己**不调 `NSRunningApplication.activate`**，所以你不会看到目标窗口被抬到最前面；但窗口服务器的前台进程确实被短暂设置过，再用私有 SPI 与事件抑制"抹掉"这次切换的痕迹。

---

## 2. 关键类型与符号证据

`nm SkyComputerUseService | swift-demangle` 得到（均为 **已验证**，符号表直接可见）：

### 2.1 事件合成与投递

| 符号 | 含义 |
|---|---|
| `AccessibilitySupport.SynthesizedEvent.send(to: Int32)` | 定向到 PID 投递（`CGEventPostToPid`） |
| `AccessibilitySupport.SynthesizedEvent.send(delay: Duration?)` | 全局投递（`CGEventPost`，tap = 1 即 `cgSessionEventTap`） |
| `SystemSoftware.CGEventAPI.post(_:tap:)` / `postToPid(_:pid:)` | 两条投递路径 |
| `SystemSoftware.CGEventAPI.tapCreateForPid(...)` | 针对单个 PID 的事件 tap |
| `CGEventRef.targetPID` / `subjectPID` / `windowID` / `sourcePID` | 事件字段读写封装 |
| `ApplicationUIElement.MouseEventTarget`（含 `pid`、`windowID`、`windowBounds`、`windowUsesFlippedCoordinates`） | 鼠标事件的完整目标描述 |

### 2.2 坐标编码（滚轮/点击）

`MouseEventTarget` 的四个字段对应三步编码（**已验证字段存在**，调用顺序为推断）：

1. `CGEventSetLocation`：全局屏幕点；
2. `CGEventSetIntegerValueField(91)` / `(92)`：`kCGMouseEventWindowUnderMousePointer` 与 `…ThatCanHandleThisEvent`，写入目标 windowID；
3. 私有 `CGEventSetWindowLocation`：窗口内坐标 = 全局点 − `windowBounds.origin`，必要时按 `windowUsesFlippedCoordinates` 做 Y 翻转。

私有符号探测（`dlopen`/`dlsym`，macOS 27.2）：

```
CoreGraphics:  CGEventSetWindowLocation      FOUND
               CGEventGetWindowLocation      FOUND
               CGEventPostToPSN              FOUND
SkyLight:      SLPSSetFrontProcessWithOptions FOUND
               CPSGetFrontProcess            FOUND
               CPSStealKeyFocus              FOUND
               CPSReleaseKeyFocus            FOUND
               SLSOrderWindow / CGSOrderWindow / CGSMoveWindow  FOUND
```

### 2.3 合成焦点（核心）

`AccessibilitySupport.SyntheticAppFocusEnforcer`：

```
enforceActiveState(for: WindowUIElementProtocol?)
safelyEnforceActiveState(for:) async
deactivateFocusEnforcer()
synthesizedActionWasPerformed()
startSuppressingMenuDismissalEvents(menuPID:)
stopSuppressingMenuDismissalEvents()
State.applicationIsActive
State.applicationBelievesItIsActive
State.applicationBelievesItHasFocus
```

成员变量（`OBJC_IVAR` 直接可见）：`activationEventTap`、`clickEventTap`、`keyboardEventTap`、`mouseEventTaps`、`activationEventSuppression`、`frontmostApplicationTracker`、`frontmostApplicationObserver`。

调用的底层 SPI（`SystemSoftware.ApplicationRegistrySPI`，**已验证符号存在**）：

```
setFrontProcess(&psn, windowID: UInt32, options: UInt32) -> CGError
getKeyFocusProcess(&psn, &flag) -> Int32
getProcessForPID / getProcessPID
releaseKeyFocus(withID: UInt32) -> Int32
setApplicationDesiresAttention(&psn, Bool)
```

`SetFrontProcessOptions` 选项位（**已验证枚举存在**）：`causedByUser`、`dontUnhide`、`noWindows`、`allWindows`。
=> 可用 `noWindows | dontUnhide` 把某进程设为前台/激活态而**不抬起窗口**，这正是"App 以为自己是前台、但你没看到窗口跳出来"的机制。

底层符号经哈希表还原为 **`_CPSSetFrontProcessWithOptions`**（不是 `SLPSSetFrontProcessWithOptions`）。

⚠️ 但二进制里**同时存在真实的 `activateWithOptions:` 分支**：说明"永不置前"的说法不成立，Codex CUA 是**按条件**在"真激活"与"合成激活"之间选择。

### 2.4 光标

- `SystemSoftware.WindowServerSPI.setCursorUpdatesFromBackground(Bool)`：抑制"后台事件更新光标位置"。
  混淆串经 XOR 0x80 还原为 `SetsCursorInBackground`，落到私有 `CGSSetConnectionProperty` 调用（**已由 SoftLink 哈希表第 10 项交叉验证**）。
- `ComputerUse.ComputerUseCursor` / `VirtualCursor`（`VirtualCursor.press()`）：CUA 自己**画一个虚拟光标**做视觉反馈，真实指针不必移动。

这一条正好解释了本机实验里的现象：我们向 `cghidEventTap` / `cgSessionEventTap` 投递带 `location` 的滚轮后，**真实光标会跳到该坐标**；OpenAI 的实现则显式关掉了这个后台光标更新。

### 2.5 合成激活事件（不用真置前的关键）

`SyntheticAppFocusEnforcer.enforceActiveState` 内部（反汇编 `0x1007479fc`）：

```text
otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:
→ .CGEvent
→ 0x100747e24  SynthesizedEvent.send(to: pid)
```

`SynthesizedEvent.notifyAppDeactivated`（`0x10075aeac`）可见 **event type 0xd（AppKit-defined）、subtype 0x2**。

即：它接收方向目标进程发送一个 **AppKit 定义型事件通知**，让目标 NSApplication 自行进入"我被激活/失活"的状态，而**不必真的改 WindowServer frontmost**。
这解释了"App 以为自己在前台、但你没看到窗口跳出来"。

### 2.5.1 AX 滚动级联

```
UIElementProtocol.hasScrollAction
UIElementProtocol.scrollUsingScrollBar(direction:)
UIElementProtocol.scrollToVisible(frame:) async
UIElementProtocol.verticalScrollBar / horizontalScrollBar
ScrollBarUIElement.setPercentage(CGFloat)
UIElementAction.scrollDownByPage / scrollUpByPage / scrollLeftByPage / scrollRightByPage / scrollToVisible
```

即滚动优先级：**元素滚动动作（AXScrollDownByPage 等）→ 滚动条按钮/百分比 → scrollToVisible → 合成滚轮事件**。
这与我们从 Apple 文档推出的路线一致；`deltaX/deltaY` 只在 `ComputerUseAppController.scroll(deltaX:deltaY:)` 这一层出现，属于最后的合成滚轮兜底。

---

## 3. IPC 与观测（与 JS 报告互证）

- socket：`~/Library/Group Containers/2DC432GLL2.com.openai.sky.CUAService/IPC/computeruse.sock`（`srw-------`）。
- 帧：4 字节小端长度 + UTF-8 JSON-RPC 2.0；握手 `ping` 携带 `clientApiVersion: "CodexComputerUseIPC-5"`。
- 服务端请求类型（`strings` 直接可见）：`AppStartRequest`、`AppGetSkyshotRequest`、`AppPerformActionRequest`、`AppPolicyRequest`、`AppStartCaptureRequest`、`AppNextCaptureUpdateRequest`、`EventStreamStartRequest`、`FrontmostWindowRequest`、`Messages*`、`Calendar*`、`Skysight*`、`XPC*` 等。
- 观测用 `SCScreenshotManager` / `SCStream` / `SCShareableContent`（`nm -u` 直接可见），并按 windowID 取图（`CGWindowListCreate`、`CGWindowListCreateDescriptionFromArray`、私有 `captureWindowImagesInRect`）。
- 目标窗口高亮动画：`AppStartCaptureAnimationRect/Target/Display/PresentationStyle`。
- 我们自己连接该 socket 发 `ping`：**服务读取后直接关闭连接（EOF）**，说明服务端校验连接方身份（`LOCAL_PEERTOKEN`、`invalidPeerTokenLength`、`AuthenticationRequirement`、`allowedRelayRequirement`）。因此无法用自建客户端直接借用 OpenAI 服务做对照实验。

---

## 4. 与本站 Swift 实现的差距

| 能力 | Codex CUA | 我们的 `cua` | 影响 |
|---|---|---|---|
| 定向投递 | `CGEventPostToPid` + 窗口号字段 + `CGEventSetWindowLocation` | 仅 `CGEventPostToPid` + 全局 `location` | WeChat 收不到滚轮 |
| 前台 | 不 activate，改为**合成激活 + 事件抑制** | `--activate` 才用全局投递 | 后台应用不认事件 |
| 光标 | 关闭后台光标更新 + 虚拟光标 | 全局投递会让真实光标跳到事件坐标 | 会打断用户 |
| 滚动 | AX 动作级联 → 滚动条 → scrollToVisible → 合成滚轮 | 直接换算像素发滚轮 | 对 AX 可滚的应用过度依赖事件 |
| 权限检测面 | 私有 SPI、按窗口截图、进程级事件 tap | 公开 API | 行为更容易被识别为"自动化" |

---

## 5. 本机实测（我们自己的事件，不是 Codex 的）

WeChat 后台、前台为 ChatGPT/Chrome 时，240px 向下滚轮：

| 路径 | 列表是否滚动 | 真实光标 |
|---|---|---|
| `CGEventPostToPid` + 全局 location | 否 | 不动 |
| `CGEventPostToPid` + location + 字段 91/92 + `CGEventSetWindowLocation` | 否 | 不动 |
| `CGEventPost(cghidEventTap)` | 是（-240px） | **跳到事件坐标** |
| `CGEventPost(cgSessionEventTap)` | 是（-240px） | **跳到事件坐标** |
| `CGEventPost(cgAnnotatedSessionEventTap)` | 否 | 不动 |

AX 侧：`session_list` 及其 5 层祖先、子树 200 节点内**均无**滚动动作、无滚动条、无可写滚动值。`AXUIElementCopyElementAtPosition` 在列表中心命中的是 `AXStaticText(session_item_…)`，链上无 `AXScrollArea`。

=> WeChat 会话列表**只能靠合成滚轮**；而 PID 投递要让 WeChat 接受，按 Codex 的做法还缺"合成激活"这一步。

---

## 5.1 伪造激活实验（2026-10-29 16:29，已执行）

探针：`tools/focusprobe/focusprobe.swift`（独立单文件，`swiftc -O` 编译；不改 `Package.swift`）。
原始数据：`tools/focusprobe/results-20261029-162939.json`（默认组合）、`tools/focusprobe/results-20261029-163011.json`（flip-y，preflight 中止）。

条件：微信 PID 87982 / window 22150 在后台，前台 Chrome 1522；`session_list` 可见、13 行。

| 试验 | 内容 | 13 个共同可见行 ΔY | 前台 | 光标 |
|---|---|---|---|---|
| T0 | 不发事件（基线） | 全部 0 | Chrome | 漂移 < 1.46px |
| T1 | 仅发 AppKit-defined 激活通知（type 13, subtype 1, windowID 22150）→ `post(pid)` | 全部 0 | Chrome 不变 | 同上 |
| T2 | 激活通知 + PID 滚轮（全局 (-355,-531)、字段 91/92、`CGEventSetWindowLocation` 局部 (180,451)、dy=240、不翻转 Y） | **全部 0** | Chrome 不变 | 同上 |

`isFocused` 由 false → false；234 次实时守卫采样全部通过；T3 因未指定 subtype 跳过。
flip-y 那一次在 preflight 就因光标实际位移 7.34px（≥2px 阈值）中止，**发出事件 0 个**，四个 trial 均未执行。

**结论（实测）**：单靠"向 PID 发 AppKit-defined 激活通知"不足以让微信接受 PID 滚轮，列表一行都没动；而且没有扰动前台与光标。
**不能推出的**：不能说明事件一定没送达（`CGEventPostToPid` 无投递确认），也不能说明"所有激活伪造组合都失败"——翻 Y 组合未测，真实 `CPSSetFrontProcessWithOptions` 置前也未测。


---

## 6. 可复现的分级实验计划

1. **低风险**：`CGEventPostToPid` + 字段 91/92 + `CGEventSetWindowLocation`（已完成，对 WeChat 无效）。
2. **中风险**：先 `CPSSetFrontProcessWithOptions(psn, windowID, noWindows|dontUnhide)`，立刻用 `CPSGetFrontProcess` 记录原前台，投递滚轮，再恢复原前台；全程用 AppleEvent/NSWorkspace 检查可见前台。
3. **高风险**：加上按 PID 的 `CGEventTap` 抑制 `kCPSNotifyNewFront` 等激活通知，并关闭后台光标更新（符号名尚未确定）。

每一步都必须：前后读 AX 行位置、记录前台 PID 与真实光标、失败即停。
⚠️ 第 2 步会真实改写窗口服务器的"前台进程"状态，可能被目标应用的完整性/风控感知——这大概率就是 WeChat 现在"一操作就要求登录"的原因。执行前需用户明确同意。

---

## 7. 证据分级

- **已验证（符号/字符串/API 探测直接命中）**：SynthesizedEvent 两条投递路径；MouseEventTarget 字段集；SyntheticAppFocusEnforcer 及其 SPI 名；`enforceActiveState` 内构造 AppKit-defined 事件并经 `send(to:)` 投递；`CPSSetFrontProcessWithOptions`、`CPSGetKeyFocusProcess`、`CGSSetConnectionProperty`（属性名 `SetsCursorInBackground` 由 XOR 0x80 还原）；真 `activateWithOptions:` 分支存在；AX 滚动级联类型；SCScreenshotManager/SCStream；私有 CoreGraphics/SkyLight 符号可用性；socket 拒绝未授权 peer。
- **推断（代码结构/字段组合）**：事件字段 0x5b/0x5c 与 `CGEventSetWindowLocation` 的调用顺序与 Y 翻转条件（反汇编已见完整构造序列，触发条件未完全恢复）；`noWindows|dontUnhide` 是否为实际选项组合；虚拟光标与真实光标的配合方式；合成激活 vs 真激活的选择策略。
- **未知**：`releaseKeyFocus` 的底层符号；事件 tap 具体抑制哪些事件类型；`0x100` option flag 语义；"App 以为活跃"对 Qt 应用（微信）是否同样生效；WeChat 是否检测到合成激活后再要求登录。

---

## 8. 附：本机复现脚本

- `/tmp/pid_scroll.c` — 定向投递实验（mode 0 = 仅全局点；mode 1 = 加窗口号字段与窗口内坐标）。
- `/tmp/winloc_test.sh` — 前后状态对比与前台/光标守卫。
- `/tmp/ax_scroll_actions_probe.py` — 从列表中心命中元素向上找滚动能力。
- `/tmp/spi_probe.c`、`/tmp/spi2.c` — 私有符号可用性探测。

---

## 9. 观察真实 Codex CUA 操作备忘录（2026-10-29 16:42，已执行）

方式：`codex exec --skip-git-repo-check -C /tmp --ephemeral "<prompt>"`（CLI 0.165.0，model gpt-6-astra），由它自己通过 `node_repl` + `@oai/sky` 调 Computer Use。旁路只读监控 `/tmp/cua_monitor2.py` 每 50ms 采样前台 App、前台 PID、layer-0 顶层窗口属主、Notes 窗口是否在屏。

任务：打开备忘录第一条笔记 → 正文向下滚动一页 → 再读状态。约束：不新建/删除/修改文字。

**Codex 的执行**（其自述，与 AX 状态一致）：

| 步骤 | 调用 | 结果 |
|---|---|---|
| 1 | `get_app_state({app:"com.apple.Notes"})` | 读到界面 |
| 2 | `click({app:"com.apple.Notes", element_index:39})` | 选中第一条笔记 |
| 3 | `scroll({app:"com.apple.Notes", element_index:517, direction:"down", pages:1})` | 滚动一页 |
| 4 | `get_app_state(...)` | AX 滚动条 519 / 指示器 520 由 `0 → 1`，到底部 |

**旁路实测**：
- 监控全程仅 1 条记录（3 分钟内前台/顶层窗口**零变化**）：前台始终 Chrome（PID 1522），顶层窗口始终属于 Chrome，Notes 从未置前、也未被抬起。
- 事后直接读 Notes AX：存在 `AXScrollBar`，其 `AXValue` = 1.0（滚到底），另一条 0.0。

**这条观察说明什么**：

1. Codex CUA **确实能在完全不激活窗口的情况下点击并滚动一个后台 App**——用户记忆成立。
2. 但它走的极可能是 **AX 滚动路径**（`element_index` 指向的滚动区/滚动条），备忘录暴露了 `AXScrollBar`，所以根本不需要合成鼠标滚轮，也就不需要伪造焦点。
3. 这与微信的处境不同：微信 `session_list` 整条祖先链**没有任何滚动动作、滚动条或可写滚动值**，只能退化成合成滚轮，而合成滚轮在后台需要焦点语义。

=> "ChatGPT 能后台操作" 与 "ChatGPT 能在后台滚动微信" 是两件事。前者已实测成立（AX 路径）；后者仍未被任何证据支持。
