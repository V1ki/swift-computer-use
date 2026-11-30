# Codex / ChatGPT macOS Computer Use：JS 协议层与命令语义逆向

日期：2026-10-29。分析对象为本机 `/Applications/ChatGPT.app` 内的 `@oai/sky` 与 `@oai/cua`；应用版本 `26.1013.31256` 为任务给定事实，未另外运行应用验证。

## 0. 结论先行与证据边界

1. **已验证：JS 是按应用定向而不是按桌面全局坐标操作。** 动作携带 `app` 字符串；点击/滚动坐标的公开契约是 **app-window screenshot 内坐标**，也可用最新 AX 文本中的元素索引。没有传给该 mac 协议的 `windowId`、PID、`background`、`activate` 或 `nonActivating` 参数。
2. **已验证：主传输是 nativePipe 字节流上的长度前缀 JSON-RPC 2.0。** 默认地址为用户 Group Container 中的 `computeruse.sock`，帧为 `UInt32LE(UTF8字节数) + JSON UTF8`，上限 8 MiB，API 版本 `CodexComputerUseIPC-5`。不是本 JS 使用 stdin/stdout 作为主 native 协议，也不是本 JS 直接调用 XPC。
3. **已验证：滚动用页数而不是像素/行。** 默认 1 页，允许有限正小数；方向规范化为 `up/down/left/right`。上层 mac binding 甚至明确拒绝 `{pixels: ...}`。
4. **已验证：此处 policy 管授权、组织/安全拒绝、输入快照、审计元数据，不实现窗口激活策略。** 每次 app 动作先查询 policy、取得 approval，然后把 `app` 替换成服务返回的 `target.appPath`。观察 `get_app_state` 也走这条路径。
5. **无法确定：服务是否会激活/raise/聚焦窗口，以及什么动作能保证后台执行。** JS 不发 activate 不等于 native 服务不激活；`setValue`/AX secondary action 是值得在 native 层继续追踪的定向入口，但不能据此宣布“保证不抢前台”。两批 mtime 也不是两个历史版本，不能证明“旧版后台、新版激活”。

### 证据记法和分析约束

- 只读读取安装包，没有 import/执行目标 JS、启动服务、连接 socket、调用 GUI 自动化或下载工具。仓库仅新增本报告；分析副本在 `/tmp/cua-js-protocol-20261029`。
- **实际安装的 JS 是压缩成单行的 ESM，不是多行源码。** 因此安装包原件的准确行号大多是 `:1`；不能虚构诸如 `scroll.js:12` 的原件行号。报告提供原件链接、关键字及 `.d.ts` 的真实多行位置，并补充仅插入换行的临时阅读副本。临时副本不是执行产物，不承担长期证据保存职责；原件链接是权威定位。
- 下文“已验证”意指静态源码/类型契约可直接支持，不代表经过 GUI 行为实验。“推测”与“无法确定”单独标注。

## 1. 协议总览

```text
cua.getApp(name | path | bundleID)
  -> mac get_app_state({app, disableDiff:true})
  -> withComputerUsePolicy
       -> ComputerUseIPCAppPolicyRequest
       -> nodeRepl.createElicitation(用户/持久授权)
       -> app 被固定为 policy.target.appPath
  -> ComputerUseIPCAppGetSkyshotRequest
  -> bind_mac_app(computer, resolvedAppPath)

app.click / scroll / setValue / ...
  -> bind_mac_app 的命名/单位转换
  -> sky 的 snake_case 工具入口
  -> 每次重复 policy + approval
  -> MacComputerUseClient 的 camelCase 方法
  -> JSON-RPC method:"request" + requestType + request
  -> nativePipe -> native Computer Use 服务
```

证据：[create_tinysky_alt.js:1][tiny]（mac 分支调用 `get_app_state`，不是 `startApp`；阅读副本 [69–77 行][tinyfmt]）、[bind_mac_app.js:1][bind]、[create_client.js:1][create]、[computer-use-policy.js:1][policy]。

`create_client(options)` 的返回对象有 `target:"mac"` 与所有工具函数，传入 options 在该实现中未被使用；仅当 `process.env.SKY_ENABLE_AUDIO === "1"` 才暴露两项音频工具。`target:"mac"` 是平台 discriminator，**不是窗口目标或后台开关**。其 per-client `Set` 只用于 app-specific instructions 去重，不是窗口 lease。

## 2. 帧格式、连接、握手与响应

### 2.1 地址与连接生命周期

证据：[native-pipe.js:1][pipe]；完整阅读副本 [18–170 行][pipefmt]。

