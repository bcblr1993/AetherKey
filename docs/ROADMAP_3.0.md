# AetherKey 3.0.0 架构设计与演进路线图：全场景无界输入

> **基线版本**：v2.0.5（Swift 6.0 / macOS 14.0+ / Apple Silicon `arm64` / 原生 IMK 架构）
> **目标版本**：v3.0.0（代号：**全场景无界输入**）
> **适用范围**：AetherKey 主输入法与 AetherSetup 安装引导端共享引擎层

---

## 1. 版本定位与核心目标（v2.0.5 → v3.0.0）

在 v2.0.x 系列中，AetherKey 已建立完整的离线中文输入核心能力：动态规划全拼/双拼/五笔 86 引擎、用户词库与语言模型（`PinyinEngine`、`DoublePinyin`、`WubiEngine`、`LanguageModel`、`UserLexicon`）、中英混输（`EnglishMixEngine`）、V 模式计算与 U 模式拆字（`VModeCalculator`、`UModeChaiziEngine`）、盘古自动空格（`PanguSpacing`）、智能标点与成对补全（`SmartPunctuation`）、Liquid Glass 非激活悬浮面板（`CandidatePanel`、`ToolboxPanel`），以及面向 Office/WPS 的初步上下文查询防护（`avoidsSurroundingTextQueries`）。

然而，macOS 生态的文本宿主并非统一的 `NSTextView`。Electron/Chromium 渲染进程、Java/JetBrains AWT-IME 桥接、GPU 加速终端、非激活系统启动器浮层、跨协议远程桌面与虚拟机窗口、以及 SDL/Qt/Canvas 自绘游戏与控件，在 `IMKTextInput` 协议实现上存在巨大差异：

- **上下文查询副作用**：部分宿主（如 Excel / WPS 表格）在调用 `selectedRange()` 或 `attributedSubstring(from:)` 时会意外中断单元格编辑态或造成主线程卡顿；
- **合成事件丢失与快捷键吞键**：`CGEvent` 左移回退光标在终端、IM、Java IDE 中不可靠，若直接触发成对删除会导致误删前文；小键盘、Option/Meta 组合键及 macOS Private-Use 功能键（`0xF700–0xF8FF`）若处理不严密会漏键或卡死组合态；
- **多控制器状态串扰**：跨应用、多窗口切换时若标点配对状态全局共享，或失活控制器仍可操作全局候选面板，会导致引号配对错乱或面板闪现/误关；
- **光标几何异常与层级遮挡**：Electron/Chromium/Java/Terminal/Canvas 常返回零高度光标矩形（`height == 0`），首帧布局延迟或 `(0, 0)` 占位矩形会导致候选窗飞出屏幕；Spotlight/Raycast/Alfred 等系统浮层窗口层级高于常规应用，易遮挡普通 `.popUpMenu` 候选框。

**AetherKey 3.0.0 的核心目标**即围绕「**全场景无界输入**」解决上述宿主差异，实现四大零缺陷保证：

1. **全宿主零中断**：按宿主类别动态裁剪 `IMKTextInput` 交互策略，不掉单元格编辑态、不卡主线程；
2. **按键与组合态零泄漏**：所有特殊键、修饰键、功能键、鼠标点击与宿主命令具备严格完备的状态收敛；
3. **会话与面板零串扰**：控制器实例级状态隔离 + 全局策略代际同步 + 活跃所有者面板守卫 + 安全密码框防护；
4. **光标与窗口零错位**：通用几何归一化、`firstRect({0,0})` 锚定兜底、异步重锚及浮层窗口层级自适应。

---

## 2. 八大类宿主输入兼容性矩阵

`ContextDetector` 将 macOS 全部输入场景归纳为 8 大场景矩阵（在类型系统内细分为 10 个 `HostCategory`），为上层控制器与 UI 面板提供确定性能力开关：

