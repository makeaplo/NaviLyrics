**NaviLyrics 项目增量诊断 · 2026-10-10**

报告整理于 2026-10-10；下列构建和模拟器验证执行于 2026-10-09。

更新：本报告保留修复前的证据与源码行号。随后已按用户要求完成一批修复，当前实现与 61 项测试、Release 构建结果见 [REPAIR-AND-UX-2026-10-10.md](REPAIR-AND-UX-2026-10-10.md)；下列缺陷清单不应直接当作当前未修复列表。

本次检查基于 `master` 的 `d66b0e0`，包含工作区已有的 RootView、PlayerStore、LibraryArtwork 修改及新增的 ArtworkImageRepository。本次诊断没有修改业务代码。旧审计中的历史快照不作为当前缺陷的证据。

结论：当前能够编译并通过既有单元测试；主要缺口是异步操作与状态的一致性、播放边界场景，以及测试尚未覆盖的实际网络策略。应先处理收藏、账号切换和播放恢复，再扩大功能或重构歌词界面。

本次验证结果：

| 检查 | 结果 | 解释 |
| --- | --- | --- |
| 当前工作区完整 Unit Test | 29 项通过，0 failures | iPhone 17 Simulator / iOS 27.0 / Xcode 27.0 |
| 无签名 iOS Release Build | BUILD SUCCEEDED | 没有打包、签名分发或发布 |
| 临时副本中的 4 项缺陷回归断言 | 4 项均失败，均为预期断言失败 | 分别确认两类收藏错误、锁屏命令状态错误和恢复进度归零；不是编译或测试环境失败 |
| 临时副本中的 ATS 诊断 | 1 项通过 | 确认普通域名 HTTP 被当前策略以 `NSURLErrorDomain -1022` 拒绝 |
| `git diff --check` | 通过 | 工作区已有变更无空白错误 |

复现测试仅保存在 `/private/tmp/NaviLyrics-Audit-20261009-snapshot/Tests/AuditRegressionTests.swift`，未加入原项目 Test Target。测试使用替身响应和隔离的本机状态；ATS 检查访问无效测试域名，不携带账号凭据。未连接真实 Navidrome，未完成真机后台、锁屏或弱网验收。界面问题以下明确标为代码审查结果。

**优先处理的问题**

1. **P1 · 收藏刷新会覆盖刚完成的取消收藏操作。已运行测试复现。**

   [FavoritesStore.swift](../Core/Library/FavoritesStore.swift) 第 39、53、88、105 行：`refresh` 与 `toggle` 只用同一个账号 revision 校验，没有处理同账号内的请求先后关系。先挂起返回旧收藏列表的刷新，再取消歌曲 A 的收藏并确认成功，最后放行旧刷新，A 会重新显示为已收藏。服务端已经取消，但本机显示相反；再次点击还可能发送与用户意图不符的操作。

   建议把账号隔离与收藏修改版本分开，合并刷新快照与尚未被该快照包含的修改，或安排写入完成后的可靠重读。不要简单取消所有并发收藏操作。验收应同时覆盖收藏、取消收藏、多个不同歌曲同时修改和刷新晚到。

2. **P1 · 单曲收藏操作被误当作完整收藏列表。已运行测试复现。**

   [FavoritesStore.swift](../Core/Library/FavoritesStore.swift) 第 67、113 行：首次全量收藏还没有成功加载时，对 A 执行一次收藏就设置 `hasLoaded = true`。此后其他歌曲不再使用各自的服务器 `isStarred` 标记，而只查询此时可能只有 A 的 `songs` 数组。原本已收藏的 B 会显示为未收藏，点击时可能发出 `star` 而不是 `unstar`。

   建议只在成功获取完整快照时标记全量已加载，并独立维护单曲操作结果。验收包括首次加载失败后收藏歌曲、首次刷新仍在进行时操作，以及其他已收藏歌曲的状态。