- 依赖 `globalThis.nodeRepl`，缺失时抛出 `Sky Computer Use requires the trusted nodeRepl runtime`。
- 调用 `nodeRepl.nativePipe.createConnection(path)`；连接要求 `.on/.off("data"|"error"|"close")`、`.write(Uint8Array)`、`.end()`，类型见 [native-pipe.d.ts:3–17][pipetype]。
- 路径优先级：去空白后的 `nodeRepl.env.SKY_CUA_SERVICE_NATIVE_PIPE_PATH`，否则 `~/Library/Group Containers/2DC432GLL2.com.openai.sky.CUAService/IPC/computeruse.sock`。
- **已验证**是面向本地 socket 路径的 nativePipe 接口；**推测**底层为 Unix-domain socket。JS 没有直接 `net.connect` 或 XPC API，不能仅凭接口断言 trusted host 内部具体使用的系统调用。
- 首轮 connect 总预算 250 ms；失败若为“不可用”类错误，则申请启动服务，再以 5000 ms 总预算重连；循环间隔 100 ms。
- 如有 `NODE_REPL_HOST_SERVICES_PIPE_PATH`，连接 host-services 管道（5 秒超时），发送下面同帧格式的请求，等 `id:0` 的 result/error，随后关闭该辅助连接：

```json
{"id":0,"jsonrpc":"2.0","method":"ensureService","params":{"service":"computer-use"}}
```

- 否则调用 `nodeRepl.launchServices.openApplication`：依次选择 `SKY_CUA_SERVICE_PATH` 的 applicationPath、存在的 `$CODEX_HOME/computer-use/Codex Computer Use.app`，最后 bundleIdentifier `com.openai.sky.CUAService`。**这是启动控制服务，不是激活用户目标应用的证据。** JS 未给 `openApplication` 添加前后台选项。
- 每次新连接先发 `ping`，其超时为剩余预算与 1000 ms 的较小值；要求返回 `serverApiVersion` 与请求版本严格相等。不兼容错误不按普通连接故障重试。

### 2.2 字节帧

证据：[native-pipe.js:1][pipe] 中 `readUInt32LE`、`writeUInt32LE`、`8388608`；阅读副本 [172–205 行][frames]。

```text
偏移 0..3    UInt32 little endian，JSON payload 的 UTF-8 字节长度 N
偏移 4..4+N  JSON payload（UTF-8），无结尾换行或 NUL 的要求
```

- N 最大 `8388608`（8 MiB），编码和解码两侧都检查。没有对 N=0 额外禁止，但随后 JSON.parse 会失败。
- decode 累积 chunk，支持一个 chunk 多帧以及拆帧，返回 `messages` 与未完整的 `remainingData`。
- 不使用 HTTP、Content-Length header、JSON line framing；不能因为 telemetry 的启动事件写 `transport:"stdio"` 就把主传输误判为 stdio。工具事件反而明确标 `transport:"native_pipe"`（[computer-use-telemetry.js:1][telemetry]）。

### 2.3 RPC envelope

握手示例：

```json
{"id":1,"jsonrpc":"2.0","method":"ping","params":{"clientApiVersion":"CodexComputerUseIPC-5"}}
```

业务示例（示意 deadline 必须替换为实际当前时间）：

```json
{
  "id":2,
  "jsonrpc":"2.0",
  "method":"request",
  "params":{
    "clientApiVersion":"CodexComputerUseIPC-5",
    "deadlineUnixMilliseconds":1793250000000,
    "requestType":"ComputerUseIPCAppPerformActionRequest",
    "request":{
      "app":"/Applications/Example.app",
      "action":{"scroll":{"at":{"coordinate":{"_0":[200,300]}},"direction":"down","pages":1}}
    }
  }
}
```

- ID 为每连接从 1 开始递增的 number，ping 消耗 ID；辅助 ensureService 独立使用 0。
- params 可含 `codexTurnMetadata`。来源优先级：每次调用的 `codexMetadata`（显式 null 也算）→ client 构造参数 → `nodeRepl.requestMeta["x-codex-turn-metadata"]`。对象/null 原样；string/Uint8Array 按 UTF-8 JSON 解析。
- `deadlineUnixMilliseconds = Date.now() + timeoutSeconds*1000`，在串行队列真正执行该请求时计算。默认 timeoutSeconds=120。
- 每个 transport 使用 Promise 链串行发送业务请求；前一个失败不永久阻塞下一项。不同 API version 有不同的缓存 transport。
- `request` 对象递归去掉值为 undefined 的对象属性；数组递归。不要把省略字段擅自替换成 null。
- 有效响应必须为 object、`id:number`、`jsonrpc:"2.0"`，并且 **恰有 result / error 之一**。error 必须含 `code:number`、`message:string`；其他 error data 未保留。
- 成功直接返回 result；error 转为 `SkyComputerUseError({code,message,request:null,requestType:"jsonRPC"})`。未知/已过期 id 被忽略。
- 超时会令整个连接关闭并拒绝 pending 请求；error/close 也清空 pending。后续客户端会为关闭的 transport 重建连接；不会自动重放已经失败的动作。

