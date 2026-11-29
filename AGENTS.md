# AGENTS.md — Codeer 适配 CodeBuddy 更新的经验手册

> 这份文档给"CodeBuddy 又更新了，Codeer 哪些功能挂了、怎么快速修"用。
> 最近一次大适配：2026-11 底 CodeBuddy **4.12.4 → 5.0.0**（聊天面板整个重写）。

## 一、Codeer 依赖 CodeBuddy 的哪些东西（更新后重点看这里）

| 能力 | 依赖点 | 位置 |
|---|---|---|
| 弹确认卡（运行/跳过/拒绝） | 聊天面板 DOM：`div.menu-item` | `CDPDiscovery.pendingSnapshot` |
| 弹选项卡（问题卡） | `question-floating` / `optionText` / `optionItem` / `questionText` | `CDPDiscovery.optionsSnapshot` |
| 后台对话检测（切过去处理） | tab 类名 + 状态指示器（React fiber） | `CDPDiscovery.backgroundQuestionSnapshot` |
| 切过去处理（点 tab） | tab 类名 + 名字类名 | `CDPDiscovery.sessionTabRect` |
| 代点选项 | `optionText`→`optionItem` 坐标 | `CDPDiscovery.findRect` / `optionRectInBlock` |
| 多选/多题提交 | 提交按钮 + 「完成」按钮 | `CDPDiscovery.continueBtnRect` / `continueBtnState` |
| 自定义输入聚焦 | 输入框类名 | `CDPDiscovery.focusCustomInput` |
| 账号切换 | 9244 Node inspector 闭包链找认证服务 | `NativeAuth.swift` |
| 账号菜单残留补丁 | genie 扩展 `index.js` 里的 `removed:[]` | `tools/genie-account-patch.js` |
| 积分看板 | 纯 HTTP API，不碰 DOM | `CreditService.swift`（不受更新影响） |

## 二、更新后逐项验证清单（最快路径）

1. **版本与引擎**：`PlistBuddy` 读版本；`9224/json/version` 看 Chromium 版本（4.12.4→138，5.0.0→142）。
2. **日志能否看到**：`codeer --log`。看不到就是 `main.swift` 的 `freopen` 丢了（见坑 7）。
3. **是否注入聊天面板**：日志有 `已注入聊天 target` 即 M1 连通。
4. **账号切换**：日志有 `已连接主进程认证服务` / `会话已切换到` 即原生认证链 OK。
5. **genie 补丁**：`grep -c "removed:\[\]" .../genie/out/extension/index.js`，非 0 说明被升级覆盖，跑 `codeer --patch-genie`。
6. **逐探针实测**：用 CDP probe 脚本抓真实 DOM（见第四节）。

## 三、已踩过的坑（4.12.4 → 5.0.0 实锤，新旧对照）

### 坑 1：tab 类名整组换血
- 旧：`session-tab` / `session-tab-name` / 激活 `...active`
- 新：`cb-tab-strip__tab` / `cb-tab-strip__name` / 激活 `cb-tab-strip__tab--active`
- 影响：后台检测、切过去处理全挂。
- 修：`isTab` 判 `cb-tab-strip__tab` 词元；名字取 `cb-tab-strip__name`。

### 坑 2：状态判定从对象改成枚举
- 旧：React fiber 读 `liveStatus` 对象 `{isRunning,hasPendingDialog,hasPendingQuestion,isTerminal}`
- 新：读 `tab.agentState`（`ConversationActivityState` 枚举字符串：`running` / `waiting_user_input` / `waiting_background` / `waiting_background_agents` / `idle` / `completed` / `error`）
- 判"在等处理"：`agentState.toLowerCase().includes('waiting')`。
- 读法：沿 `__reactFiber$` 的 `child/sibling/return` 链遍历，找 `memoizedProps.tab.agentState`（约 depth 7）。

### 坑 3：`agent-state-question` 类名 grep 不到 ≠ 不存在
- 类是模板拼接 `` `agent-state-${state}` ``，源码里只有 `agent-state-` 前缀 + 状态字符串。
- 教训：grep 类名要先找拼接模板（`agent-state-${`），不能只 grep 完整字面量。

### 坑 4：多题卡从「一屏多题」改成「分页」
- 旧：`questionBlock` 分题，一次显示所有题，最后点「完成」。
- 新：`pagination` + `pageBtn` 分页，一次一题，点选项**自动翻页**，最后一题才需提交。
- 影响：`optionsSnapshot` 的 `questionBlock` 分支永远走不到；但**单题分支**（`optionText` 的父元素）能正常工作，分页卡每页就是一题。
- 修：不用恢复多题分支，靠单题分支逐页检测即可（Codeer 收到新页就弹新卡）。

### 坑 5：提交按钮 `continueBtn` → `primaryBtn`（最容易漏）
- 旧：「完成 ↩︎」= `[class*="continueBtn"]`
- 新：`footerActions` 里的 `[class*="primaryBtn"][aria-label="提交"]`（disabled 态是加 `..._disabled_xxx` 类 + `disabled` 属性）
- 影响：
  - 多选提交（`continueBtnState`）→ 报「无 continueBtn」
  - 多题/飞书代点选完不提交（`dispatchClick` 走 `continueBtnRect`）
- 修：两处探针都改成「先找 continueBtn，再找 `primaryBtn[aria-label=提交]`，再找 `footerActions primaryBtn`」。
- **注意：`continueBtnRect` 和 `continueBtnState` 是两个独立探针，改一个不够，两个都要改。**

