# CUA = 操作 App + 获取 App 信息

只提供可组合的 macOS 原语，不提供切会话、开聊天、发送聊天或其它业务流程。
`find-text` / `click-text` 是通用定位原语，不理解联系人/聊天业务。

## 获取信息

```sh
cua apps --running --windows --json
cua apps --installed --json
cua windows --app com.apple.TextEdit --json
cua info --app com.apple.TextEdit --limit 100 --depth 6
cua state --app com.apple.TextEdit --no-screenshot --query AXTextArea --json
cua ax attributes --app com.apple.TextEdit --element 7
cua ax actions --app com.apple.TextEdit --element 7
cua ax get --app com.apple.TextEdit --element 7 --attribute AXValue
```

`info` 是默认不截图的结构化 state。返回 bundle/PID/activation policy、窗口几何、
前台 App/PID、全局光标、权限；AX 树提供 role/subrole/title/value/description/identifier、
states/actions/frame，及焦点、选中文本。小/离屏窗口也保留在 windows 元数据中。
query/limit/depth 只裁剪展示，不重新编号；`truncated=true` 表示并非完整树。
元素 index 来自最近一次捕获，TTL 120 秒，不能跨刷新持久保存；snapshotId 便于识别刷新。
当前索引表 per-app 共享，不是多客户端会话隔离。`--window` 无匹配时报错，不能悄悄换窗口。
apps 的 installed 指标准安装目录扫描结果，非系统所有可执行文件的穷举。

## 操作

下列 `7`、`WINDOW_ID` 是示意，必须替换为刚读取的真实值。

```sh
cua ax set --app com.apple.TextEdit --element 7 --attribute AXValue --value 'hello'
cua ax focus --app com.apple.TextEdit --element 7
cua ax action --app com.apple.TextEdit --element 7 --action AXPress
cua ax set --app com.apple.TextEdit --element 7 --attribute AXSelectedTextRange \
  --value-json '{"location":0,"length":5}'
cua click --app com.apple.TextEdit --element 7 --strategy ax
cua --activate click --app com.apple.TextEdit --window WINDOW_ID --x 100 --y 80
cua --activate click --app com.apple.TextEdit --x 300 --y 200 --coordinate-space global
```

- 默认后台：不主动激活、不向全局事件流注入。AXFocused 是元素焦点，不是 raise App。
- AXRaise / AXFrontmost / AXMain 必须明确 `--activate`；普通 AX set 只写可写属性。
- click strategy=auto 优先 AXPress；coordinate 显式绕过 AX；ax 不回退。
- x/y 默认窗口内 points，global 是全局屏幕 points，均为左上原点；element 与 x/y 互斥。
- 保留 press-key/type/scroll/drag/set-value/paste/select-text/action 与截图/OCR。
- 背景坐标 click（无 element）拒绝执行；element 回退及 scroll/drag/键盘可 pid 定向投递。
  不同 App 是否响应不保证；App 自身可能激活或移动光标。
- 动作返回 accepted/changed/effect/path/evidence。accepted 不表示业务成功；
  changed=false 或缺省时 effect=unverified。证据仅覆盖短暂观察中的目标属性/窗口，
  不排除异步或不可观测变化。不会因没看到变化自动再点一次。
- path 区分 ax-press / ax-set / ax-action、pid 或 global 输入；AX set 还提供值回读。
- clickText 兼容旧 `{match}`，没有效果保证。MCP 原工具保持兼容，新 AX 使用 CLI/RPC。
- activate 是当前引擎共享策略，应串行使用；CLI 每次默认复位 false。
  显式前台操作不自动恢复原 App。证据可能含文本，按敏感数据处理。

## AX 优先滚动

```sh
cua state --app com.apple.Notes --no-screenshot
cua scroll --app com.apple.Notes --element 517 --direction down --pages 1 --strategy ax
```

`517` 仅示例，需使用当前正文元素索引。`--strategy auto|ax|events` 默认 auto：

1. 从目标到窗口边界最多 32 层祖先，优先实际声明的方向动作（如 AXScrollDownByPage / AXScrollDown），每页调用一次。
2. 再读祖先 AXVerticalScrollBar / AXHorizontalScrollBar 引用，仅对 AXScrollBar 的可读数值、明确 settable 的 AXValue 写入。
   优先使用有效 AXMinValue / AXMaxValue，暂按每页范围的 10% 增减并夹紧；缺失/无效范围时保守假设 0…1、每页 0.1，evidence 明示近似。
3. 再尝试滚动条声明的 AXIncrementPageButton / AXDecrementPageButton，之后 Increment/DecrementButton；按钮必须暴露 AXPress，每页一次，非 page 按钮的步长由 App 决定。
4. 所有 AX 调用失败/不可用时 auto 回退原事件路径；ax 返回 unsupported、绝不发事件；events 绕过 AX。