证据：[client.js:1][client]（metadata、transport cache、undefined 清理），[native-pipe.js:1][pipe]（串行链、deadline、响应、timeout）。

## 3. MacComputerUseClient 的完整公开方法清单

所有方法最后可接 `options?: {apiVersion?:string, codexMetadata?:string|Uint8Array|Record<string,unknown>|null, timeoutSeconds?:number}`；构造函数也接受这些选项。默认 version 为 `CodexComputerUseIPC-5`，默认 120 秒。`app` 类型为 string（[AppIdentifier.d.ts:1][appid]）。

表中 `A` 是 app 字符串；`AppArg` 是 `A` 或 `{app?:A}`（类型标可选，但运行时仍要求非空）。完整类型证据：[client.d.ts:13–84][clienttypesargs]、[client.d.ts:116–142][clienttypesmethods]；实现证据均为 [client.js:1][client]。

| 公开方法 | 参数（不含统一 options） | requestType / 下游 | 结果类型 |
|---|---|---|---|
| `listApps` | 无，或仅 options | `ComputerUseIPCListAppsRequest`, `{}` | app 数组 |
| `startAudioRecording` | `{maxDurationMilliseconds?}` | `ComputerUseIPCStartAudioRecordingRequest` | void |
| `stopAudioRecording` | 无，或仅 options | `ComputerUseIPCStopAudioRecordingRequest`, `{}` | `{url?:string|null}` |
| `getAppPolicy` | `AppArg` | `ComputerUseIPCAppPolicyRequest`, `{app:A}` | policy result |
| `startApp` | `AppArg` | `ComputerUseIPCAppStartRequest`, `{app:A}` | MacWindowAppState |
| `getAppState` | `A` 或 `{app?:A,disableDiff?:boolean}` | `ComputerUseIPCAppGetSkyshotRequest` | MacWindowAppState |
| `click` | `{app,elementIndex?,x?,y?,clickCount?,mouseButton?,key?,duration?}` | PerformAction / `click` | void |
| `drag` | `{app,fromX,fromY,toX,toY}` | PerformAction / `drag` | void |
| `paste` | `{app,text,format:"text"|"md"|"html"}` | PerformAction / `paste` | void |
| `performSecondaryAction` | `{app,elementIndex,action}` | PerformAction / `performSecondaryAction` | void |
| `pressKey` | `{app,key,duration?}` | PerformAction / `pressKey` | void |
| `scroll` | `{app,direction,elementIndex?,x?,y?,pages?}` | PerformAction / `scroll` | void |
| `setValue` | `{app,elementIndex,value}` | PerformAction / `setValue` | void |
| `selectText` | `{app,elementIndex,text,prefix?,suffix?,selection?}` | PerformAction / `selectText` | void |
| `typeText` | `{app,text}` | PerformAction / `type`（不是 typeText） | void |

`performAction`、`request`、`getTransport`、`transport` 在 `.d.ts` 标记 private，属于内部方法，不应当算额外工具。模块同时导出默认实例 `client` 与两个 error class。

### 3.1 非动作返回体

- `listApps`: `{appPath?,bundleIdentifier?,displayName?,isFrontmost?,isRunning?,lastUsedDate?,useCount?}[]`。高层 `list_apps` 只保留 `{id,displayName,isRunning,lastUsedDate,useCount}`；id 依次取 bundleIdentifier、displayName、`"unknown"`。**高层丢掉 appPath/isFrontmost，不返回 window 列表。** 证据：[client.d.ts:4–12][discovered]、[list_apps.js:1][list]。
- policy：`{allowPersistentApproval:boolean,decision:"allowed"|"denied"|"forbidden",target:{appPath,bundleIdentifier,displayName,risk:"high"|"low",warningSubtitle?}}`，见 [client.d.ts:89–100][policytype]。
- state：`{app:string|{bundleIdentifier?,pid?},appSpecificInstructions?,skyshot?:{text,screenshot?:{url?,mimeType?}|null}}`，见 [client.d.ts:101–112][statetype]。**这里 PID 是响应中的可能字段，不是动作请求的目标 PID。**

## 4. 每个高层动作到底发送什么

app 工具入口共同顺序是 `withComputerUsePolicy(toolName,input,callback)` → `client.method(...)`；`P` 以下表示经批准并固定后的 `appPath`。所有动作的 requestType 都是完整字符串 **`ComputerUseIPCAppPerformActionRequest`**，request 基础结构为 `{app:P,action:{动作标签:动作值}}`。

位置 union：

```json
{"coordinate":{"_0":[12.5,34]}}
```

或：