### 坑 6：多选标志 `multiBadge` → `checkbox` / `multiSelect`
- 修：`multi` 判 `multiBadge || checkbox || multiSelect`。

### 坑 7：输入框 `input.customInput` → contenteditable div
- 新：`div.input-module_editable[contenteditable=true]`（Slate 编辑器）
- 修：`focusCustomInput` 优先 `[class*="input-module_editable"]`，再退回 `[contenteditable=true]` / `input[class*=customInput]`。

### 坑 8：确认框 `menu-item` 反而没变
- 5.0.0 里 `menu-item` 类名仍在（151 处），`pendingSnapshot`/`actionSelector` 逻辑不用改。
- 教训：**不要假设所有类名都变**，逐个实测，改了不该改的地方会引入新 bug。

### 坑 9：日志全进 /dev/null（`open --stdout` 新系统失效）
- `codeer` 脚本用 `open -a ... --stdout "$LOG"`，新系统/Mac 版本下不生效，`lsof` 看 stdout 指向 `/dev/null`。
- 修：`main.swift` 里 `freopen("/tmp/codeer-run.log", "a", stderr)`，脚本启动前 `: > "$LOG"` 清空。

### 坑 10：`codeer --rebuild` 会因 Swift PM 沙箱报 `sandbox_apply: Operation not permitted`
- 在受沙箱限制的 shell 里，Swift PM 编译 manifest 用的 `sandbox-exec` 被拒。
- 修：手动 `xcrun -sdk macosx26.5 swift build --disable-sandbox`，再 `codeer --stop && codeer`。

## 四、适配方法论（快速定位 + 验证）

### 4.1 先抓真实 DOM，别猜类名
写临时 node 脚本，连 `http://127.0.0.1:9224/json/list` 找聊天 iframe target，WebSocket 执行 `Runtime.evaluate`，通过 `document.querySelector('iframe').contentDocument` 读内层 iframe。常用抓取：

```js
// 所有 class 含某前缀的元素
[...d.querySelectorAll('[class*="tab"]')].map(e => ({tag:e.tagName, cls:e.className.toString().slice(0,70), text:(e.textContent||'').trim().slice(0,20)}))
```

### 4.2 抓「弹出态」用后台 watch，别用阻塞的 AskUserQuestion
- 触发卡（多题/多选）会阻塞当前回合，抓不到 DOM。
- 做法：`run_in_background` 跑一个 watch 脚本（每 0.5s 抓一次，把非空结果追加到 `/tmp/xxx.log`），再触发卡，用户点完后读日志。
- `nohup node ... &` 在本机沙箱里起不来；用工具的 `run_in_background: true`。

### 4.3 读 React 内部状态
- DOM 元素上的 React 属性名带随机后缀：`__reactFiber$xxxx`、`__reactProps$xxxx`，用 `Object.getOwnPropertyNames(el).find(k => k.startsWith('__reactFiber$'))` 找。
- host fiber（DOM 元素）的 `memoizedProps` 只有 DOM 属性；要拿组件 props 要沿 `fiber.return` 向上或 `child/sibling` 遍历。
- 例子（5.0.0 读 agentState）：从 tab 的 fiber 广度遍历 `memoizedProps.tab.agentState`。

### 4.4 从前端 bundle 反查类名/取值
`/Applications/CodeBuddy CN.app/Contents/Resources/app/extensions/genie/out/webviews/*.js`（webpack chunk），用 node 读文件后正则提取，比 grep 整目录快：
```js
const s = fs.readFileSync(file,'utf8'); s.match(/agent-state-[a-zA-Z]+/g)
```

### 4.5 触发测试场景
- 多题/多选：用 `AskUserQuestion`（questions 数组多题 = 多题卡；`multiSelect:true` = 多选卡）。
- 危险命令确认框：受 CodeBuddy `autoRunMode` 控制。`RunEverything` 时危险命令也直接执行、不弹框；要测确认框得把输入框右下角权限切「每次询问」。

## 五、关键探针速查（`Sources/Codeer/CDPDiscovery.swift`）

| 探针/函数 | 用途 | 5.0.0 关键选择器 |
|---|---|---|
| `pendingSnapshot` | 确认框 | `button,[role=button],.menu-item,[class*=menu-item]` |
| `optionsSnapshot` | 选项卡/多题 | `optionText`→父 `optionItem`；题干 `questionText`；分页 `pagination` |
| `backgroundQuestionSnapshot` | 后台等待 | tab `cb-tab-strip__tab`；状态 fiber 读 `tab.agentState` 含 `waiting` |
| `sessionTabRect` | 切过去 | `cb-tab-strip__tab` / `cb-tab-strip__name` |
| `continueBtnRect` | 代点提交 | `continueBtn` → `primaryBtn[aria-label=提交]` |
| `continueBtnState` | 多选提交 | 同上 + 返回 disabled |
| `focusCustomInput` | 自定义输入 | `input-module_editable` / `[contenteditable=true]` |

## 六、改完必须做的事

1. `xcrun -sdk macosx26.5 swift build --disable-sandbox` 编译通过。
2. `codeer --stop && codeer` 重启（当前用 `codeer` 命令启动；别再 `kill` 裸进程后不管，会误杀正在跑的实例）。
3. `grep` 日志确认注入 + 认证连接 OK。
4. 真机触发每个改动过的场景（确认框/单题/多题/多选）各跑一遍，看卡弹出 + 代点/提交生效。
5. 代码提交（commit）；push 要用户明确说了才推。