3. **P1 · 账号切换仍有旧异步操作写入播放器的入口。代码审查确认缺少隔离，尚未做界面复现。**

   [LibraryQuickActions.swift](../Features/Library/LibraryQuickActions.swift) 第 85、143、149、158 行：专辑快捷操作用未保存的 `Task` 发起请求，返回后直接调用全局 `player.load` 或 `enqueue`。这些任务没有绑定视图生命周期，也没有在写入前检查当前账号。`Task.checkCancellation()` 不会自动让这种任务随页面销毁而取消。

   触发路径是 A 账号发起慢速“播放专辑”请求，在结果返回前更换为 B 账号，旧请求随后完成。代码允许其把 A 的流地址和歌曲放入 B 当前使用的播放器；若 B 的持久化作用域已经建立，队列也可能被记到 B 下。已有账号隔离测试覆盖目录、收藏和存储键，没有覆盖这个入口。

   建议在操作完成应用结果前校验账号与连接 generation，并由操作所有者持有、取消任务。播放器接受来自异步操作的队列时，也应检查预期账号。用延迟 transport 验证切换与退出后旧操作都不能重新启动播放。

4. **P1 · 普通 HTTP 域名支持与实际 ATS 策略不一致；旧审计的“全局放开 HTTP”结论需要修正。已运行诊断确认。**

   [Info.plist](../Config/Info.plist) 第 25 行同时设置 `NSAllowsArbitraryLoads = true` 与 `NSAllowsLocalNetworking = true`。Apple 说明，iOS 10 起后一个键的存在使前一个键按默认 `false` 处理，因此不能将此配置解释成全局关闭 ATS。[Apple：NSAllowsArbitraryLoads](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowsarbitraryloads)。

   当前应用宿主内对 `http://navilyrics-audit.invalid/rest/ping.view` 的无凭据请求实际返回 `-1022`。这与 [LoginView.swift](../Features/Authentication/LoginView.swift) 第 176 行的广义 HTTP 支持提示不一致。[NavidromeSession.swift](../Core/Subsonic/NavidromeSession.swift) 第 233 行还会把没有协议的普通域名自动补成 HTTP，使输入域名的用户更容易遇到此问题。

   建议先明确支持的地址种类与传输策略，普通域名优先引导 HTTPS，并针对允许的 HTTP 场景提供准确提示。不要为修复兼容性直接扩大所有网络例外。局域网 HTTP 的明文传输风险与 Keychain 失败后密码降级到 UserDefaults 的风险仍需分别处理，不能用“没有全局关闭 ATS”推断它们已经消失。

5. **P2 · 服务端未给出时长时，已保存的播放位置被恢复成 0。已运行测试复现。**

   [PlayerStore.swift](../Core/Playback/PlayerStore.swift) 第 57、289、337、712 行：持久化记录读取不可变歌曲元数据中的 duration；AVPlayer 探测出的真实时长只更新播放器字段。恢复时又把位置限制在元数据 duration 内。种子记录 `duration = 0, progress = 12` 恢复后，实际 `progress = 0`。

   建议区分“未知时长”和“零长度”，使用媒体已解析时长更新持久化信息，并在 ready/seek 完成后校准位置。验收覆盖无时长、错误时长、已到结尾和慢速媒体准备，而不仅是正常的 180 秒测试数据。

6. **P2 · 队列排序存在分组边界错误，且锁屏命令状态未同步。后半项已运行测试复现。**

   [PlayerView.swift](../Features/Player/PlayerView.swift) 第 573 行：拖到当前分组末尾时，总是把目标映射到整个 `queue.count`。例如 `[A,B,C,D]` 当前播放 C，把“已播放”分组的 A 拖到 B 下方，会映射为 `[B,C,D,A]`，A 被移到待播末尾，而不是预期的 `[B,A,C,D]`。

   [PlayerStore.swift](../Core/Playback/PlayerStore.swift) 第 420 行：`moveQueueItem` 更新索引后没有像删除队列一样刷新远程命令可用状态。测试中播放器已变成 `canPlayPrevious = false`，系统 `previousTrackCommand.isEnabled` 仍为 `true`。

   建议按照分组尾边界换算目标索引，并统一在队列变更后更新系统命令。补充已播放、待播分组首尾移动及当前曲目索引不变性的回归测试。