```json
{"elementID":{"_0":"42"}}
```

| 高层工具 → client | action 值，省略未定义项 | 默认与校验 / 原件证据 |
|---|---|---|
| `click` → `click` | `{click:{at:位置union,clickCount,key?,duration?,mouseButton}}` | `click_count→clickCount`, `element_index→elementIndex`, `mouse_button→mouseButton`；默认 count=1、button=0；[click.js:1][click] |
| `drag` → `drag` | `{drag:{from:[fromX,fromY],to:[toX,toY]}}` | `from_x/from_y/to_x/to_y` 转 camelCase；两端均有限坐标；[drag.js:1][drag] |
| `scroll` → `scroll` | `{scroll:{at:位置union,direction,pages}}` | 默认 pages=1、必须有限且 >0；[scroll.js:1][scroll] |
| `press_key` → `pressKey` | `{pressKey:{_0:key,duration?}}` | key.trim() 不得为空，但发送原始 key；[press_key.js:1][press] |
| `paste` → `paste` | `{paste:{text,format}}` | sky wrapper 不设默认格式；最高层 app.paste 默认 text；[paste.js:1][paste]、[bind_mac_app.js:1][bind] |
| `type_text` → `typeText` | `{type:{_0:text}}` | 标签是 `type`；[type_text.js:1][type] |
| `set_value` → `setValue` | `{setValue:{elementID:"42",value}}` | elementID 是字符串，不是位置 union；[set_value.js:1][set] |
| `select_text` → `selectText` | `{selectText:{elementID:"42",text,prefix?,suffix?,selection}}` | `selection_type→selection`；默认 `text`，类型允许 `text/cursor_before/cursor_after`；[select_text.js:1][select]、[SelectText.d.ts:2–15][selecttype] |
| `perform_secondary_action` → `performSecondaryAction` | `{performSecondaryAction:{action,elementID:"42"}}` | action 是 AX action 名称，JS 不枚举；[perform_secondary_action.js:1][secondary]、[PerformSecondaryAction.d.ts:5–11][secondarytype] |

完整编码实现：[client.js:1][client]；阅读副本 [51–143 行][clientfmt]。

### 4.1 细节与不能过度推断的校验

- `elementIndex != null` 时优先选择元素，**即使同时传入 x/y 也忽略坐标**；否则要求 x、y 均为 `Number.isFinite`。不做窗口 bounds 检查、不做整数化、不在 JS 内转换成屏幕坐标。
- elementIndex 必须整数，然后 `String(index)`；JS 没有非负校验。不能由 JS 接受负整数断言服务也会接受。
- mouseButton 接受 number 0/1/2；或忽略大小写与两端空白的 `l/left→0,r/right→1,m/middle→2`。
- direction 同样支持 `u/up,d/down,l/left,r/right`，映射到完整小写词。
- clickCount 默认1，客户端不验证其整数/正数。duration 在低层 click/pressKey 中只验证 finite，没有非负/上限校验。
- 最高层 `app.click/pressKey` 的 `durationMs` 则必须安全整数且在 `[0,30000]`，随后除1000发送秒。证据：[duration_seconds.js:1][duration]。类型也明确秒单位：[Click.d.ts:18–19][clickduration]、[PressKey.d.ts:5–8][presstype]。
- pressKey 的 X keysym 风格及 `+` 组合键解析是声明的服务语义；JS 只是非空检查，不在此处解析 chord。
- `setValue` 文档是替换可编辑元素值；`performSecondaryAction` 文档是执行 AX action。这支持“AX 定向语义”的判断，**不能证明具体调用 AXUIElementSetAttributeValue / AXUIElementPerformAction 的实现，更不能证明不激活窗口**。
- `paste` 文档承诺插入后恢复剪贴板，但当前 JS 仅发送命令，恢复由 native 层负责：[Paste.d.ts:5–11][pastetype]。

### 4.2 非 app 工具

- `list_apps` 无 app approval，设置空 response meta 后执行 telemetry 包裹的 listApps。
- `start_audio_recording`: `max_duration_ms` 默认60000，必须整数100–300000，单独请求系统音频授权后发送 `{maxDurationMilliseconds}`。
- `stop_audio_recording`: 无新 approval，可用 `nodeRepl.withSuspendedTimeout` 包裹，要求返回非空本地 `file:` URL，读取 WAV 返回 `{filepath,bytes,data_url}`。这只说明外层 REPL timeout 可暂停；底层 client 的 RPC timeout 仍存在。
- 证据：[audio_recording.js:1][audio]、[create_client.js:1][create]。

## 5. 前台 / 后台与 policy 的完整范围

### 5.1 代码中存在与不存在的目标概念

**存在：**