| 类别 | 对应 `HostCategory` | 典型代表应用与 Bundle ID 覆盖 | 核心 IMK 痛点与风险 | 3.0.0 兼容策略 |
| :--- | :--- | :--- | :--- | :--- |
| **1. 原生 Cocoa 应用** | `standardCocoa` | Notes (`com.apple.Notes`)、TextEdit (`com.apple.TextEdit`)、Mail (`com.apple.mail`)、Messages (`com.apple.MobileSMS`)、Pages (`com.apple.iWork.Pages`)、Keynote (`com.apple.iWork.Keynote`)、Finder、Preview | 基准 `NSTextView` / TextKit 2 实现；仅需防范长文本换行重锚与标点回退一致 | 允许上下文查询与合成自动成对（`avoidsSurroundingTextQueries=false`, `allowsSyntheticAutoPairEvents=true`） |
| **2. Office / WPS / Numbers** | `spreadsheet` / `officeSuite` | Excel (`com.microsoft.Excel`)、Numbers (`com.apple.iWork.Numbers`)、Word (`com.microsoft.Word`)、PowerPoint (`com.microsoft.Powerpoint` / `com.microsoft.PowerPoint`)、Outlook (`com.microsoft.Outlook`)、OneNote (`com.microsoft.onenote.mac`)、WPS (`com.kingsoft.wpsoffice.mac`) | `selectedRange()` / `attributedSubstring` 易触发单元格失焦退出编辑或同步 IPC 卡顿；合成左移键会跳出单元格 | 禁止前置上下文查询（`avoidsSurroundingTextQueries=true`），禁用合成自动成对事件（`allowsSyntheticAutoPairEvents=false`），启用 `{0,0}` 光标兜底 |
| **3. 浏览器 / Electron / IM 与协作应用** | `browserOrElectron` | **浏览器**：Safari、Chrome、Arc、Edge、Firefox、Brave、Vivaldi、Opera<br>**IM 与协作**：微信 (`com.tencent.xinWeChat`)、QQ (`com.tencent.qq`)、飞书/Lark (`com.electron.lark` / `com.bytedance.lark`)、钉钉 (`com.alibaba.DingTalkMac`)、Slack、Discord、Notion、Obsidian、Figma、Telegram、Linear | WebView/Canvas 输入框常返回零高度 `firstRect`；IM 回车发送与输入法上屏冲突风险高；Electron 输入框对合成箭头事件支持不稳定 | 统一启用零高度光标归一化与 `{0,0}` 兜底；浏览器允许自动成对，Electron/IM 协作类强制 `allowsSyntheticAutoPairEvents=false` 避免误删消息 |
| **4. 终端与代码编辑器** | `terminal` / `codeEditor` | **终端**：Terminal、iTerm2、Ghostty、Kitty、Alacritty、WezTerm、Warp、Hyper、Tabby、Neovide、Rio<br>**编辑器**：VS Code、VS Code Insiders、Cursor、Zed、Xcode、Sublime Text 4、Windsurf、Antigravity (`com.google.antigravity`) | 终端 PTY 流无真正光标范围，查询上下文无意义且易阻塞；编辑器/终端自带括号补全，若再发送合成左移键会冲突；GPU 渲染视图常返回 `height=0` 光标 | 保持 `isTerminalApp` 默认英文自动切换（支持用户 per-app 覆盖）；终端禁止上下文查询（`avoidsSurroundingTextQueries=true`），两者均禁用合成自动成对并启用光标兜底 |
| **5. Java / JetBrains IDEs** | `javaIDE` | IntelliJ IDEA、WebStorm、PyCharm、CLion、GoLand 等 (`com.jetbrains.*` 前缀)、Android Studio (`com.google.android.studio`) | JBR（JetBrains Runtime）IME 桥接对合成键盘回退不敏感且返回零高度/延迟光标；**注意**：不应强行归入 `isTerminalApp` 触发终端自动英文 | 独立为 `javaIDE` 类别（不加入 `terminalBundleIDs`），禁用合成自动成对，启用 `{0,0}` 与零高度光标兜底 |
| **6. 系统浮层与启动器** | `systemOverlay` | Spotlight (`com.apple.Spotlight`)、Raycast (`com.raycast.macos`)、Alfred (`com.runningwithcocoa.Alfred`)、LaunchBar (`at.obdev.LaunchBar`) | 宿主自身运行于高于普通应用的悬浮窗口层级（`.statusBar` / `.popUpMenu` 之上），普通候选窗会被宿主遮挡或因失焦瞬间关闭 | 设置 `usesElevatedOverlayWindowLevel=true`，将 `CandidatePanel` / `StatusHUDPanel` / `ToolboxPanel` 抬升至宿主之上并强制重排层级 |
| **7. 远程桌面与虚拟机** | `remoteDesktopOrVM` | Screen Sharing、Microsoft RDP (`com.microsoft.rdc.*`)、Parallels (`com.parallels.desktop.*`)、VMware Fusion、UTM、VNC (`com.realvnc.*`)、AnyDesk、TeamViewer、RustDesk (`com.carriez.flutter_hbb` / `com.rustdesk.*`)、ToDesk、向日葵 (`com.oray.sunlogin.*`)、Parsec、Citrix、Jump Desktop | 远端画布通常只消费按键流或基础提交文本，不支持远端 `selectedRange` 探测，合成方向键跨越协议边界可能乱序或失真 | 禁止上下文查询（`avoidsSurroundingTextQueries=true`），禁用合成自动成对，依赖本地安全提交与光标兜底 |
| **8. 自定义工具链 / 游戏 / 安全输入框** | `customToolkitOrUnknown` | SDL、Qt、自绘 OpenGL/Metal/Canvas 控件、各类游戏内输入框、以及 macOS 系统密码框（Secure Event Input） | 部分未实现完整 `IMKTextInput` 或仅处理基础 `insertText`；密码框激活时系统开启 `IsSecureEventInputEnabled()` | 默认保守回退（`customToolkitOrUnknown`），密码框状态下立即暂停中文组词与候选面板，透传原始按键 |