7. **P2 · 推荐“刷新”可能只读回原缓存，时间变化也不能让缓存过期。代码审查结果。**

   [ForYouView.swift](../Features/Library/ForYouView.swift) 第 45、126、178、208 行：按钮只增加 `recommendationReloadRevision`，重新执行时仍是默认 `force = false`。缓存匹配检查使用的音乐库与行为签名没有这个 revision，因而命中旧结果后立即返回；下拉刷新才会传 `force = true`。

   [PersonalizedRecommendationEngine.swift](../Core/Library/PersonalizedRecommendationEngine.swift) 第 328、464 行：快照保存了 `updatedAt`，读取没有时效判断。评分中的七天排除、重访奖励等依赖当前时间，但签名不变时不会重新计算。

   建议使显式刷新真正绕过或失效缓存，并给时间相关评分定义刷新周期。验收同时检查按钮刷新与下拉刷新、跨天重访，以及失败后的“重试”是否真实重试。

8. **P2 · 迷你播放器没有在导航详情页常驻的位置。代码审查结果，界面待验收。**

   [RootView.swift](../App/RootView.swift) 第 116、136、156 行：`BottomAccessory` 位于 NavigationStack 的根 VStack 内，而专辑、艺术家与歌单详情由独立导航目的地替换根内容。详情自身没有迷你播放器装配。建议在演示模式检查“进入专辑 → 播放 → 收起全屏播放器 → 再次打开播放器”，确认是否必须先返回根页面。

   若产品要求浏览详情时仍能暂停与重开播放器，应把底部播放控件装配到导航栈外层，并为列表正确预留空间。

9. **P2 · 封面整合只完成了一部分，资源上限尚未建立。代码审查确认缺口，实际内存影响待测。**

   [ArtworkImageRepository.swift](../Core/Playback/ArtworkImageRepository.swift) 已让列表与锁屏共享同一 URL 的请求，这是实际改善。但缓存没有 `countLimit`、`totalCostLimit` 或图片 cost；没有明确降采样及响应大小限制；消费者取消不会传递给 `pending` 中的独立任务；也没有最后一个消费者离开后的取消策略。

   [PlayerView.swift](../Features/Player/PlayerView.swift) 第 124 行的背景仍使用 AsyncImage。不同封面尺寸和重新登录后的认证参数会生成不同 URL，因此 URL 去重不等于按账号、封面 ID、像素尺寸进行资源管理。NSCache 可受系统内存压力驱逐，这不是已证明的内存泄漏，但仍缺少可预测的资源预算。

   建议统一背景与缩略图路径，定义图片成本、目标像素、并发上限及订阅取消。用大量封面快速滚动、换歌与退出场景测量峰值内存、未使用请求数和主线程耗时。

10. **P2 · 大库加载与媒体状态处理仍有主线程压力。代码路径及运行警告已确认，卡顿程度待测。**

    [project.pbxproj](../NaviLyrics.xcodeproj/project.pbxproj) 第 293 行设置默认 MainActor。网络 I/O 本身会挂起，但 [SubsonicClient.swift](../Core/Subsonic/SubsonicClient.swift) 第 841 行的 JSON 解码、歌词解析/排序、推荐评分以及队列定期全量 JSON 持久化仍在该隔离环境内执行。歌词的 2,000 行限制是在完整解析后截取，不能限制此前所有工作量。

    推荐仍需为每张专辑调用 getAlbum，最多四个并发减少等待轮数，不减少请求总量。候选曲目缓存位于 ForYouView 的 State 中，视图重新创建且推荐签名失效时仍可能重新聚合整库。

    本次测试还出现 AVAudioSession 同步 activate/deactivate 在主线程可能影响响应性的系统警告；对应 [PlayerStore.swift](../Core/Playback/PlayerStore.swift) 第 865、885 行。警告不等于已经测出界面卡顿。

    建议先记录真实 NAS 下的推荐首屏时间、主线程最长任务、封面峰值内存与音频切换延迟，再决定拆分 CPU 工作、候选索引与音频会话处理的范围。