- `app`：名字、bundleID、路径等字符串；policy 返回规范 appPath 后固定。
- `target`：policy target 是批准对象（appPath、bundleID、名字、risk）；`target:"mac"` 是平台标记；最高层 `Target` 是绑定 app/tab 的接口。三者都不是窗口 lease。
- `session`：授权可持久到 session/always；telemetry `session_id` 可作为 threadId 回退；错误码存在 `noActiveSession/userStoppedSession`。说明 native 有 session 条件，但 JS 没有 beginSession/endSession 或传 session handle。
- `codexTurnMetadata`：上下文元数据，不等同于目标窗口标识。

**该 mac 调用路径未发现：**

- `activate/focus/foreground/background/non-activating` 控制字段、`activateWindow` 调用、独立窗口选择器、窗口 ID、lease token。
- `startApp` 不在高层工具返回对象内，也不在 `cua.getApp` 的 mac 执行顺序里。
- JS 未要求 `activateWindow → getState → action`。高层 getApp 先取 full state；后续元素动作要求索引来自最新观察，但客户端不维护/校验窗口 generation token。

跨平台类型目录虽然有 `window2/ActivateWindow`、full-desktop 等 API，不能移植为本 mac `WindowComputerUseClient` 的功能。mac 的 Options 只有 `target:"mac"`，见 [Options.d.ts:1–4][options]；公开工具全集见 [WindowComputerUseClient.d.ts:14–29][windowclient]。最高层类型明确 window inventory 是 Linux/Windows 使用：[tinysky types.d.ts:107–124][tinytypes]。

### 5.2 policy 的限制与行为逐项列全

源码：[computer-use-policy.js:1][policy]；全文阅读副本 [14–166 行][policyfmt]。

1. input 必须是非 null object。
2. `app` 必须是自有 plain data property（通过 Object.getOwnPropertyDescriptors），不能是 getter/setter，必须非空 string。
3. 对全部自有字符串属性也拒绝 accessor；复制属性描述符，保持 enumerable，设置不可写/不可配置，再 `Object.freeze`。这是浅冻结，不递归冻结嵌套对象。
4. 要求 runtime 提供 `nodeRepl.createElicitation`，否则立即失败。
5. 首先 `getAppPolicy(app)`，读取服务给出的 decision：allowed 放行到用户审批；denied 抛组织策略阻止；forbidden 抛安全理由阻止。**应用黑名单、URL 名单等不在这段 JS 中实现。**
6. 授权请求展示 displayName，tool_params 使用 bundleIdentifier；包括 `codex_approval_kind:"mcp_tool_call"`、connector_id/name、tool_name、riskLevel、可选 warningSubtitle 与 tool_call_id。
7. `allowPersistentApproval=true` 才提供 `["session","always"]`，否则只能 `["session"]`。没有全局 JS 布尔开关跳过审批。
8. 必须返回 `action:"accept"`，否则抛未获批准；cancel/decline 不执行 callback。
9. 返回 `content.source:"computer-use-persisted-state"` 时不重复打审批 requested/resolved telemetry；仍要求 accept，并非逻辑放行漏洞。
10. 批准后用 `target.appPath` 替换输入 app，并重新创建冻结快照，然后才执行实际工具。这把“获批对象”与“动作目标”绑定，避免批准后输入 getter/写入切换 app。
11. 操作响应 metadata 写 `codex/toolSurface:{kind:"computerUse",app:{appId:bundleId,kind:"appId"}}`，无 app 时为 null；Chrome 额外 `codex/computerUseChrome:true`。这是输出标记，不是激活 Chrome。
12. 执行动作记录工具耗时和 terminalStatus；`userStoppedSession` / `userIntervened` 算 cancelled，其他异常 failed，成功 completed。
13. 独立音频审批为 high risk、仅 session 持久、`codex_request_type:"approval_request"`，必须 accept。

**不属于该 JS policy 实现的规则：**窗口前台状态、坐标可见性、AX 权限、锁屏、URL 封禁具体名单、sender 签名认证规则、用户介入检测算法。有关错误名只是服务可能拒绝的线索，不是这些算法的源码。

### 5.3 对“后台不抢前台”的直接答案

- **已验证**：调用者不需要把全局鼠标定位到桌面屏幕坐标，而是向 app + element/截图坐标发命令；源码中也没有显式先切目标窗口前台的 JS 步骤。
- **无法确定**：以上请求在服务内会不会调用 activate/raise、会不会向进程定向投递 CGEvent、是否依赖私有窗口服务器接口、应用 AX focus 是否影响前台。
- **推测/研究建议**：在自己 Swift 实现中将“AX 值/动作”“定向键鼠投递”“截图选窗”“前台策略”拆分，优先检验元素操作。但这是架构建议，不是已逆向出的 native 行为。不能把 `set_value` 机械等价成“后台操作已解决”。

## 6. 滚动与坐标语义