---

## 3. 核心技术架构设计

### 3.1 宿主兼容性画像（`HostCompatibilityProfile`）

在 `Sources/AetherKey/Engine/ContextDetector.swift` 中建立统一声明式画像模型，避免在控制器中散落硬编码的 Bundle ID 判断：

- **`HostCategory`（10 类）**：`standardCocoa`、`officeSuite`、`spreadsheet`、`terminal`、`codeEditor`、`javaIDE`、`browserOrElectron`、`systemOverlay`、`remoteDesktopOrVM`、`customToolkitOrUnknown`。
- **`HostCompatibilityProfile` 核心能力字段**：
  - `avoidsSurroundingTextQueries: Bool` — 是否跳过 `selectedRange()` 与 `attributedSubstring(from:)` 查询；
  - `allowsSyntheticAutoPairEvents: Bool` — 是否允许插入成对中文标点后发送合成左移与成对退格事件；
  - `prefersZeroRangeCaretFallback: Bool` — 是否在光标查询异常时回退至 `{0, 0}` 锚点或历史有效锚点；
  - `usesElevatedOverlayWindowLevel: Bool` — 是否在系统浮层宿主中抬升候选窗与提示窗层级。
- **向后兼容原则**：
  - 保留 `isTerminalApp(bundleIdentifier:)`、`shouldDefaultToEnglish(bundleIdentifier:)`、`avoidsSurroundingTextQueries(bundleIdentifier:)` 与 `resolvedDefaultMode(for:settings:)` 全部公开签名；
  - `avoidsSurroundingTextQueries(bundleIdentifier:)` 委托给 `compatibilityProfile(for:).avoidsSurroundingTextQueries`；
  - 保留现有 `terminalBundleIDs` 中的全部终端与代码编辑器集合（`VSCode`、`Cursor`、`Zed`、`Xcode`、`Sublime Text 4`、`Windsurf` 等），同时严禁将 `com.jetbrains.*` 纳入 `terminalBundleIDs`，确保既有的自动英文边界测试与用户配置行为完全兼容。

### 3.2 零漏键与零粘滞组合输入管线（Zero-Leakage Key & Composition Pipeline）

`AetherInputController` 的事件主链路必须覆盖从键盘硬件码到宿主文本提交的全边界条件：

1. **小键盘（Numpad）精确分流**：识别 `.numericPad` 修饰符或对应虚拟键码。非组词态时数字与运算符直出宿主；V 模式计算器下作为表达式输入；普通中文候选态下合理区分数字符号与翻页/选词语义，不产生无响应吞键。
2. **Option / Meta / Control 组合键透传**：当事件包含 `.option`、`.command`、`.control` 等非单一 `Shift` 修饰符时（排除输入法自身已注册的快捷键），若当前无有效拦截需求，直接透传宿主（`return false`）并避免干扰 `Shift` 单击中英文切换判定，确保终端 Emacs 快捷键、IDE 快捷键、macOS 系统符号输入不受阻断。
3. **Private-Use 功能键安全放行（`0xF700–0xF8FF`）**：Unicode 私用区映射着 macOS 方向键（`NSUpArrowFunctionKey` 等）、`F1–F20`、`Home/End`、`PageUp/PageDown`、`ForwardDelete`、`Help` 等控制键。非组词拦截范围内的功能键绝不作为普通字符写入拼音 `buffer`，且在必要时触发组词收敛或候选导航。
4. **`inputText` / `didCommand(by:)` / `mouseDown(onCharacterIndex:)` 全链路一致性**：
   - 当用户通过鼠标点击编辑器其他位置（`mouseDown`）或宿主下发编辑命令（`didCommand(by:)` 如 `cancelOperation:`、`insertNewline:`、`moveLeft:`）时，与键盘事件路径保持同构的收敛语义：妥善提交或清理未上屏 `MarkedText`、清空候选页状态、重置联想上下文并关闭附属面板，杜绝跨位置残留幽灵拼音串。