AX 分支不调用激活/焦点/鼠标/全局事件 API，即使设置 --activate 也如此；只有事件分支沿用原激活策略。
path 为 `ax-scroll-action` / `ax-scrollbar-value` / `ax-scrollbar-button` / `pid-scroll` / `global-scroll`。
AX 的 changed 只比较滚动条值与同一可见子元素的 frame 位移，无可比较观测则缺省；接受调用不证明滚动成功。
任何一次 AX 调用已接受后不换路线重放（包含到边界、部分多页成功），已接受次数和末次 AX 错误写入 evidence。
分数页不取整为离散动作/按钮，可用数值路径；超过 100 页不循环离散动作。pixels、raw delta、非正页数保留原事件语义（ax-only 返回 unsupported）。
无 element 时只对目标 App 内坐标命中的元素尝试 AX，不会误操作遮挡它的前台应用；后台可靠定位推荐 element。
CLI/RPC 支持 strategy；现有 MCP 工具 schema 未扩展，MCP 默认 auto。

## AX 滚动验证记录（2026-10-29）

`swift build` / `swift test` 均 exit 0；74 个测试：73 passed、1 原有 opt-in skipped、0 failed。
新增 8 个 AX 纯逻辑/兼容性测试、1 个 CLI strategy 测试，原用例未减少。

使用仓库 `.build/debug/cua` 与独立新服务/socket，未替换安装版。Notes 窗口 23692 在屏，
已有笔记正文 index=67，滚动条 index=70。Chrome 已前台后执行 down / pages=1 / strategy=ax：

- 命令 exit 0，accepted=true，changed=true，path=`ax-scrollbar-value`。
- 声明的 AXScrollDownByPage 调用返回 -25205，随后可写 AXValue 路径成功；value **0.9 → 1**，独立 AX get 回读 1。
- Notes 未声明有效 min/max，evidence 明示假设 0…1、每页 0.1。
- 前后台观测均 Chrome (`com.google.Chrome`)，PID **1522**；独立 System Events 回读仍 Chrome。
- 真实光标两次均 **(1720.5078125, -1083.890625)**，位移 **0 px**。

准备阶段只改变 Notes 视图：原 iCloud 全部 51 笔记导致已有捕获器 2.5s 截断，
改选快速备忘录并打开已有笔记；AXSelected 写返回 timeout 但后续只读确认已选中，未重试写入。
先 AX up 将值 1 → 0.9，再进行上述 down 验证，未编辑笔记文本。
无任何针对微信的 scroll/click/key。其他时刻桌面有外部用户活动，验证只对上述命令前后观测负责。
实测仅验证可写数值分支与动作失败后的级联；动作成功、按钮成功、长正文视觉位移和 events 回退未进行桌面实测。

## 既有原语验证记录（2026-10-29）

执行 `swift build --scratch-path .build-primitives` 与 `swift test --scratch-path .build-primitives`，均 exit 0。
最终全套 65 个测试：64 通过，1 个 opt-in live 默认跳过，0 失败（Service 18 / Engine 27 / Core 2 / Client 18）。
纯测试覆盖 bounds/index 保留、AX 名称/可写类型/激活限制、无变化未验证语义、CLI 参数和旧 payload。
额外只读探针：

```sh
SWIFTCUA_LIVE_PRIMITIVES=1 SWIFTCUA_TRACE_CURSOR=1 \
  swift test --scratch-path .build-primitives --filter PrimitiveLiveTests
```

直接实例化新 SkyEngine，没有替换/重启已安装服务，也没有发送输入事件、截图、启动或激活 App。
14:10:35 的只读轮次通过（0.674 秒）：

| App | PID | 窗口 ID | root role | 根属性数 |
|---|---:|---:|---|---:|
| TextEdit | 50489 | 20311 | AXWindow | 29 |
| Finder | 1542 | 19569 | AXWindow | 30 |
| WeChat | 87982 | 20622 | AXWindow | 28 |

三者均可读取结构化 state、AXRole、属性及动作列表；limit=12/depth=2 时 truncated=true。
权限 accessibility/screenRecording 均 true。前台原本已是 WeChat，前后 PID 都为 87982；
光标前后均 `(2206.36328125, -479.203125)`。从未切换 WeChat 会话或发消息。
前一只读轮次前台不变，但光标从 `(1710.75390625,-1341.046875)` 到
`(1708.73828125,-1344.35546875)`，因此严格光标断言失败；不能把那轮宣称无光标变化。
探针无输入路径，外部用户/App 活动仍可能影响观测；保留该失败说明而非隐藏。
为避免改动用户现有文档，未实机验证 AX 写入、焦点或鼠标键盘效果；这些仅有纯逻辑/策略测试。