证据：[Scroll.d.ts:3–19][scrolltype]、[Click.d.ts:3–23][clicktype]、[bind_mac_app.js:1][bind]。

- 坐标系：**目标 app-window screenshot 坐标**，不是屏幕绝对坐标，也不是相对元素局部坐标。元素路线仅传索引字符串，具体选中心还是可交互点由 native 决定。
- 原点通常可以合理预期为截图左上，但本 JS/types 没有明确写原点、Retina scale、points vs physical pixels；**这些无法确定**，不要把截图坐标直接当 Quartz 屏幕点。
- 滚动距离：`pages`，默认1，`0.5` 在客户端合法；不能传0、负数、NaN、Infinity。未发现 rows/pixels/deltaX/deltaY/preciseScroll 字段。
- 方向：up/down/left/right 是语义词，JS 不产生正负 wheel delta；natural scrolling、滚轮符号、每页对应多少 pixel、惯性、动画时长均未知。
- 位置：每次 scroll 都必须有 elementIndex 或有限的 x/y；不是“只传 app 就滚整个窗口”。指向元素可能决定滚动容器，坐标也可能命中容器，但命中与滚动祖先算法在 native 中。
- 应用/窗口区别：request 的 app 区分应用；应用有多个窗口时，JS 无显式 window ID。当前窗口如何选、是否沿用上次 state、菜单/弹窗是否覆盖，无法从这层确定。
- 上层 app.scroll(target,direction,distance) 在 mac 检测 `typeof distance === "object"` 即抛 `macOS scroll accepts pages, not pixels.`；Linux/Windows 的 pixel API 不适用于 mac。

## 7. 观察机制

证据：[get_app_state.js:1][getstate]、[GetAppState.d.ts:3–11][getstatetype]、[window_result.js:1][result]、[AppState.d.ts:3–9][appstate]。

1. 单次 `ComputerUseIPCAppGetSkyshotRequest` 返回一份 skyshot：AX text + 可选截图 URL，而不是 JS 自己遍历 AX、截全屏再裁剪。
2. `disableDiff:true` 的公开含义是返回完整 accessibility tree，而非与上一棵树的 diff；缺省值由服务处理，JS 省略该字段。
3. 高层结果 `{app:P,screenshot:{url}|null,text}`。若 skyshot 整体缺失会报“did not return a screenshot”，但 **skyshot 存在而 screenshot/url 缺失或空串时合法返回 null**；不能只看报错文案断言必须总有图片。
4. skyshot.text 必须 string。appSpecificInstructions 必须 string（有值时），同一 app 首次访问会加 `<app_specific_instructions>...</app_specific_instructions>`；`com.apple.iWork.Numbers` 特别抑制该 guidance；Set 仅去重说明文字。
5. client 原始响应中的 app 对象可有 pid，wrapper 最终返回的是传入的批准 appPath，丢弃 pid/window 细节；不返回窗口数组、结构化 AX 节点数组、图像尺寸或 scale。
6. `app.getAXState()`、`getScreenshot()`、`getAXStateAndScreenshot()` 都调用同一个 `get_app_state`。即使只要 AX 文本也没有 includeScreenshot=false 参数；返回的截图不是独立 RPC。
7. 最高层读取截图 URL 支持 `data:` 的 base64，或者经 fileURLToPath 读取本地文件，不是发 HTTP 下载。证据：[screenshot_bytes.js:1][bytes]。mac result wrapper 不保留 mimeType。
8. **已验证的是 API 契约“app window 截图”，不是 native 图像采集范围。** 没有 JS crop rect；是否带窗口阴影/标题栏、是否合成多个相关窗口、遮挡情况下如何截图，未知。
9. **无法确定可见性条件**：代码接受 screenshot=null，却没有 visible/minimized/onScreen 或 foreground 输入；后台遮挡、最小化、其他 Space、锁屏等场景是否可观察要看 native。`screenLocked`/`permissionsNotGranted` 等错误码只提供线索。

## 8. 版本与两份副本比对

执行了 `ls -la`、`stat -f`、mac 目录 `diff -r`，以及整个 shared sky_js/src 的 `diff -rq`。diff 返回1是“有差异”的预期状态，未发现 diff 运行错误。

### 8.1 两批文件时间（本机 +0800）

| mtime | mac JS 文件 |
|---|---|
| `2026-10-16 11:21:47 +0800` | [client.js][client]、[native-pipe.js][pipe]、[computer-use-policy.js][policy] |
| `2026-10-07 15:03:19 +0800` | 其余17个 JS：音频、click、telemetry、create_client、drag、errors、get_app_state、lazy-client、list_apps、paste、secondary action、press_key、scroll、select_text、set_value、type_text、window_result（文件名对应本文证据链接） |

