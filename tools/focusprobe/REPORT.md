# Focus probe 实测报告 — 2026-10-29

## 交付与运行

- [独立 Swift 源码](./focusprobe.swift)，不修改 Package.swift 或 Sources。
- [编译产物](./focusprobe)：`swiftc -O tools/focusprobe/focusprobe.swift -o tools/focusprobe/focusprobe`，编译成功。
- [默认坐标试验原始 JSON](./results-20261029-162939.json)。
- [翻转 Y 试验中止 JSON](./results-20261029-163011.json)。

```sh
# 从仓库根目录执行；每次都动态获取 PID/windowID。
tools/focusprobe/focusprobe
# 独立的另一种坐标约定；一旦守卫失败，不应自动重试。
tools/focusprobe/focusprobe --flip-y
# 其他已实现选项（本次未执行）
# --no-window-location
# --subtype N
# --t3-subtype N  # 仅当 T2 没有观测到移动时执行，反转局部Y约定
# --snapshot-only
```

## 实测：默认 local Y，不翻转

时间：2026-10-29 16:29:39–16:29:42（Asia/Shanghai）。

- WeChat PID 87982，窗口 22150；运行时动态发现，不写死。
- 窗口 bounds=(-535,-982,1080,854)，所有守卫采样保持不变。
- session_list=(-475,-930,240,798)，中心 global=(-355,-531)。
- local=(180,451)，启用私有 CGEventSetWindowLocation；字段91/92都写窗口ID。
- 激活事件 type=13，subtype=1；T2 滚轮 pixel、双轴、wheel1=-240、wheel2=0，全部按 PID 投递。

| Trial | 动作 | 共同可见行 | 各行 ΔY / 中位数 | entered/left | 前台 PID | 光标前后位移 | AX window isFocused | 守卫 |
|---|---|---:|---|---|---|---:|---|---|
| T0 | 无事件 | 13 | 全部0 / 0px | 0 / 0 | Chrome 1522→1522 | 0.203125px | false→false | 通过 |
| T1 | 仅合成激活 | 13 | 全部0 / 0px | 0 / 0 | Chrome 1522→1522 | 0.62109375px | false→false | 通过 |
| T2 | 合成激活 + 240px滚轮 | 13 | 全部0 / 0px | 0 / 0 | Chrome 1522→1522 | 0.828125px | false→false | 通过 |
| T3 | 未请求 subtype 覆盖 | — | 未测 | — | — | — | — | 未执行 |

真实光标坐标：

- T0：(1110.6953125,776.55078125) → (1110.8984375,776.55078125)。
- T1：(1110.8984375,776.55078125) → (1110.8984375,775.9296875)。
- T2：(1110.8984375,775.9296875) → (1110.8984375,775.1015625)。

整个默认试验有234次快速守卫采样；相对初始光标最大采样距离1.4633846900171406px，小于2px。事件数3：T1激活、T2激活、T2滚轮。

## 实测：--flip-y 在发事件前中止

时间：2026-10-29 16:30:11（Asia/Shanghai）。

- 初始光标=(1157.21484375,761.984375)。
- 第一次快速守卫光标=(1150.99609375,758.0859375)。
- 位移=7.33966392308982px，超过阈值；前台仍为 Chrome PID1522。
- 立即退出（exit 2）；投递事件数0，T0/T1/T2/T3全部未执行，未重试。
- 因此翻转Y的滚动效果是**未测**，不是“滚动失败”。

## 判断与边界

**实测结论**：本机这次未翻Y的“AppKit applicationActivated通知 + PID定向滚轮 + 窗口ID字段 + 私有局部坐标”没有让微信会话列表滚动。前台采样不变，AX window isFocused不变，鼠标变化在默认运行中小于守卫阈值，但不是严格零位移。

**推断/未知**：不能确认微信实际收到了或处理了合成通知；CGEventPostToPid没有送达确认。本次结果不支持“只补合成激活就能生效”，但不能证明所有坐标/subtype/完整focus-enforcer组合都失败。翻Y中止、T3未测。光标漂移的原因不能仅凭这些数据归因，特别是翻Y失败发生在任何事件之前。

守卫是在每次动作前后做完整 cua snapshot，并在等待和 cua 执行期间约10ms采样真实前台/光标/CG窗口bounds；采样不能数学上保证两次采样之间绝无瞬时变化。每个滚轮前另有激活后的完整 snapshot。试验有状态延续；没有为了恢复伪造焦点再发额外失活通知。

最初人工只读预检曾看到 isOnScreen=false、AX无session_list；实现完成后的正式运行初始快照已变为isOnScreen=true、列表可读。探针没有恢复/激活/移动窗口，不能把这次环境变化归因于探针。全程没有点击、键盘输入、发送消息、激活API、全局投递、鼠标移动API，也没有运行OpenAI二进制、连接computeruse.sock或修改/Applications。
