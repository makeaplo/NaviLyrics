# NaviLyrics 体验诊断与迭代路线图

> **后续开发请按[综合路线图](ROADMAP.md)执行。** 下文保留构建 8 的诊断、实验和当时的排期。首轮修复已装机，详见[真机验收](DEVICE-QA.md)和 [NAS 埋点核查](ANALYTICS-AUDIT.md)。

2026-12-12 · 0.7.0（8）· master / 61b3209 · 自用 iPhone 播放器

**先解决一件事。让最后一次明确操作生效。** 我按了暂停，就能放心摘耳机。我换到一张专辑，接下来就听这张专辑。我在找歌，点一下歌名不用每次都把播放页收回去。我主动选了封面，它就留在那里。

你会在接着听、连续挑歌、放着听和看歌词之间来回切换。四种用法都值得保留。我的判断是，最影响日常手感的是每次切换时都得重新确认“现在是什么状态，下一步会发生什么”。这是可检验的产品假设。下面把已经复现的错误、代码确定的行为和个人偏好分开。

## 01　先修会违背操作的错误

### 按过暂停，旧的“下一首”仍然能开播

用应用自带的演示曲目，给心动续播模拟了 80 毫秒等待。这个时长只是为了控制顺序。直接调用播放器的方法，检查当前曲目、播放状态和队列内容。

| 操作顺序 | 当前版实测 | 应有结果 |
|---|---|---|
| 播放 First Light，开启心动模式。在队尾点下一首，趁结果未回按暂停 | 暂停立即生效。结果返回后，当前曲变为 City Rain，播放状态又是开启 | 继续停在 First Light。可以备好下一首，等我决定何时播放 |
| First Light 的补歌请求还在运行，换到另一组 4 首歌 | 刚切换时是 4 首，旧结果回来后尾部多了 City Rain | 新队列仍是原来的 4 首，顺序不变 |

影响的是播放器内存里的待播队列，未改写服务器歌单。上述“开播”指播放器状态和曲目变化，演示模式不输出真实音频。这个问题需要碰到等待窗口，无法由此判断你遇到它的频率。

**为什么会这样**

