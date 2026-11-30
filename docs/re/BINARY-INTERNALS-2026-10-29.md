# Codex Computer Use 原生组件静态逆向：后台操作的真实 API 与边界

日期：2026-10-29；方式：**离线、只读静态分析，不运行目标程序**。

## 0. 结论先行

这份样本的后台操作不是单纯的 AXPress，也不是“把普通鼠标点击发到当前前台窗口”。它包含下列可直接定位的组合：

1. **按 PID 投递 Quartz 事件**：`SynthesizedEvent.send(to:) → CGEventAPI.postToPid → CGEventPostToPid`。另有 `CGEventPost(cgSessionEventTap, …)` 全局路线，因此不能把所有事件都描述成后台定向投递。
2. **把事件绑定到目标窗口并设置窗口局部坐标**：事件整数字段 `0x5b/0x5c` 填窗口 ID；设置全局位置后做窗口原点平移、可选 Y 翻转，再调用私有 `CGEventSetWindowLocation`。
3. **维护“应用认为自己有焦点”与实际激活状态的区别**：`SyntheticAppFocusEnforcer` 合成 AppKit `otherEvent`、转换为 CGEvent，并按 PID 投递。存在 `clickEventTap`、`activationEventTap`、`activationEventSuppression`，也存在真正的 `activateWithOptions:` 分支，不能承诺绝不抢焦点。
4. **WindowServer 私有支持不是猜测**：复现 SoftLink 的 salted SipHash 后确认 `_CGSSetConnectionProperty`、`_CPSSetFrontProcessWithOptions`、`_CPSGetKeyFocusProcess`、`_CGSGetWindowBounds` 等候选哈希。`setCursorUpdatesFromBackground` 解码得到属性 **`SetsCursorInBackground`**，并调用连接属性设置函数。注意它是修改调用方连接的能力，不等于任意修改目标应用的权限。
5. **后台观察与后台输入是两套能力**：同时存在 ScreenCaptureKit 截图、窗口枚举/AX 映射，以及真正调用到的 SkyLight 窗口图像抓取路线。锁屏 Guardian / Authorization 插件则是独立的授权与生命周期分支，不是上述后台事件路线的必要同义词。

**最准确的概括**：样本具备“目标 PID + 目标窗口 ID + 双坐标事件 + 合成焦点维护 + 私有 WindowServer 支持”的后台交互机制；实际选路、目标应用是否接收以及何时必须真正激活，仍受应用、窗口、会话、授权和运行状态影响。

### 证据分级

- **A：直接静态证据**：导入/符号、反汇编参数、数据解码、哈希精确匹配及初始化表顺序。
- **B：有依据的推断**：结构/字段名称和相邻控制流支持，但未完整恢复所有调用条件。
- **C：未验证**：某机器上是否执行、是否获得 TCC、是否成功投递、隐藏窗口是否持续渲染、是否可跨会话等。

全文 VA 均为未加 ASLR slide 的 Mach-O 虚拟地址；除特别注明，地址属于主服务。文件偏移与 VA 分开标注，不能直接混用。插件 VA 从较小数值开始，不适用主服务的 `0x100000000` 基址。

## 1. 样本与边界

分析宿主环境为 macOS 27.2 arm64。上游提供宿主为 ChatGPT 安装目录中的 Codex Computer Use 组件；宿主版本背景为 `26.1013.31256` / `com.openai.codex`，本报告的散列和地址绑定于**拷贝的嵌套原生组件**，不以宿主名称推断能力。

主服务 plist 的直接证据：

```text
CFBundleIdentifier = com.openai.sky.CUAService
CFBundleExecutable = SkyComputerUseService
CFBundleShortVersionString = 26.1013.1001501
CFBundleVersion = 1001501
LSUIElement = true
LSMinimumSystemVersion = 14.4
DTSDKName = macosx26.1
```

`LSUIElement=true` 是后台 agent/UI 展示属性，**不等于有权后台注入，也不保证不会激活别的应用**。