### 3.3 多控制器会话隔离（Multi-Controller Session Isolation）

macOS IMK 会为不同应用或文本上下文实例化多个 `AetherInputController` 生命周期对象，因此必须消除不安全的全局可变状态共享：

1. **实例级 `SmartPunctuation` 与全局重置代际同步**：
   - `Sources/AetherKey/Engine/SmartPunctuation.swift` 提供 `public init()`，每个控制器实例持有独立标点状态机（`isDoubleQuoteOpen`、`isSingleQuoteOpen`、`isOpenCornerBracketInner`、`isCloseCornerBracketInner`、`lastConvertedPair`）；
   - 通过 `globalResetLock` + `globalResetGeneration` 实现单向代际协调：控制器局部调用 `instance.resetState()`（如 `deactivateServer` 或切换焦点）仅清理自身状态，不影响其他窗口未闭合的引号配对；当调用 `SmartPunctuation.shared.resetState()`（如单元测试重置或 `AetherSettings.isEnglishPunctuationEnabled` 切换）时，递增 `globalResetGeneration`，所有实例在下次读/写状态前通过 `syncGlobalResetIfNeededLocked()` 自动对齐清零。
2. **Active-Owner 面板守卫**：
   - 共享 UI 单例（`CandidatePanelHolder.shared`、`StatusHUDPanel`、`ToolboxPanelHolder.shared`）的显示、位置更新与关闭操作必须校验调用方控制器与当前 `AetherInputController.currentActive` 一致；失活控制器的延迟收尾或异步回调无权隐藏或覆盖当前活跃会话的面板。
3. **Secure Event Input（安全密码框）防护**：
   - 在激活、按键处理入口检查系统 `IsSecureEventInputEnabled()`（或安全输入客户端特征），一旦处于密码输入环境立即收敛组词状态、隐藏候选窗与工具箱并无条件透传按键，绝不记录用户密码字符到词库或日志。

### 3.4 通用光标几何兜底体系（Universal Caret Geometry Fallback）

围绕 `CandidateCaretGeometry`、`CandidatePanel`、`StatusHUDPanel` 与 `ToolboxPanel` 建立四级防护：

1. **零高度光标矩形归一化（`normalizedCaretRect`）**：
   - 保留 `CandidateCaretGeometry.isUsable(_:)` 原有严格判定（拦截 `NaN`、denormal 极小浮点数如 `1.6e-314`、`(0, 0)` 原点占位与越界值）；
   - 新增 `normalizedCaretRect(_:defaultHeight:)`：当宿主（如 Electron、Chromium、JetBrains、Terminal、Canvas）返回有效坐标原点但 `height < 1`（常见为 `height == 0`）的合法光标点时，按默认行高（`20pt`）补齐高度，避免锚点退化或候选框贴边错位。
2. **`firstRect({0, 0})` 回退与 `prefersZeroRangeCaretFallback`**：
   - 当按当前选择区间查询 `firstRect` 返回无效占位时，优先回退至 `NSRange(location: 0, length: 0)`（MarkedText 起点）再次向宿主请求，若仍不可用则复用最近有效会话锚点（`lastCompositionCaretRect`）或屏幕可视安全区兜底。
3. **异步重锚（Async Re-Anchor）**：
   - 部分 Web/Electron 宿主在 `setMarkedText` 同步返回前尚未完成 DOM 排版，首次查询可能得到旧位置或 `.zero`。在安全的前提下安排主线程下一 RunLoop 帧异步重查并校验归属与组合代际（`compositionGeneration`），平滑修正面板锚点而不闪烁。