**上一轮仍未闭环的项目**

| 项目 | 本次源码确认的状态 |
| --- | --- |
| 演示有效播放时间 | 演示只推进 progress，没有增加 accumulatedPlaybackTime，不能产生正常的 qualified 事件 |
| 主动跳过记录 | 下一首会记录 skipped；上一首、选队列曲目、直接换队列仍不一致 |
| 推荐多样性 | 第二轮补齐仍绕过同艺术家两首限制 |
| 搜索完整性 | 仍固定 100 首歌曲、50 张专辑、50 位艺术家；歌单请求失败仍转为空结果 |
| 清除记录入口 | SettingsView 第 272 行仅按 history.items 是否为空禁用按钮；只有 skip 行为或推荐缓存时也无法通过该入口清除 |
| 刷新错误展示 | 专辑、艺术家及歌单页在已有数据时通常不展示刷新错误；部分取消分支还会跳过 isLoading 的复位 |
| 播放事件可靠性 | 历史与行为仍通过 RootView 的 onChange 读取单个最新事件；后台与连续事件需要专门验证 |
| 维护成本 | AppleMusicLyricsView 2,659 行、PlayerStore 1,118 行、SubsonicClient 1,037 行；应围绕已复现问题拆分可测职责 |
| 发布证据 | 本机测试已通过；本次没有验证远端 CI、真实服务、真机后台和弱网性能 |

不把离线下载、多服务器同时管理、云推荐、非中文界面等未承诺能力作为本次缺陷。现有本地化与许可证缺口可按产品分发范围另排优先级。

**建议实施顺序**

先修复两类收藏错误与异步账号隔离，并将临时复现转为正式回归测试；同时明确 HTTP 地址支持策略。之后处理播放恢复、队列排序和推荐刷新，再补齐播放器导航入口与事件链路。最后依据真实设备性能数据调整封面、候选曲目缓存与主线程任务，避免先做大规模外观或架构重写。

**验证命令与产物**

原项目完整测试：

```sh
xcodebuild -project NaviLyrics.xcodeproj -scheme NaviLyrics \
  -configuration Debug \
  -destination 'platform=iOS Simulator,id=31920FC8-FA65-4E77-A6F9-CC4EEB5CAB84' \
  -derivedDataPath /private/tmp/NaviLyrics-Audit-20261009-Debug \
  -resultBundlePath /private/tmp/NaviLyrics-Audit-20261009.xcresult \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  CODE_SIGNING_ALLOWED=NO test
```

原项目 Release：

```sh
xcodebuild -project NaviLyrics.xcodeproj -scheme NaviLyrics \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath /private/tmp/NaviLyrics-Audit-20261009-Release \
  CODE_SIGNING_ALLOWED=NO build
```

日志分别位于 `/private/tmp/NaviLyrics-Audit-20261009-tests.log`、`/private/tmp/NaviLyrics-Audit-20261009-release.log`、`/private/tmp/NaviLyrics-Audit-20261009-regressions.log` 和 `/private/tmp/NaviLyrics-Audit-20261009-ats.log`。

四项失败回归的结果包为 `/private/tmp/NaviLyrics-Audit-20261009-Regressions.xcresult`；ATS 诊断结果包为 `/private/tmp/NaviLyrics-Audit-20261009-ATS.xcresult`。它们是临时诊断产物，临时目录被清理后不保证保留。