| 组件 | 字节数 | SHA-256 |
|---|---:|---|
| [SkyComputerUseService](</tmp/re-cua/Codex Computer Use.app/Contents/MacOS/SkyComputerUseService>) | 24,934,560 | `f21c31c0ee5df419dbd165bf76ebd65c64d864c6fec5b6c6c3a23c42ff3d2e13` |
| [SkyComputerUseClient](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/MacOS/SkyComputerUseClient>) | 15,502,928 | `4861d29eb73f6f71a5a82dc94fc7c696d34e8cd6493f1932f6ba7b51f6448cf5` |
| [CUALockScreenGuardian](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/CUALockScreenGuardian.app/Contents/MacOS/CUALockScreenGuardian>) | 24,564,800 | `0ce9bb0dfee068b526629c43565f48a0ce0a90e348ebfe14165dc97f796dc3fe` |
| [Codex Computer Use Installer](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/Codex Computer Use Installer.app/Contents/MacOS/Codex Computer Use Installer>) | 90,480 | `61d6db646e40d6d2668b5e73e4d38f1233c89ff70abac2198ff9ac07ff35a0c0` |
| [Authorization 插件](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/Codex Computer Use Installer.app/Contents/Resources/CodexComputerUseAuthorizationPlugin.bundle/Contents/MacOS/CodexComputerUseAuthorizationPlugin>) | 67,872 | `88e1357c13200210e49f219929146db3fadfb4428b7ab04b3693635ec3fcf16f` |

散列原始清单：[manifest.json](</tmp/re-cua/evidence/manifest.json>)。还发现 installer resource 中的 `CodexComputerUseAuthorizationPluginInstallerTool`，只检查了其静态字符串，**未把它的内容等同于已安装状态**。

本次没有：启动目标二进制、安装授权插件、改系统授权数据库、修改系统应用、运行网络请求、请求额外权限。仓库内仅新增本报告；其他中间证据留在 `/tmp/re-cua`，临时目录可能清理，重要结果已抄录于本文。

## 2. 为什么仅看 imports 会漏掉核心 API

### 2.1 SoftLink 不是普通明文 dlsym 包装

`nm -u` 可见 AX、CGWindow、ScreenCaptureKit、NSXPC、Security、`dlopen/dlsym` 等，但不能凭没有 `CGEventPostToPid` / SkyLight 明文导入就判断未使用。

直接符号包括：

```text
0x10024ee40 SoftLink.lookUpSymbolPointer(images:symbols:salt:)
0x10024ef34 SoftLink.lookUpBatchSymbolPointers(images:symbolRequests:salt:)
0x10024f274 SoftLink.symbolRequestsByHash
0x10024fc38 SoftLink.lookUpSymbols(image:symbols:salt:)
```

在 `0x10024d77c..0x10024dafc` 的 hash 实现上恢复了 SipHash-2-4 型轮函数；初始四个 64-bit word 位于 `0x101107060`：

```text
7469686173716475 6b617f6d656e6665 6b7f62616d677361 7b6b696e727e6c7b
```

输入为 **`symbol UTF-8 bytes || ASCII salt`**。不是 salt 前缀，也不能统一假设盐长度 127。每个 API 组的盐不同，观察到多个 124–128 字符左右的组。哈希对常同时覆盖带/不带 Mach-O 前导下划线的名字。

CGEvent 组盐：

```text
88211443ab4e2bf9217654b7ef484c605cf8de0d88652919d5b39c162233e71633fb5d38b1cff92a66e563732aba04b7c252faa1694c2579c90a93219177bf9
```

WindowServer / CPS 组盐：

```text
68f7b18bbe2b3aad1a2e519d6de820ed4fbe0cb9a24f21aed2661e6341c4d876383de7c95bfad19da674b3cd25e275eebb4e7f42337b5e27ba38ec7856c9b5b9
```

### 2.2 精确匹配结果

| 名字（按参与哈希的拼写） | 64-bit hash | 主服务文件偏移 |
|---|---|---|
| `CGEventPost` | `ad5e6a90ab40770c` | `0x14d13e0` |
| `_CGEventPost` | `219887e4f0685e47` | `0x14d13d8` |
| `CGEventPostToPid` | `cb78849bc36c2c2d` | `0x14d1418` |
| `_CGEventPostToPid` | `de4a1c671be61354` | `0x14d1410` |
| `_CGSGetWindowBounds` | `8b24fa2aaf1c880d` | `0x14d17e0` |
| `_CGSGetScreenRectForWindow` | `d55a5c1a24b52202` | `0x14d1818` |
| `_CGEventSetWindowLocation` | `d66976a77d429e5e` | `0x14d1850` |
| `_CPSGetKeyFocusProcess` | `b75b159886d60e45` | `0x14d1888` |
| `_CPSSetFrontProcessWithOptions` | `96d760eafe9410e5` | `0x14d18f8` |
| `__CPSSetFrontProcessWithOptions` | `9e51fd1e17934f9d` | `0x14d1900` |
| `_CGSSetConnectionProperty` | `be32f63adc7e1f90` | `0x14d1930` |
| `_CPSModifyConnectionNotifications` | `b3a51dd6dd5df966` | `0x14d1968` |
| `_CGSSetWindowLevel` | `5271abe558f7660e` | `0x14d19a0` |