4. **抬升悬浮窗层级（`usesElevatedOverlayWindowLevel`）**：
   - 当 `HostCompatibilityProfile.usesElevatedOverlayWindowLevel == true`（Spotlight / Raycast / Alfred / LaunchBar）或宿主自身 `clientWindowLevel >= .popUpMenu` 时，`effectiveWindowLevel(for:elevatedOverlay:)` 将面板层级抬升至 `.popUpMenu + 1`（或 `clientWindowLevel + 1`，上限受 `.maximumWindow - 1` 约束），并在展示前显式中断渐变淡出定时器且调用 `orderFrontRegardless()`，保证候选窗在任意 Space 与系统浮层前稳定可见。

### 3.5 中英混输大小写安全性（EnglishMix Casing Safety）

- `EnglishMixEngine` 在匹配 `Resources/english_lexicon.json` 时使用规范化小写键检索（`normalizeKey`），同时保留词典标准大小写（如 `iOS`、`macOS`、`GitHub`、`API`）及用户输入首字母大写/全大写意图；
- 在拼音与英文混合切分、候选去重及 `PanguSpacing` 自动空格拼接过程中，确保大小写状态不会污染中文词条记忆（`UserLexicon`）或导致错误的全拼切分。

---

## 4. 自动化测试与不变量验证体系

在现有 `Tests/AetherKeyTests.swift`（116 项基准测试）基础上，构建三层自动化质量门禁：

### 4.1 八类高保真宿主模拟器（High-Fidelity Host Simulators）

在测试套件中扩展可编程 `MockTextInputClient` 行为模板，精确复现 8 类真实宿主怪癖：

1. **Cocoa 基准模拟器**：完整支持 `setMarkedText`、`selectedRange`、`attributedSubstring` 与标准 `firstRect`；
2. **Excel / WPS 单元格模拟器**：一旦在编辑中收到 `selectedRange()` 或 `attributedSubstring(from:)` 即标记掉格故障并丢弃会话；
3. **Electron / IM 模拟器**：`firstRect` 返回零高度矩形或延迟一帧更新，拒绝合成方向键；
4. **Terminal 模拟器**：屏蔽上下文文本查询，强制默认英文（除非用户配置覆写），忽略合成回退事件；
5. **JetBrains / Java IDE 模拟器**：零高度光标、`isTerminalApp == false` 验证、非阻塞快速输入序列；
6. **Spotlight / Raycast 系统浮层模拟器**：高窗口层级（`clientWindowLevel >= .statusBar`），验证候选面板层级抬升与前置可见性；
7. **远程桌面 / VM 模拟器**：无上下文可读、仅接受纯文本提交、禁合成成对事件；
8. **Custom Canvas / Secure Input 模拟器**：极简 `IMKTextInput` 实现 + `IsSecureEventInputEnabled` 开关模拟，验证无组词泄漏。

### 4.2 Bug 回归矩阵

每类历史或高发兼容性缺陷均固化为独立回归断言：

- Office/WPS `selectedRangeCallCount == 0 && attributedSubstringCallCount == 0`；
- `ContextDetector.shared.isTerminalApp(bundleIdentifier: "com.jetbrains.intellij") == false`；
- 控制器 `A` 与控制器 `B` 交叉输入双引号与局部 `resetState()` 互不串扰，而 `SmartPunctuation.shared.resetState()` 全局生效；
- 零高度光标矩形归一化后通过候选框定位，denormal / `NaN` / `(0,0)` 仍被严格拦截；
- 失活控制器无法关闭当前活跃控制器的 `CandidatePanel`；
- Private-Use 功能键（`0xF700–0xF8FF`）与带修饰键热键零泄漏；
- `mouseDown` / `didCommand` 打断组词后 `MarkedText` 与面板状态 100% 清空。

### 4.3 600+ 步确定性随机种子 Fuzz 不变量套件（Deterministic Seeded Fuzz Invariant Suite）

采用固定随机种子（可复现 PRNG）驱动 **600+ 步**混合事件流，包含：随机 ASCII 字母、数字、标点、Numpad 按键、Private-Use 功能键、Modifier 组合键、退格、`mouseDown`、`didCommand`、`activateServer`/`deactivateServer` 多客户端切换、8 类宿主轮换及设置项动态变更。每一步执行后强制校验以下核心不变量：