三项10月16文件的 birth time 仍是 `2026-10-07 15:03:19 +0800`；两份包里的上述4个抽查文件（含 scroll）mtime/birth/size 对应一致。目录中的 `.d.ts` 在 `ls` 中均为10月7。

**解读：**可证明有不同修改时间批次，不能证明10月7那份 client 内容曾是什么，也不能证明变更是官方升级还是后续本地加工。birth/mtime 不是变更日志。

### 8.2 sky 与 cua 的 diff 结果

- mac 目录仅 [computer-use-telemetry.js][telemetry] 与 [cua 对应 telemetry][cuatelemetry] 不同；其余文件（包括三项10月16 JS 和所有 `.d.ts`）内容完全一致。
- telemetry 的 sky 版本直接导入 `StatsigMetadataProvider, StatsigClient` 自 `@statsig/js-client`；cua 版本从 bundled `_virtual/index.js` 导入再取属性，并伴随压缩局部变量重命名。事件名、内容、disable analytics/ambient network env 分支均对应，未看到后台/前台行为差异。
- 整个 sky_js/src 比较额外只出现 sky 独有 `core/env.d.ts`、`core/unimplemented.d.ts`、`service.js`、linux fixtures；mac 差异仍仅 telemetry。**这不是声称两个完整 npm 包字节相同。**
- `client.d.ts`（10月7）与 `client.js`（10月16）当前公开方法/参数相符，未发现旧 `background/activate/windowID/lease` 参数遗留。`.d.ts` 一致不证明实现历史一致。
- **无法确定/没有证据支持**“旧版支持后台、新版改为激活”：当前安装中没有10月7的旧 client/native-pipe/policy 内容可供同文件历史 diff，两个 npm 包不是可用的旧新版本配对。

## 9. 错误码与第三方 Swift 实现的可复用事实

### 9.1 全部服务错误枚举

证据：[errors.d.ts:1–23][errors]（名称表不等同于服务器实现）。

| code | 名称 | code | 名称 |
|---:|---|---:|---|
| -10000 | senderProcessNotAuthenticated | -10001 | couldNotGetRequestData |
| -10002 | couldNotGetRequestTypeName | -10003 | couldNotResolveRequestType |
| -10004 | unhandledEvent | -10005 | unknownError |
| -10006 | appNotAllowed | -10007 | runningApplicationNotFound |
| -10008 | accessibilityError | -10009 | permissionsNotGranted |
| -10010 | invalidApp | -10011 | noActiveSession |
| -10012 | userStoppedSession | -10013 | incompatibleClientVersion |
| -10014 | permissionsPending | -10015 | blockedURL |
| -10016 | userIntervened | -10017 | couldNotGetSenderPID |
| -10018 | ambiguousApp | -10019 | couldNotGetBootstrapPort |
| -10020 | screenLocked | | |

### 9.2 能照着实现的契约

如果重写 **自己的 Swift cua 服务/客户端**，以下可离线构造测试向量验证，无需 GUI：

1. 长度为 UTF-8 **字节数**，4字节 LE、8 MiB 上限；测试中文、拆帧、连帧和超限。
2. JSON-RPC version/id/result-error 校验；连接后 ping 严格版本检查；采用 requestType 字符串与上文 action union 编码，尤其 `_0`、字符串 elementID、button 数字、type 标签。
3. app 名称解析与 canonical appPath 绑定；不把窗口 screenshot 坐标当屏幕绝对坐标；如 Swift API 另支持 windowID，应标为自己扩展而非声称 Codex JS 原协议已有。
4. 元素索引来源于最新 state；为自己的服务设计失效/更新语义。现有 JS 没有索引 generation 字段，不能宣称已有跨快照稳定 ID。
5. 正 pages、方向归一、duration 秒与上层毫秒转换、缺省字段省略，以及不同层校验差异。
6. 顺序执行和 deadline：每 transport 业务串行、执行时生成绝对毫秒 deadline、超时关闭、不盲目自动重放动作。
7. 观察返回文本与可选 URL，允许无图；区分 AX diff 与 full tree，保留应用首次 guidance 的展示行为（如需要兼容上层）。
8. 授权实现应绑定经过批准的应用路径并避免可变/getter 输入切换目标；拒绝组织/安全策略不应由客户端绕过。

如果目标是 **第三方直接连接 OpenAI 原服务**，仅复现 JSON framing 不足以声称可用：

- trusted runtime 桥接、sender process 身份认证、bootstrap port、active session、系统权限均可能是额外门槛；错误枚举明确提示这些检查，但 JS 不揭示其实现。
- 没有验证任意 Swift 二进制能连接或通过 ping/动作认证；本次未发任何 native 请求。
- 不应把复制 bundle identifier、签名或关闭 policy 当成“协议兼容步骤”；此报告没有得出任何这种结论。
- OpenAI 服务内部的鼠标/键盘/AX/截图路径、焦点策略仍须通过授权下的 native 静态分析确认。**真正“后台不抢前台”的保障必须由自己的 native 执行设计实现，不能从当前 JS 无激活字段直接继承。**