另外确认 `_CGSRegisterConnectionNotifyProc`、`_CGSRemoveConnectionNotifyProc`、`_CGSRequestNotificationsForWindows`，以及另一组盐下的 `_SLSHWCaptureWindowListInRect`、`SLSMainConnectionID`、`SLSDisableUpdate`、`SLSReenableUpdate`。双下划线匹配是原始符号命名/前导下划线候选，不代表调用两次不同接口。

证据：[CGEvent 匹配](</tmp/re-cua/hash-matches.txt>)、[AX/私有匹配](</tmp/re-cua/private-hash-matches.txt>)、[扩展匹配](</tmp/re-cua/extra-hash-matches.txt>)、[恢复脚本](</tmp/re-cua/decode_hash.py>)、[hash 反汇编](</tmp/re-cua/soft-hash.asm>)。

**限制**：哈希匹配证明程序带有对该符号的查找请求。加上初始化表和调用槽位才可把它与某 wrapper 关联；即便如此，也不是“本机运行时一定解析成功”的证明。

## 3. 事件投递：真正的后台路径是什么

### 3.1 按 PID 的路线（A）

```text
0x10075ad0c SynthesizedEvent.send(to: Int32)
    → timestamp 更新
    → 0x10025ec14 CGEventAPI.postToPid
    → SoftLink 解析后的 CGEventPostToPid
```

`postToPid` 的符号身份不是根据 wrapper 名字猜测：其 CGEvent 初始化表的 hash 对同时命中 `CGEventPostToPid` 和 `_CGEventPostToPid`。这是“不必先把目标设为 frontmost 就能向该进程事件流投递”的关键 API。

但“投递”与“应用真的执行该动作”不同。接收方可能要求真实 key window、特定 hit test、焦点状态，或忽略非活跃输入；这也解释了焦点合成器与窗口字段的存在。

### 3.2 全局路线仍然存在（A）

`SynthesizedEvent.send(delay:)` 中：

```asm
0x10075c044 ... timestamp 设置
0x10075c054 mov w1, #0x1
0x10075c058 bl  0x10025ec08   ; CGEventAPI.post
...
0x10075c354 bl  0x10025ec08
```

`tap=1` 对应 `cgSessionEventTap`。另一个 `0x10022ddec` 调用点同样走 `post`。所以正确结论是**有全局/定向两条路线**，不是“所有鼠标键盘都只发到目标 PID”。不能据此断言使用 `cghidEventTap`，因为已确认的参数恰为 session tap。

### 3.3 事件类型与 AX 的关系

符号/哈希同时包含 keyboard event、Unicode string、flags、integer fields、mouse/scroll 合成，以及 `CGEventTapCreate`、`CGEventTapCreateForPid`、`CGEventTapEnable`、`CGEventTapIsEnabled`。主服务也正常导入 `AXUIElementPerformAction`。这表示语义 AX 操作与低层事件合成都在能力集中；不是二选一。

尚未完整恢复每一种 click/drag/type/shortcut 的所有 fallback 优先级，也未证明 event-tap callback 对每类事件的具体丢弃/改写规则。

证据：[事件反汇编](</tmp/re-cua/events.asm>)、[CGEvent 初始化](</tmp/re-cua/cg-init.asm>)、[SynthesizedEvent 符号](</tmp/re-cua/focused-symbols-3.txt>)。

## 4. 窗口映射和坐标：为什么只指定 PID 不够

### 4.1 AX 元素、窗口 ID、WindowServer 的接合（A/B）

```text
0x10025cbf4 AccessibilitySPI.getWindowID(AXUIElementRef, identifier: UInt32*)
0x100700d18 AXUIElementRef.windowID.getter
0x100733934 WindowUIElementProtocol.windowID.getter
0x1002624a8 CGWindow.allWindows(...)
0x1002737c8 WindowServerSPI.getWindowBounds
0x1002737d4 WindowServerSPI.getScreenRect
```

`_AXUIElementGetWindow` hash `2ae2542361dbb797` 位于文件 `0x14d0910`；其双下划线候选为 `764572353b498615`（`0x14d0918`）。对应盐：

```text
133b8ea6f76e93f7c601c5c531dd148f50f8b9c5c57506dd3fffe70b0dd305fb45e169843272ee9440ecc168f9aacf1d2231b2998f4f87c6f292d7e6e195c3
```

另有 `ComputerUseAppController.windows : [UInt32 : WindowUIElementProtocol]`、`orderedWindows()`、`ComputerUsePIPWindowLookup.window(pid:windowID:frame:title:candidates:)`。因此窗口 ID 既用于事件目标，也用于 AX、截图、PIP 的关联。字典/lookup 的存在是 A；所有歧义窗口最终选取规则尚为 B，不能假设标题永远唯一。