1. **状态一致性**：当内部拼音 `buffer` 为空时，宿主当前未提交 `MarkedText` 必须为空且候选面板不可见；
2. **索引边界安全**：`selectedIndexInPage` 与 `currentPage` 始终处于合法范围，永不发生数组越界崩溃；
3. **Office/Terminal 防护不变量**：处于 `avoidsSurroundingTextQueries == true` 宿主时，查询计数器增量恒为 `0`；
4. **合成事件安全不变量**：处于 `allowsSyntheticAutoPairEvents == false` 宿主时，不触发合成左移或成对前向删除；
5. **面板归属不变量**：非 `currentActive` 控制器永远不修改可见候选面板内容或将其错误关闭；
6. **确定性可复现**：相同种子在任意机器与并发调度下产出完全一致的状态轨迹与断言结果。

---

## 5. 里程碑路线图与发布验收清单

### 5.1 里程碑规划

| 阶段 | 目标与交付内容 | 退出标准（Exit Criteria） |
| :--- | :--- | :--- |
| **M1：架构画像与隔离底座** | 完成 `docs/ROADMAP_3.0.md`、`ContextDetector` 10 类 `HostCategory` 与 `HostCompatibilityProfile`、实例级 `SmartPunctuation` + 全局重置代际机制 | 原有 116 项单元测试 100% 通过，Swift 6.0 零并发警告 |
| **M2：面板几何与全宿主管线硬化** | 完成 `CandidateCaretGeometry.normalizedCaretRect`、抬升浮层窗口层级、Active-Owner 面板守卫、零漏键按键分流与异步重锚 | 8 类高保真模拟器单元测试全部通过 |
| **M3：Fuzz 不变量与边界压测** | 落地 600+ 步确定性 Fuzz 不变量测试套件与 Bug 回归矩阵，修复全量暴露的极端状态转换缺陷 | 连续多组种子 600+ 步 Fuzz 零失败、内存与主线程耗时稳定 |
| **M4：真机跨宿主验收与发布收尾** | 更新版本号至 `3.0.0`、在真实 macOS 宿主机及 VM 中完成 8 类代表应用实测、签名公证、官网/Appcast 更新、应用内升级验收与环境清理 | 全部真机验收项通过，且严格完成磁盘清理与产物复验 |

### 5.2 发布验收清单（遵循 `AGENTS.md` 发布与磁盘清理规范）

在正式宣布 AetherKey 3.0.0 发布完成前，必须逐项核对并执行：

1. **构建前检查**：盘点当前项目构建产物磁盘占用与本机可用空间；空间不足时先清理已确认可删除的旧中间产物，禁止继续堆积。
2. **构建、测试与真机矩阵验收**：
   - 运行 `xcodebuild -project AetherKey.xcodeproj -scheme AetherKey -configuration Debug test` 确认全量单元测试（原 116 项 + 新增兼容性/Fuzz 套件）全部通过；
   - 在真实环境抽检 8 大类代表宿主（Cocoa Notes、Excel/WPS、Chrome/微信/飞书、Terminal/VS Code/Cursor/Antigravity、IntelliJ IDEA、Spotlight/Raycast、RDP/Parallels/RustDesk、密码框）。
3. **签名公证与发布分发**：完成 Developer ID 签名与 Apple 公证（Notarization）、Sparkle `appcast.xml` 与官网下载信息更新，并使用上一正式版本（`v2.0.5`）基线验证应用内增量升级流程通过。
4. **发布后必须执行的磁盘清理与环境恢复（`AGENTS.md` 强制要求）**：
   - 清理前逐一列出具体路径并核查实际内容、归属与用途，记录占用大小（禁止仅凭名称、版本号或宽泛通配符递归删除）；
   - 清理确认归属本项目且不再使用的旧预览包、旧构建中间产物、解包测试 App、临时 DMG 挂载目录（须确认已 `hdiutil detach` 卸载）、重复下载/解压副本、测试夹具、残留测试进程及 VM 临时文件，并恢复测试修改的用户偏好设置；
   - 严格保留源码、Git 历史、历版正式安装包与正式源码归档、签名公证记录、验收报告、发布截图，以及签名密钥/凭据；保留 `v2.0.5` 正式安装包以便回归与回滚；
   - 发布收尾复验：确认保留产物可用、临时挂载已卸载、测试进程已退出、VM 环境已恢复，并报告具体清理路径、实际释放空间及当前磁盘剩余空间后，方可宣告 3.0.0 发布流程完成。