## 10. 状态矩阵

| 问题 | 状态 | 本次结论 |
|---|---|---|
| 帧/方法名/请求形状 | 已验证 | 4LE + JSON-RPC；7种 requestType，9种 action 标签 |
| app 与元素定向 | 已验证 | app string→approved appPath，元素 ID 为字符串 |
| 坐标契约 | 已验证 | app-window screenshot 内坐标；原点/scale 未明确 |
| 滚动单位 | 已验证 | pages，非 pixels；方向词无 delta 符号 |
| policy 内容 | 已验证 | 审批、拒绝、输入快照、元数据、telemetry；无激活策略 |
| JS 显式窗口激活 | 已验证为未发现 | 检查的 mac 调用链没有此 API/开关 |
| native 后台安全 | 无法确定 | JS 不足以证明不激活、不抢焦点、无遮挡要求 |
| service socket 的底层系统调用 | 推测 | .sock + nativePipe 暗示 Unix socket，JS 未直接证明实现 |
| 历史后台策略变化 | 无法确定 | mtime 两批，不存在旧同文件内容证据 |
| sky/cua mac 副本 | 已验证 | 仅 telemetry 打包导入/符号差异 |

## 证据链接索引

下列链接均指向本机安装文件原件。临时换行副本仅便于完整阅读长单行，原件仍是可复核来源。

[client]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.js#L1>
[pipe]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/native-pipe.js#L1>
[policy]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/computer-use-policy.js#L1>
[telemetry]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/computer-use-telemetry.js#L1>
[cuatelemetry]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/project/cua/sky_js/src/targets/mac/computer-use-telemetry.js#L1>
[create]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/create_client.js#L1>
[click]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/click.js#L1>
[drag]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/drag.js#L1>
[scroll]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/scroll.js#L1>
[press]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/press_key.js#L1>
[paste]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/paste.js#L1>
[type]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/type_text.js#L1>
[set]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/set_value.js#L1>
[select]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/select_text.js#L1>
[secondary]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/perform_secondary_action.js#L1>
[getstate]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/get_app_state.js#L1>
[list]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/list_apps.js#L1>
[result]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/window_result.js#L1>
[audio]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/audio_recording.js#L1>
[pipetype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/native-pipe.d.ts#L3-L17>
[clienttypesargs]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.d.ts#L13-L84>
[clienttypesmethods]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.d.ts#L116-L142>
[discovered]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.d.ts#L4-L12>
[policytype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.d.ts#L89-L100>
[statetype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/client.d.ts#L101-L112>
[errors]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/targets/mac/errors.d.ts#L1-L23>
[appid]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/AppIdentifier.d.ts#L1>
[appstate]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/AppState.d.ts#L3-L9>
[clicktype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/Click.d.ts#L3-L23>
[clickduration]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/Click.d.ts#L18-L19>
[scrolltype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/Scroll.d.ts#L3-L19>
[presstype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/PressKey.d.ts#L5-L8>
[pastetype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/Paste.d.ts#L5-L11>
[selecttype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/SelectText.d.ts#L2-L15>
[secondarytype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/PerformSecondaryAction.d.ts#L5-L11>
[getstatetype]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/GetAppState.d.ts#L3-L11>
[options]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/Options.d.ts#L1-L4>
[windowclient]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/dist/project/cua/sky_js/src/types/window/WindowComputerUseClient.d.ts#L14-L29>
[tiny]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/lib/js/oai_js_cua/src/tinysky_alt/create_tinysky_alt.js#L1>
[bind]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/lib/js/oai_js_cua/src/tinysky_alt/bind_mac_app.js#L1>
[duration]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/lib/js/oai_js_cua/src/tinysky_alt/duration_seconds.js#L1>
[tinytypes]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/lib/js/oai_js_cua/src/tinysky_alt/types.d.ts#L107-L124>
[bytes]: </Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua/dist/lib/js/oai_js_cua/src/core/screenshot_bytes.js#L1>
[pipefmt]: </tmp/cua-js-protocol-20261029/native-pipe.js#L18-L170>
[frames]: </tmp/cua-js-protocol-20261029/native-pipe.js#L172-L205>
[clientfmt]: </tmp/cua-js-protocol-20261029/client.js#L51-L143>
[policyfmt]: </tmp/cua-js-protocol-20261029/computer-use-policy.js#L14-L166>
[tinyfmt]: </tmp/cua-js-protocol-20261029/create_tinysky_alt.js#L69-L77>