### 4.2 Scroll 构造器的双坐标证据（A）

在 `0x10075b638..0x10075b71c`：

1. 通过 `CGEventSetLocation` 放入屏幕/全局点。
2. `CGEventSetIntegerValueField` 依次写入 `0x5b` 和 `0x5c`，值来自目标 window ID。
3. 对点施加负窗口 bounds 的 `minX/minY` 平移。
4. 一个分支进一步计算 `localY = bounds.height - localY`。
5. 调用 `0x10027384c WindowServerSPI.setWindowLocation`，其请求 hash 对应 `CGEventSetWindowLocation`。

简化表示（**仅表示这个已确认的构造路径**）：

```text
globalPoint = 输入点
windowPoint = globalPoint - windowBounds.origin
if 该路径要求翻转: windowPoint.y = windowBounds.height - windowPoint.y
CGEventSetLocation(event, globalPoint)
CGEventSetIntegerValueField(event, 0x5b, windowID)
CGEventSetIntegerValueField(event, 0x5c, windowID)
CGEventSetWindowLocation(event, windowPoint)
```

两个整数是观察到的 field ID。即使 SDK 中能找到相近枚举名，也不应越过证据把本报告的所有 field 解释推广到每种事件。

### 4.3 截图坐标并不天然等于输入坐标（C）

窗口 bounds、裁剪 rect、Retina content scale、阴影、display 原点、图像 resize 都可能参与映射。当前已证明上述 global→window 转换，但**没有完整恢复从模型看到的缩放截图像素到 globalPoint 的端到端公式**。复刻时不能简单套用 `pixel/2 + window.origin`；多显示器负坐标、不同缩放、菜单/子窗口、窗口移动都需要分别验证。