1. [PlayerStore.swift 第 704–760 行](../../Core/Playback/PlayerStore.swift#L704) 用一个标志记住“选好歌后立即前进”。[暂停](../../Core/Playback/PlayerStore.swift#L1010) 停了当前播放，却没撤回这个请求。
2. [两种加载方式](../../Core/Playback/PlayerStore.swift#L250) 换掉队列时没有让旧补歌任务失效。结果回来先追加歌曲，最后才检查是否允许自动切歌。因此即使不会跳走，旧歌仍然能混进新队列。
3. [现有心动模式测试](../../Tests/V07FeaturesTests.swift#L181) 覆盖了开启、补歌、清空后再补和关闭。测试没有在等待中插入“暂停”或“换队列”。这解释了为何整套测试通过仍能复现错误。

**最小改法**

- 按暂停时取消待执行的自动前进。允许同一队列继续预取，但预取完成无权自行恢复播放。
- 每次替换整个队列，先取消旧补歌任务，重置等待标志和旧队列的排除记录。给每次补歌请求一个独立标识，返回后在清理任务状态、改队列、自动切歌之前先核对。旧请求连新请求的加载状态也不能清掉。
- 同一队列内正常切歌可以继续使用有效的预取结果。不要把“换一首”和“换了整个队列”当成同一件事。
- 正式落地再覆盖首页的“调频中”。[HomeView 第 587–626 行](../../Features/Library/HomeView.swift#L587) 取完素材后直接加载并展开。等待时若你已手选其他歌，旧的首页启动任务也应退出。这里是代码风险，未在实机复现。

**临时修复验证。** 仅在副本里实现上面前三条中的核心保护，把两个复现断言改为检查期望行为。结果是暂停后仍停在 First Light，换队列后与原先选中的 4 首完全相同。原有 132 项加 3 项临时测试共 135 项通过。详情见文末。首页启动、真实后台及连续开关心动模式还需单独验收。

## 02　每天反复出现的小阻力

| 当你想做什么 | 当前体验和依据 | 推荐的默认行为 |
|---|---|---|
| 在歌单里试几首 | [歌单](../../Features/Library/PlaylistsView.swift#L742)、[收藏](../../Features/Library/FavoritesView.swift#L87)、[搜索](../../Features/Library/SearchTabView.swift#L335)、[专辑](../../Features/Library/AlbumView.swift#L191) 点歌后都要求展开全屏。连续挑 5 首，要回到列表选下一首就要先收起 4 次 | 点新歌留在原列表，当前行给播放标记，底部更新。点迷你播放器看歌词。先用一轮真实使用验证会不会增加看歌词的负担 |
| 回到正在听的歌 | 播放器测试把进度推到 1:05，再走同一列表同一行的加载路径，变回 0:00。[队列当前行](../../Features/Player/PlayerView.swift#L1526) 也会重新加载 | 点同一个队列条目打开播放页，保留进度、暂停状态和手动插入的下一首。“从头播放”单独提供。重复曲目用条目标识区分 |
| 从首页选一首，接着放 | [为你推荐](../../Features/Library/HomeView.swift#L303) 只加载单曲，[最近常听](../../Features/Library/HomeView.swift#L343) 带上整组。关闭循环和心动时，演示测试中前者播完停止，后者从第 1 首自动到第 2 首。长按[立即播放](../../Features/Library/LibraryQuickActions.swift#L31) 也会替换成单曲 | 点击同类卡片都从该组所选位置开始。点击时固定这一组，推荐刷新不改变正在听的队列。“立即播放”改成插播一首后回原队列，或清楚写“只播这首” |
| 手动选择封面 | [切歌和初次展开默认切歌词](../../Features/Player/PlayerView.swift#L155)，有歌词时[封面空闲 8 秒自动返回](../../Features/Player/PlayerView.swift#L885)。无歌词会自动转封面 | 记住主动选的视图。无歌词只临时用封面。有歌词时按上次明确选择展示，不用新增设置页 |
| 清空接下来要听的歌 | [清空待播队列](../../Core/Playback/PlayerStore.swift#L936) 随即触发补歌，现有测试还专门确保会重新填满 | “清空待播并停在本首”和“换一批推荐”分开。前者暂停本轮自动补歌，后者才重新填充 |
| 点随机，再切回顺序 | [专辑](../../Features/Library/AlbumView.swift#L203) 和[歌单](../../Features/Library/PlaylistsView.swift#L752) 先自行打乱数组。[播放器](../../Core/Playback/PlayerStore.swift#L271) 另外维护持久随机开关。顺序已乱时开关仍可能显示关闭 | 入口传原始顺序和本次播放方式，由播放器只打乱一次。关随机后回到原序，保持当前歌曲和手动待播项 |

**建议先做的交互试验**　同一个歌单，第一轮连续试听五首，第二轮专门点一首看歌词。目标是第一轮不必收起全屏，第二轮最多多点一次，且点正在播放的歌曲不会从头来。如果你每次点歌几乎都会再展开，保留“点歌直接看歌词”作为你的个人默认。没有必要先做一堆偏好开关。

### 现有界面里哪些值得保留

| 主页 | 歌词 | 封面 |
|---|---|---|
| ![演示主页](home.png) | ![演示歌词](lyrics.png) | ![演示封面和返回倒计时](cover.png) |
| 继续播放已在底部。可在暂停时补上来源和时间，周报下移到常听之后 | 当前行、译文和播放控制已经突出。保留这个阅读区域 | 保留封面与常用动作，移除自动返回倒计时。未配置 AI 时把配置提示收到更多菜单 |

截图来自临时副本自动进入演示模式。曲库只有 6 首，历史人为填充，推荐张数、播放时长和封面都不代表真实音乐库。队列截图没有可靠捕获，因此队列建议依据代码和状态测试。此前旧版反馈的底部遮挡仍需在真机滚到末尾复测。当前版本的[收藏取消回归测试](../../Tests/FavoritesRegressionTests.swift#L87)已通过，本轮不把这两项列作当前版本已复现错误。

## 03　畅快感还要看等待发生在哪里

**打开应用接着听。** [恢复连接](../../Core/Subsonic/NavidromeSession.swift#L104) 可能先探测局域网，再等验证和[首批专辑](../../Core/Subsonic/NavidromeSession.swift#L277)，连接成功后 [RootView](../../App/RootView.swift#L96) 才恢复上一次队列。可先显示本账号的本地曲目和进度，连接成功即可响应播放，把目录加载移出关键路径。登录失效时给明确的重连入口。仍以暂停启动。

**无损歌曲进度丢失有一个明确边界。** 对注明 FLAC 且没有本地 ALAC 缓存的远程流，[当前策略](../../Core/Playback/PlayerStore.swift#L508) 为避免声音与歌词错位，从零开始。[已有测试](../../Tests/PlayerRegressionTests.swift#L252) 保存 95 秒后明确期望恢复为 0 秒。保留防错位策略，另外保存原位置，显示“上次听到 1:35”，本地文件准备好且用户仍有需要时再提供跳转。切勿后台准备好就突然跳走。另需排查[历史入口](../../Features/Library/HomeView.swift#L629) 重建歌曲时未带格式、码率，会让同一首歌从不同入口走不同的缓存判断。

**点歌后启动。** 心动模式已有收藏或推荐时，也会[串行请求最多 6 张专辑](../../Features/Library/HomeView.swift#L602) 后再启动。优先播放一首现成候选，后续异步补齐。没有候选时限制并发，第一首可用就启动。超时明确允许取消。实际耗时需要在自己的 NAS 上测。

**大队列。** [全部歌曲](../../Features/Library/ContentView.swift#L578) 先为全列表生成播放与封面地址。[强制保存](../../Core/Playback/PlayerStore.swift#L595) 会把[整张队列重新编码](../../Core/Playback/PlaybackPersistenceStore.swift#L200)，暂停及换曲也走这条路径。用同一台模拟器的 Debug 构建，构造带封面的假歌曲，测了地址映射、生成条目标识和一次完整快照。每档 4 次，去掉首轮，取后 3 次的范围。

| 合成歌曲数 | 三步合计，毫秒 |
|---:|---:|
| 100 | 1 |
| 1,000 | 11 |
| 5,000 | 53–56 |

这是同步工作量的对比，不含网络请求、界面渲染、真实音频解码，也不能当成你手机从点歌到出声的时间。先在真机分别测点击到选中、选中到声音开始。只有随队列长度明显变慢，才做当前与下一首优先生成地址、队列变化才写完整快照、普通切歌只更新游标。保留写入顺序校验，防止旧游标覆盖新队列。

**出门后切歌。** [网络监听](../../Core/Playback/NetworkPathMonitor.swift#L36) 只在不可达变可达时通知恢复。Wi-Fi 无缝切蜂窝未必触发。[换线路](../../Core/Subsonic/NavidromeSession.swift#L134) 替换连接客户端，现有队列仍可能携带旧地址。真机先测家中 Wi-Fi 建队列，保持播放出门，连续切三首。若复现，再按当前线路为未来曲目重新生成地址并更新预加载，避免打断当前仍可播放的曲目。

## 04　原始开发顺序（已由综合路线图更新）

以下按可单独验收的迭代排序，版本名是建议。每轮都能单独停下来试用。前三轮先冻结新增入口。

| 顺序 | 这轮只解决什么 | 通过条件 |
|---|---|---|
| P0 · 0.7.1 | 暂停、换队列、关闭再开启心动模式时，撤销过期任务 | 用可控的异步返回顺序测试。暂停后不复播，换队列不混歌，旧请求最后返回不清掉新任务。正常播到末尾仍能接下一首 |
| P1 · 0.7.2 | 列表点歌行为一致，保留进度和手选视图 | 连选 5 首，收起全屏 0 次。重选当前条目不归零。手选封面，等待 30 秒并切两首仍是封面。主动切回歌词正常 |
| P1 · 0.7.3 | 统一推荐、插播、清空和随机。首页“开始心动播放”和队列“播完自动续播”分开命名 | 推荐第 2 首之后是第 3 首。插播后回到原队列。清空不会自己长回来。关随机可回原序。正在播放的下一首在队列中能一眼确认 |
| P2 · 0.8 | 用真机数据决定先优化冷启动、首声、无损续听还是网络切换 | 同一手机、同一批歌、同一网络对照旧版。记录每组 10 次的中位和最慢值。验证锁屏、蓝牙、切网、缓存命中及未命中。若实际断流，立即提前到 P0 |

**给下一次 AI 开发的任务边界**　先只做 0.7.1。先写会在旧版失败的测试，用受控的异步挂起与释放替代固定等待。让播放器负责“还有没有资格修改队列”，让页面只表达“我要听什么”。不要顺便改推荐算法、首页布局或服务端歌单。每轮交付要能演示原来怎么失败、现在如何通过、原来正常的连续播放有没有退化。

## 验证范围

Xcode 27.1，iOS 27.0，iPhone 17e 临时模拟器。按当前工程与实际挂载的 HomeView 检查，README 中的版本概览仍写 0.3.0。原版 132 个测试全部通过。补充的 3 个临时测试分别检查队列语义、延迟请求和合成数据耗时。它们在副本中运行，原版的复现断言用于确认旧行为存在。

本次未连接个人 NAS，未测试真机持续播放、实际出声和蓝牙中断。没有查看个人听歌数据，也没有改应用源码、测试目标、服务器歌单或设置。

## 附录　实验记录与参考改动

下面的补丁仅描述播放器实验，未应用到工作区。测试用演示歌曲和独立偏好存储，补歌提供方等待约 80 毫秒再返回 City Rain，启动后约 10 毫秒注入用户操作，约 220 毫秒后检查。两次运行都检查了相同的先后关系。正式测试应改用可控的异步返回顺序，避免依赖运行速度。

| 观察值 | 原版 | 临时修复 |
|---|---|---|
| 暂停后的播放标志和歌曲 | `true city-rain` | `false first-light` |
| 换歌单后的播放队列 | `["slow-orbit", "paper-moon", "soft-static", "homeward", "city-rain"]` | `["slow-orbit", "paper-moon", "soft-static", "homeward"]` |

<details>
<summary>展开查看临时副本中验证过的 Swift 改动</summary>

```diff
--- a/Core/Playback/PlayerStore.swift
+++ b/Core/Playback/PlayerStore.swift
@@ -160,7 +160,18 @@
     private var currentTrackSeekCount = 0
     private var currentTrackPauseCount = 0
     private var heartbeatReplenishTask: Task<Void, Never>?
+    private var heartbeatRequestID = UUID()
     private var heartbeatAdvanceWhenReady = false
+
+    private func invalidateHeartbeatRequest() {
+        heartbeatRequestID = UUID()
+        heartbeatReplenishTask?.cancel()
+        heartbeatReplenishTask = nil
+        isHeartbeatReplenishing = false
+        heartbeatAdvanceWhenReady = false
+        heartbeatRecentIDs.removeAll()
+        heartbeatStatusMessage = nil
+    }
     private var heartbeatRecentIDs: [String] = []
 
     init(defaults: UserDefaults = .standard) {
@@ -259,6 +270,7 @@
         persistPlaybackState(force: true)
         isRestoringPlayback = false
         restoreTimeoutTask?.cancel()
+        invalidateHeartbeatRequest()
         currentSourceContext = source
         originalQueueEntries = []
         queue = [song]
@@ -281,6 +293,7 @@
         }
         persistPlaybackState(force: true)
         isRestoringPlayback = false
+        invalidateHeartbeatRequest()
         currentSourceContext = source
         restoreTimeoutTask?.cancel()
         let entries = queue.map { (entryID: UUID(), song: $0) }
@@ -718,9 +731,11 @@
         let excludedIDs = Set(queue.suffix(36).map(\.id)).union(heartbeatRecentIDs)
         let startGeneration = playbackGeneration
 
+        let requestID = UUID()
+        heartbeatRequestID = requestID
         heartbeatReplenishTask = Task { @MainActor [weak self] in
             let additions = await provider(seed, recentWindow, excludedIDs)
-            guard let self else { return }
+            guard let self, !Task.isCancelled, self.heartbeatRequestID == requestID else { return }
             self.heartbeatReplenishTask = nil
             self.isHeartbeatReplenishing = false
 
@@ -1008,6 +1023,7 @@
     }
 
     func pause() {
+        heartbeatAdvanceWhenReady = false
         guard currentSong != nil else { return }
         if isPlaying {
             currentTrackPauseCount += 1
```

</details>