证据：[窗口/AX 符号](</tmp/re-cua/focused-symbols-5.txt>)、[事件坐标片段](</tmp/re-cua/events.asm#L588-L645>)。

## 5. 激活与焦点：合成的“活跃”不等于 WindowServer frontmost

### 5.1 状态分离与合成事件（A）

```text
SyntheticAppFocusEnforcer.State.applicationBelievesItHasFocus
SyntheticAppFocusEnforcer.State.applicationIsActive
SyntheticAppFocusEnforcer.State.applicationBelievesItIsActive
clickEventTap / activationEventTap / activationEventSuppression

0x1007479fc enforceActiveState(for:)
0x1007482a8 safelyEnforceActiveState(for:) async
0x10074c2d4 deactivateFocusEnforcer()
```

`enforceActiveState` 内可解码 ObjC selector：

```text
otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:
CGEvent
```

随后在 `0x100747e24` 调用按 PID 的 `send(to:)`。selector 槽 `0x1014badd0` 的 chained pointer 原始值为 `0x100000012f061d`，指向 `0x1012f061d` 字符串；`.CGEvent` selector 槽 `0x1014ba548` 指向 `0x1012ec2e8`。

`SynthesizedEvent.notifyAppDeactivated` 在 `0x10075aeac`，可见 event type `0xd`、subtype `0x2`。这不是 AX focus 属性的同义替代，而是给目标进程制造其事件系统能理解的状态通知。不能仅按函数名断言它改变了系统真实前台应用。

### 5.2 真激活路径确实存在（A），选择策略未完全恢复（B/C）

在合成焦点相关 async 控制流内，selector 槽 `0x1014ba398` 解码为 `activateWithOptions:`。例如：

```asm
0x100748c64 ldr x1, [x8, #0x398] ; activateWithOptions:
0x100748c68 mov x0, x20
0x100748c6c mov x2, #0x0         ; options=0
0x100748c70 bl  _objc_msgSend
0x100748c74 tbz w0, #0, ...      ; 检查返回值
```

`0x100749ba0` 附近还有同类分支。`options=0` 仍然是显式调用激活接口，不等于“禁止激活”；只是没有附加该 option bit 集。

另外 `ComputerUseIPCSenderContext.foregroundOnly` 是真实字段，相关默认初始化符号在 `0x1000183a0`。这支持系统区分不同调用上下文，但本报告**没有证明 foregroundOnly 与每个 action 的完整对应条件**，也不能把 analytics 中的 `background_allowed` 字符串误认成事件后端的确定开关。

### 5.3 私有 CPS 进程操作（A）

初始化器 `0x100272c04` 将 13 组 symbol request 按序与 `0x1014d3948 + 8*i` 输出槽关联。相关对应：

| i | 请求对象 VA | 输出槽 VA | 匹配/使用 |
|---:|---|---|---|
| 6 | `0x1014d1830` | `0x1014d3978` | `CGEventSetWindowLocation` |
| 7 | `0x1014d1868` | `0x1014d3980` | `CPSGetKeyFocusProcess` |
| 9 | `0x1014d18d8` | `0x1014d3990` | `CPSSetFrontProcessWithOptions` |
| 10 | `0x1014d1910` | `0x1014d3998` | `CGSSetConnectionProperty` |

`ApplicationRegistrySPI.setFrontProcess` 在 `0x100274470`，尾调用槽 `0x1014d3990`。`getKeyFocusProcess` 在 `0x1002743bc`，尾调用槽 `0x1014d3980`。因此这里识别的是 **CPS 家族，不是未经证实的 SLPS 猜名**。

`NSRunningApplication.setFrontProcess(windowID:options:)` 在 `0x1007820b4`，先通过 `GetProcessForPID` 获得 PSN，再在 `0x100782124` 调用上述 wrapper。另一个调用点 `0x10078207c` 明确传 `windowID=0, options=0x100`。此处只记录数值，**没有独立证明 `0x100` 的私有 flag 语义**。

`releaseKeyFocus` wrapper（`0x10027441c`）存在，但本次尚未匹配其底层 symbol hash，不以其名称编造具体私有 C API。

### 5.4 `SetsCursorInBackground`：被 XOR 隐藏的属性名（A）

`0x100273924 WindowServerSPI.setCursorUpdatesFromBackground(Bool)` 的关键行为：

- 使用连接获取函数槽 `0x1014d3948` 得到连接值。
- 将 Bool 桥接为对象。
- 从静态对象 `0x1014d2ea8` 取 22 字节；payload 从对象 `+0x20` 开始。
- 对每字节 XOR `0x80`，还原 **`SetsCursorInBackground`**。
- 从槽 `0x1014d3998` 取函数指针；在 `0x100273a58` 调用，参数寄存器为 `x0=connection, x1=connection, x2=property, x3=boolObject`。

这与 hash 匹配出的 `_CGSSetConnectionProperty` 精确吻合。它不是 `CGWarpMouseCursorPosition` 的另一名字，也不是 TCC 绕过能力。全量直接 `bl 0x100273924` 搜索没有命中，可能有内联/间接调用或未使用路径；因此**确认 wrapper 的实现，但未确认业务入口必然调用它**。

证据：[焦点反汇编](</tmp/re-cua/focus.asm>)、[标注的核心反汇编](</tmp/re-cua/annotated-critical.asm#L1521-L1621>)、[WindowServer 初始化及 wrappers](</tmp/re-cua/window-spi.asm>)、[activation selector 恢复结果](</tmp/re-cua/capture-activation-selectors-v2.txt>)。

## 6. 截图：公开 ScreenCaptureKit 与私有 SkyLight 并存

### 6.1 ScreenCaptureKit（A）

导入类：`SCContentFilter`、`SCShareableContent`、`SCDisplay`、`SCWindow`、`SCStream`、`SCStreamConfiguration`、`SCScreenshotManager`。

反汇编中恢复到实际 selector 使用点：

```text
initWithDisplay:excludingWindows:
initWithDisplay:includingWindows:
setSourceRect:
setShowsCursor:
setWidth:
setHeight:
captureImageWithFilter:configuration:completionHandler:
```

例如 `0x100262118` 装载 `captureImageWithFilter:configuration:completionHandler:` selector，随后的 ObjC 调用传入 filter/config/completion block。其余多个 screenshot 路径也有相同调用，不能仅因有 `SCStream` 类就将全部截图认作持续流。

此次没有确认 `initWithDesktopIndependentWindow:` 的调用。不能从常见实现模式反推本样本必然使用它。

### 6.2 SkyLight 并非只有未使用名字（A）

```text
0x100f30bb4 ScreenshotImplementation.captureScreenshotWithSkyLight(windowIDs:rect:)
    b 0x100f30dc8
    ...
0x100f31004  调用 WindowServerCaptureOptions.ignoreGlobalClipShape
0x100f3102c  bl 0x100273b14
0x100273b14  WindowServerSPI.captureWindowImagesInRect(...)
```

SoftLink 数据中 `_SLSHWCaptureWindowListInRect` / 双下划线候选位于文件 `0x14d29c8/0x14d29d0`，与窗口抓取实现一致；还有 `SLSMainConnectionID`、更新暂停/恢复的符号请求。**没有 SkyLight 的 LC_LOAD_DYLIB 不构成未使用 SkyLight 的证据。**

`captureScreenshotBuffer`（`0x100f32028`）的参数还包括 `includedWindowIDs`、`cropToFirstWindow`、`imageSize`、`shouldBeOpaque`、`includeWindowShadow`；这些会影响截图与输入位置的对应。

### 6.3 不能由静态能力推出的效果（C）

“能指定窗口抓图”不自动推出：最小化窗口、完全离屏窗口、别的 Space、锁定会话、受保护内容都能取得有效的新帧。也没有证明私有抓图绕过屏幕录制授权。真实 OS 版本是否提供对应私有 symbol、解析失败时的分支、不同窗口状态下返回何种图像，都需要授权后的动态实验。

证据：[截图符号](</tmp/re-cua/remaining-symbols.txt#L187-L193>)、[实际 SkyLight 调用](</tmp/re-cua/screenshot-ax.asm#L180-L196>)、[恢复的 capture selector](</tmp/re-cua/capture-activation-selectors-v2.txt#L344-L360>)。

## 7. IPC 和身份：Client 不是直接操控 WindowServer 的全部故事

### 7.1 结构（A/B）

客户端符号：

```text
0x10002e238 sendRequest
0x10002ef30 sendRequestToRunningService
0x100030f14 appleEventClass getter
0x10003101c bootstrap event ID getter
0x1000310a0 bootstrap noReply event ID getter
```

静态错误字符串形成较清晰的握手图：

```text
Apple event 启动/引导
  → Mach bootstrap rendezvous/port
  → bootstrap response 携带 XPC endpoint
  → NSXPC 请求/应答
```

直接字符串包括：

```text
Could not get XPC bootstrap mach port from Apple event
Could not get sender PID from Apple event
Computer Use bootstrap response came from an unexpected process.
Computer Use bootstrap response has no XPC endpoint.
```

因此启动引导与请求通道是不同层；不能描述为“只发一个普通 Apple Event 就能无授权控制服务”。本次未解码这些 Apple Event 的具体 fourcc 常量，也未完整恢复 bootstrap 消息 schema。

### 7.2 授权不是只看一个 team plist（A/B）

主服务直接导入：

```text
SecCodeCopyGuestWithAttributes / SecCodeCopySigningInformation
SecTaskCreateWithAuditToken
xpc_dictionary_get_audit_token / audit_token_to_pid
proc_pidinfo / proc_pidpath
kSecCodeInfoIdentifier / kSecCodeInfoTeamIdentifier
```

结构和日志含 `ComputerUseIPCSenderAuthorization`、`senderContextResolver`、`parentIdentity`、`responsibleIdentity`、`senderAncestorIdentities`、`untrusted_parent`、`senderProcessNotAuthenticated` 等。

客户端 [Parent code requirement](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/Resources/SkyComputerUseClient_Parent.coderequirement>) 与 Guardian 的 [Parent code requirement](</tmp/re-cua/Codex Computer Use.app/Contents/SharedSupport/CUALockScreenGuardian.app/Contents/Resources/CUALockScreenGuardian_Parent.coderequirement>) 内容都是：

```xml
<dict><key>team-identifier</key><string>2DC432GLL2</string></dict>
```

这只能说明资源层的一项父进程约束。运行时还明显存在身份检查基础设施；**不能据这个 plist 推出“任意同 team 程序都可发送所有请求”**，也不能在没有恢复判定函数前给出完整 allowlist。

服务启动签名 `0x1001874e8 ComputerUseIPCServer.start(...)` 包含 `ensureApplicationHasPermissions`、`prepareForAuthenticatedRequest`、`remoteHostedPIPEndpoint`、`onCodexTurnEnded`、`shouldTerminateWhenNoClientsRemain` callbacks。表明权限准备、会话结束和 PIP endpoint 在服务层组织，但这些回调的具体准入逻辑未全部恢复。

证据：[客户端 IPC 符号](</tmp/re-cua/client-demangled.txt.ipc>)、[服务端 IPC 符号](</tmp/re-cua/service-demangled.txt.ipc>)、[服务 imports](</tmp/re-cua/evidence/SkyComputerUseService/imports.txt>)。

## 8. Guardian、安装器与锁屏授权插件

这条路线必须与“后台点击”分开解释。

### 8.1 已证实的静态组成（A）

Guardian 的 bundle ID 为 `com.openai.sky.CUAService.guardian`，有独立 Mach bootstrap rendezvous 的错误字符串。服务存在：

```text
0x1001b1edc LockScreenLoginAuthorizationSocketServer.start()
0x1001b2c24 LockScreenLoginAuthorizationSocketServer.stop()
LockScreenLoginAuthorizationBroker
LockScreenLoginAuthorizationAttempt
```

插件连接 AF_UNIX 路径：

```text
/tmp/com.openai.sky.CUAService/LockScreenLoginAuthorization.sock
```

插件反汇编不仅出现 Security 字符串，而是直接调用：

```text
0x0d50 socket
0x0d9c connect
0x0e1c getsockopt
0x0e64 SecTaskCreateWithAuditToken
0x0e78 SecTaskCopySigningIdentifier
0x0e9c SecTaskCopyTeamIdentifier
0x0ec4 / 0x0edc CFEqual
0x0ee0 / 0x0ee4 失败分支
0x0f10 read
```

与静态期望 signing ID `com.openai.sky.CUAService` 和 team ID `2DC432GLL2` 相结合，说明客户端不只是盲信 socket 文件名，而有 peer 身份比较。`read` 后比较前五字节的常量组合为 `ALLOW`，再进入结果处理。这里确认“插件与服务沟通决策”，不将它解释为一般性密码/TCC 绕过。

### 8.2 安装辅助工具的声明（A：字符串；C：实际安装）

辅助工具静态字符串包含：

```text
CodexComputerUseAuthorizationPlugin:allow
com.openai.sky.CUAService.AuthorizationPlugin.remote
system.login.screensaver
evaluate-mechanisms
use-login-window-ui
AuthorizationRightGet
AuthorizationRightSet
/Library/Security/SecurityAgentPlugins/CodexComputerUseAuthorizationPlugin.bundle
/Library/Application Support/CodexComputerUseAuthorizationPlugin
latest-backup-manifest.plist
OK: Installed. Lock the Mac during an active Computer Use turn to exercise the authorization branch.
```

可合理推断它具备安装/备份/修改某些 Authorization rights 的设计。**本次没有执行工具、没有查证系统实际安装位置，也没有读写授权数据库；不能断言本机已启用这条分支。**

此机制处理的是锁屏相关 SecurityAgent/authorization 流程；不能据此推导对 Accessibility、Screen Recording 或任意安全 UI 的豁免。主服务还包含“Computer use actions are not allowed for system security process”字符串，至少说明存在安全进程限制的设计，具体覆盖范围未完整验证。

证据：[插件反汇编](</tmp/re-cua/plugin.asm#L213-L293>)、[辅助安装器字符串](</tmp/re-cua/installer-tool-strings.txt>)。

## 9. 签名、entitlements、TCC 与可检测性

### 9.1 签名/entitlement 观察（A）

五个主要组件的签名输出均显示 OpenAI Developer ID、TeamIdentifier `2DC432GLL2` 和 hardened runtime `flags=0x10000(runtime)`。这是签名元数据读取；不冒充运行时 Gatekeeper/信任评估结果。

主服务 entitlement：

```text
com.apple.application-identifier = 2DC432GLL2.com.openai.sky.CUAService
com.apple.developer.team-identifier = 2DC432GLL2
com.apple.security.application-groups = [2DC432GLL2.com.openai.sky.CUAService]
com.apple.security.automation.apple-events = true
com.apple.security.personal-information.addressbook = true
com.apple.security.personal-information.calendars = true
keychain-access-groups = [2DC432GLL2.*]
```

客户端为 app identifier/team/group/keychain 四类；安装器 XML 是空 dict；Guardian 和插件本次输出未显示 entitlement XML。没有看到可据此宣称免用户授权的 Accessibility/ScreenCapture 特权 entitlement；主服务也未显示 App Sandbox entitlement。

**未沙盒化 ≠ 无 TCC；Apple Events entitlement ≠ 所有目标默认允许；私有 API ≠ 绕过授权。**

### 9.2 权限检查存在（A），当前授权状态未知（C）

主服务导入 `_AXIsProcessTrusted`、`_CGPreflightScreenCaptureAccess`、`_CGRequestScreenCaptureAccess`，另有服务权限准备 callback。没有读取用户的 TCC 数据库，也没有诱发授权弹窗。因此本报告不宣称这台机器已授予/拒绝哪些权限，不判断实际归因到 host/client/service 的结果。

### 9.3 防守/诊断侧可观测点

| 观察面 | 静态依据 | 不应过度解释 |
|---|---|---|
| 进程/签名 | service/client/guardian ID、team、散列 | 更新会改变散列；bundle 名称可被复制，需验签 |
| IPC | XPC bootstrap、audit token、Unix socket | 有路径不等于正在服务，也不等于来者可信 |
| 系统安装痕迹 | SecurityAgentPlugins 目标、辅助工具备份目录 | 包内字符串不能证明本机已安装 |
| 权限交互 | AX trust、屏幕录制 preflight/request、Apple Events entitlement | 静态导入不能证明成功授权或绕过 |
| 窗口/事件 | PID post、窗口字段、event tap、CPS/CGS 入口 | 不保证全局 event tap 能看到所有 PID 定向事件 |
| 行为不一致 | 目标程序“相信活跃”与系统 frontmost 可能分离 | 是有依据的动态检测假设，不是本次实测结论 |

若以后做获授权的动态验证，应同时记录真实 frontmost PID、目标窗口/key window、目标应用收到的事件、WindowServer/AX 状态和事件来源字段，并区分全局/按 PID 投递。不能把“屏幕没移动鼠标”当成“无可检测行为”，也不能仅靠 raw imports 扫描识别这份实现。

证据：[签名与 plist 汇总](</tmp/re-cua/security-summary.txt#L39-L105>)、[权限与安全导入](</tmp/re-cua/evidence/SkyComputerUseService/imports.txt>)。

## 10. 复核命令、最小重现与遗留问题

### 10.1 本次静态采集命令形式

```bash
BIN='/tmp/re-cua/Codex Computer Use.app/Contents/MacOS/SkyComputerUseService'
/usr/bin/nm -u "$BIN"
/usr/bin/nm -nm "$BIN" | /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-demangle
/usr/bin/otool -L "$BIN"
/usr/bin/otool -l "$BIN"
/usr/bin/otool -oV "$BIN"
/usr/bin/otool -tvV "$BIN"
/usr/bin/strings -a -t x "$BIN"
/usr/bin/codesign -d --entitlements :- -vv "$BIN"
```

这些命令仅解析文件，没有运行目标。系统工具的具体输出格式可能随版本改变；`codesign` 对 `:-` 给出 deprecated warning，不是目标签名错误。部分 `otool` ObjC 引用显示 `bad class ref`，本报告相应 selector 是按 chained pointer 数据恢复，不是把错误文本当成真实类名。

### 10.2 哈希核验核心（独立于目标执行）

以下代码展示算法，可与上表的盐/名字一起复核。初始 state 是样本恢复值，不是随机选的 SipHash key。

```python
M = (1 << 64) - 1
INITIAL = [0x7469686173716475, 0x6b617f6d656e6665,
           0x6b7f62616d677361, 0x7b6b696e727e6c7b]
def rol(x, n):
    return ((x << n) | (x >> (64-n))) & M
def rnd(v):
    a,b,c,d = v
    a=(a+b)&M; b=rol(b,13)^a; a=rol(a,32)
    c=(c+d)&M; d=rol(d,16)^c
    a=(a+d)&M; d=rol(d,21)^a
    c=(c+b)&M; b=rol(b,17)^c; c=rol(c,32)
    return [a,b,c,d]
def symbol_hash(name, salt):
    s = name.encode() + salt.encode()
    v = INITIAL[:]
    for i in range(0, len(s)//8*8, 8):
        q=int.from_bytes(s[i:i+8], 'little')
        v[3]^=q; v=rnd(rnd(v)); v[0]^=q
    q=int.from_bytes(s[len(s)//8*8:], 'little') | ((len(s)&255)<<56)
    v[3]^=q; v=rnd(rnd(v)); v[0]^=q; v[2]^=255
    for _ in range(4): v=rnd(v)
    return v[0]^v[1]^v[2]^v[3]
# 把计算结果编码为 little-endian 8 bytes，再与 Mach-O 数据比对。
```

Cursor 属性的可复核算法：解析 Mach-O `LC_SEGMENT_64` 进行 VA→file offset 换算，读取 `0x1014d2ea8 + 0x20` 起 22 字节，逐字节 XOR `0x80`；输出应为 `b'SetsCursorInBackground'`。

### 10.3 未解决的问题（必须保留）

1. 未完全恢复 action→foregroundOnly→synthetic focus→真实 activate 的所有分支；不得对所有 app、所有 action 承诺不置前。
2. 已证明 scroll 的双坐标设置，但没有完成截图缩放像素到事件坐标的全链路恢复。
3. 已证明 private symbol 请求和 wrapper，未证明本机运行时解析结果、调用频率或特定私有 flags 的语义。
4. 已证明 cursor property wrapper，但未定位确定的业务入口直接调用。
5. 未完整恢复 event-tap callbacks 的监听 mask、修改/丢弃规则及超时恢复行为。
6. 未完全恢复 IPC allowlist、fourcc、协议 payload 和 foreground-only 授权策略。
7. 未运行 Guardian/插件，未确认安装、授权 right 生效、锁屏行为、系统安全 UI 边界。
8. 未验证私有/公开截图路线如何按 OS/失败类型切换，及最小化、遮挡、受保护内容的实际输出。

这些缺口不改变主要发现：**后台能力的关键是 PID 定向 CGEvent、窗口 ID/局部坐标和 synthetic focus 的组合；真实激活与全局投递仍然存在；私有 WindowServer/SkyLight 使用不能只用 imports 是否明文出现来判断。**
