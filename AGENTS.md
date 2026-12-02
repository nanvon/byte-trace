# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目定位

ByteTrace 是常驻 macOS 菜单栏的应用级流量统计工具（Swift 6 / SPM / macOS 26+，仅支持 Apple Silicon）。唯一数据源是系统只读命令 `/usr/bin/nettop`，数据写入本机 SQLite。不使用 Network Extension、不需要 root、不解析报文内容。

## 常用命令

```bash
swift build                                  # 构建
swift test                                   # 全部测试（XCTest）
swift test --filter UsageAggregatorTests     # 单个测试类
swift test --filter UsageAggregatorTests/testSamplesAcrossMidnightUseDifferentLocalDays  # 单个测试方法
swift run ByteTraceApp                       # 开发模式运行菜单栏应用
./Scripts/package_app.sh                     # 打包 dist/ 下的 .app / .dmg / .zip
```

调试探针（用 `:memory:` 数据库，**不写入正式 SQLite**）：

```bash
swift run ByteTraceProbe --duration 15 # 应用级采集
swift run ByteTraceProbe --accuracy    # 用 curl 直连／经系统代理各下载 20 MB，对照两个通道的计数（会产生真实下载流量）
swift run ByteTraceProbe --routes        # 在 --accuracy 基础上轮询 mihomo 连接表，再加一次经代理命中规则直连的下载，核对路径分类
swift run ByteTraceProbe --restart-check  # 两个外部通道同时采集，一个中途重启并做间隙补偿，对照不中断的通道（会产生真实下载流量）
swift run ByteTraceProbe --duration 300 --domains  # 观察现有流量，测量补充通道的域名字节覆盖率
```

`--accuracy`、`--routes` 和 `--domains` 以最后一行 `[result]` 和退出码汇报结果：0 为全部通过，1 为存在失败，2 为存在跳过且没有失败。`--domains` 默认每 2 秒轮询，可用 `--mihomo-interval 1` 对照。默认只输出统计数字，`--show-domains` 会显示流量最多的 10 个主域名。

`package_app.sh` 环境变量：`BYTE_TRACE_SIGNING_IDENTITY`（默认 `-`，ad-hoc）、`BYTE_TRACE_SWIFT_TRIPLE`（仅接受 `arm64` 目标，默认跟随 `Info.plist` 的最低系统版本）。

### Xcode 本地运行

`ByteTrace.xcodeproj` 只用于在 Xcode 里一键运行、查看完整 `.app` 形态（读取 `Packaging/Info.plist` 和菜单栏图标等资源，`swift run` 拿不到这些）：打开工程，选 `ByteTrace` scheme 和 My Mac，⌘R。两者共用同一个 bundle ID、偏好设置和 SQLite 数据库；数据目录的 `collector.lock`（`DataDirectoryLock`，`flock`）保证同一时刻只有一个实例采集，后启动的实例会等待并在另一个实例退出后自动接管。

- 应用 target 用 Xcode 同步文件夹引用 `Sources/ByteTraceApp/`，`ByteTraceCore` 通过本地 Swift Package 引用，Sparkle 通过远程 Swift Package 引用。新增源文件直接放进对应 `Sources/` 目录即可，不要手改 `project.pbxproj`。
- 共享 scheme 未配置测试 target；命令行构建、测试、CI 和打包仍使用 `swift build` / `swift test` / `package_app.sh`，不依赖这个工程。发布版本真值是 `Packaging/Info.plist` 的 `CFBundleShortVersionString`；直接用 Xcode 运行时，应同时保持 `CFBundleVersion` 一致。

## 架构：按接口拆分的双通道采集管线

ByteTrace 按 nettop 接口类型拆分成两个常驻通道，避免高功耗的全接口连接级采集：外部通道按进程汇总已定义的非回环接口；补充通道只读取 `loopback` 与 `undefined` 连接，用于补齐系统代理入口和 utun/TUN 应用侧流量。

- 外部通道：`nettop -c -n -P -d -x -L 0 -s 5 -t external -J time,interface,state,bytes_in,bytes_out`。`-P` 按进程汇总，覆盖 Wi-Fi／有线等已定义非回环接口上的直连和代理进程外层连接。
- 补充通道：`nettop -c -n -d -x -L 0 -s 1 -t loopback -t undefined -J time,interface,state,bytes_in,bytes_out`。连接级解析只保留两类应用侧流量：目标精确命中当前系统代理的 `lo0` 连接，以及具有明确本地／远端端点的 `utun*` 连接。1 秒采样用于减少短连接漏记，落库和 UI 刷新仍保持低频。

**已关闭连接的残差**：连接关闭后 nettop 的连接行立即消失，最后一个采样周期的字节只留在进程行里（实测经系统代理下载 10 MB，只读连接行记到 86%）。连接模式下解析器额外发出 `processTotals` 事件，`SupplementalResidualTracker` 用「进程行增量 − 该进程本帧全部连接行增量」得到残差；仅当该进程最近 30 秒的补充通道流量都属于系统代理 lo0 / TUN、且没有出现过被丢弃的本地 IPC 时，才记到其中字节最多的一类，否则不补。补记后 `--accuracy` 实测直连（TUN）和经系统代理都在 100.2% 左右（多出的是 TLS 开销）。外部通道的 `-P` 进程行本身就包含已关闭连接，不需要补。

**`-c` 是性能关键参数，不要移除**（man: "Less intensive use of the CPU - draws less often"）。在 `-L 0` 日志模式下它只跳过 curses 绘制，不改变采样周期与 CSV 输出：同时运行带／不带 `-c` 的两个补充通道 30 秒，帧数、有效行数、上下行字节完全一致（0.00% 差异），而补充通道 CPU 从 9.0% 降到 2.1%。这是实测结论而非文档保证，未来 macOS 升级后若出现帧率或数据异常，应优先排查这里。

系统代理端点通过 `SCDynamicStoreCopyProxies` 首次读取，并监听 `State:/Network/Global/Proxies` 变化；只接受启用的 HTTP／HTTPS／SOCKS 本机回环端点，因此不写死 `7890`。补充通道丢弃其他本地 IPC、无明确端点的广播／通配连接，并在进程归属后丢弃代理进程的 utun 镜像；代理外层流量仍由外部通道单独记录（`proxy:` appKey）、不反向抵扣、不计入应用总量，界面不展示。端点仅参与内存过滤，不落库、不展示。

### mihomo 连接表（可选）

设置「代理分流」默认开启时，`ByteTraceViewModel` 每 1 秒读取一次 mihomo 的 `/connections`，用应用侧本地端点（`metadata.sourceIP:sourcePort`，系统代理为 `127.0.0.1:端口`，TUN 为 `198.18.0.1:端口`）匹配补充通道的连接，按 `chains[0]` 把经代理流量细分为「代理节点」与「规则直连」（`DIRECT`）。只在最近 30 秒见过补充通道流量时才运行定时器：超过 30 秒没有补充通道流量就停掉定时器，下一帧补充通道流量到来时再启动，空闲时不产生唤醒。连接表只在内存里保留 120 秒。开启「记录访问的域名」后，匹配到的主机名（`metadata.host`，为空时用 `sniffHost`）连同其主域名按宿主和本地日汇总，写入本机数据库；应用详情按主域名排行，行内注明流量最多的主机名，悬停列出各主机名。记录默认关闭。轮询从 2 秒缩短到 1 秒后，活跃时每分钟最多从约 30 次请求增至 60 次，空闲时仍会停止轮询。`--routes` 实测（ClashBar，TUN 开启）：直连 curl 经 TUN 走节点、经系统代理走节点、经系统代理命中 `cn_domain` 规则直连三个用例，字节比值 1.002–1.006，路径分类 100% 命中。

- 控制器发现顺序：已识别代理进程的启动参数（`-ext-ctl` / `-ext-ctl-unix` / `-secret`，以及 `-f` / `-d` 指向配置的顶层 `external-controller` / `secret`）→ `/tmp/verge/verge-mihomo.sock` → `127.0.0.1:9090`；找不到时每 30 秒重试；新识别出代理进程时立即重新查找，避免启动后前 30 秒的经代理流量都记为「出口未知」。代理内核常以 root 运行，参数通过 `KERN_PROCARGS2` 读取。
- TCP 请求用不走系统代理的 `URLSession`；unix socket 用 POSIX 套接字发 HTTP/1.0，响应兼容 chunked。
- 读不到连接表时补充通道仍记 `proxied`，总量不受影响。代理外层流量不在界面上展示，不计入应用总量，也不用 mihomo 的总字节数修正 nettop 结果。

### 数据流（正式管线）

```
external nettop stdout (-P, external) ─┐
                                       ├→ NettopDelta（进程名 + 上下行字节）
supplemental nettop (loopback+undefined) ┘  → 系统代理/TUN 精确过滤 → 按进程和来源合并
  → ByteTraceViewModel.ingest()          NettopProcessToken 拆 pid → SystemProcessIdentityResolver
                                         → ProcessAttributionCache → AttributedProcess（宿主 appKey + 程序）
  → UsageAggregator.ingest()             内存中按 (day, 分钟桶, appKey, programKey) 合并
  → UsageAggregator.flush()              每 5 秒定时器触发，一个事务写入 SQLite
  → ByteTraceViewModel.refresh()         回读 SQLite 刷新 UI（仅在有界面可见时）
```

解析器在 `parseRow` 之前会预筛掉**零字节的连接行**（`canSkipZeroByteConnection`）。真实采集里 `Listen`、`udp4 *:*<->*:*` 通配和空闲连接占八成以上，它们在 `completeCurrentFrame` 里本来也会被 `downloadBytes > 0 || uploadBytes > 0` 丢掉，提前判断不改变任何产出。进程行不参与预筛——它们自身不产出流量，但决定后续连接行的归属。副作用：`frameCompleted` 的 `rowCount` 现在只统计有效行，该字段仅用于探针诊断日志。

### 帧与基线

- nettop 每个采样周期重复输出一次以 `time` 开头的表头行；解析器**靠下一个表头到来才结束上一帧**（`beginFrame` 内先调 `completeCurrentFrame`）。因此流中最后一帧只会在 `stop()` / `finish()` 时才吐出。
- **两个通道分别丢弃首帧**（`deltas = []`，仅置 `hasBaseline = true`）：`-d` 模式下首帧携带的是启动时刻的累计值而非增量。每次重启 nettop（重连、唤醒、网络切换）都会重新经历一次基线帧。
- **外部通道重启间隙补偿**（`NettopRestartGapRecovery`）：`-P` 基线是进程生命周期累计值，不同 nettop 实例之间一致，解析器在基线帧前发出 `baselineCaptured`，「新基线 − (旧基线 + 期间增量)」即漏记字节。只补上一轮见过的进程、停止到新基线不超过 60 秒、负值按 0、单进程按 10 Gbps 设上限；`start()` 时 `arm()`，`stop()` / `shutdown()` 释放数据目录锁时 `reset()`，避免另一个实例接管期间的流量被重复补记。`--restart-check` 实测：下载中途重启 3 秒，不补偿缺 63%–66%，补偿后缺 0.7%–1.1%（剩余是两个实例结束时采样时刻错开）。补充通道的重启间隙仍按已知取舍丢弃。
- 外部通道表头缺少 `time` / `bytes_in` / `bytes_out` / 进程列 → 全部采集停止且不再自动重连，避免写入脏数据。补充通道还要求 `interface`；仅补充格式不兼容时，外部通道继续工作并提示系统代理与 TUN 补充流量暂不可统计。
- 两个子进程都设置 `NSUnbufferedIO=YES`：`-L 0` 输出到普通 Pipe 时默认会整块缓冲，精简 `-J` 列后低流量场景可能长时间收不到完整帧；禁用子进程 stdio 缓冲可按各自采样周期逐帧交付。
- 父进程读取 stdout 使用 POSIX `read()`；不要改回 `FileHandle.read(upToCount: 64KB)`，后者在低输出的 `-P` 通道上可能等到大块数据或 EOF 才返回，导致 UI 长时间收不到帧。
- **两个子进程的 stdin 都必须是父进程持有的空 `Pipe`**（`T0` 修复，勿改回 `/dev/null`）：nettop 是 curses 交互程序，会 poll stdin 等按键；`/dev/null` 永远立即可读并 EOF，导致 poll 死循环、子进程空转占满一个多核心（实测 124%–139% CPU）。空 pipe 写端被父进程持有且永不写入，stdin 永远不就绪。

## 进程归属（Attribution）

每个进程归到「宿主 + 程序」两级（schema 12 起，2026-11 上线）。宿主是 `appKey`，程序是 `program_key`（空串表示宿主应用自身）。两者都是 SQLite 主键的一部分，**改动派生规则会切断历史数据的连续性**，必须同时在 `UsageStore.migrate()` 追加迁移。

**宿主**（`ProcessAttributor.attribute()`，命中即停）：

1. `proxy:<rule>`：代理内核，单独记录。
2. 附属应用（`ProcessAttributor.auxiliaryApplicationHosts`：GoogleUpdater → Chrome、EgoUpdater → ego lite、BobHelper → Bob、ChatGPT Computer Use → ChatGPT）归主应用，程序为 `bundle:<附属 bundle ID>`。主应用由解析器按 bundle ID 查到（`ProcessIdentity.delegatingApplication`）。新增附属应用加在这张表里，迁移也读它。
3. 可执行文件所在的最外层 `.app`：helper、扩展、应用内置工具都算应用自身（`bundle:<bundleID>`，无 bundle ID 时 `app:<bundlePath>`）。以下不算宿主：Xcode 工具链（`.app/Contents/Developer/`）、框架里的 `.app`（Homebrew 的 Python.app）、`~/Library/Application Support/` 下的附属包（Claude 桌面版内置的 Claude Code）。
4. 父进程链（最多 8 层，不含 launchd）上最近的 GUI 应用。终端、编辑器都算宿主；代理应用与 `com.apple.loginwindow`（`nonHostBundleIDs`）不算。
5. `ProcessIdentity.responsibleApplication`：`responsibility_get_pid_responsible_for_pid`（libquarantine 非公开接口，`dlsym` 查找）给出的负责应用，只接受 `.app`。系统 XPC 服务（`.xpc/Contents/MacOS/`，如 WebKit 网络进程、「自动填充」）算该应用自身；被 launchd 收养的子进程照常找程序。
6. 虚拟宿主（`VirtualHost`）：程序位于系统目录时为 `host:system`「macOS 系统」，否则 `host:other`「命令行工具」（launchd 直接启动的后台程序、解析前就退出的进程，以及迁移时没有记下宿主的旧命令行记录）。

**程序**：宿主之下由宿主或 shell 直接启动的那个进程，即父进程链中宿主以下最外层、不透明的一环（`transparentLauncherNames`：shell、login、sudo、env、tmux、zellij、caffeinate 等跳过）。它再调起的子进程都算它：opencode 调起的 curl 记 `command:opencode`，topgrade → opencode → curl 记 `command:topgrade`，Claude Code 调起的 gh 记 `command:claude`。程序位于宿主包内、或在宿主的 `Application Support/<bundleID|名称>/`、`.cache/<名称>/` 下（且不在 `.app` 里）时算应用自身，如 Raycast 内置的 node、magpie-bun。程序键：

- `command:<名称>`：`ExecutablePathNormalizer.programName`。先看 `commandName`：位于 `bin` / `sbin` 目录下的工具同名合并（`/usr/bin/curl` 与 Homebrew 的 curl、mise 与 fnm 的 node，Xcode 工具链的 `.app/Contents/Developer/…/bin` 也算）；几种固定布局按工具名合并：`libexec/git-core/` 下的 helper 记 `git`；`~/.local/share/<工具>/versions/`、Homebrew `Caskroom/<cask>/<版本>/`、`~/.<工具>/downloads/<工具>-<版本>…` 下的自更新 CLI 记工具名（Claude Code 的三种安装方式都是 `claude`）。其次是解释器名（Python.app → `python`），以及 `Application Support` 下 `.app/Contents/MacOS/` 的文件名、编辑器扩展目录（`~/.vscode/extensions/` 等）里的文件名。
- 解释器（node、nodejs、ruby、perl、php、python*；bun、deno 不算）按脚本命名：解析器经 `KERN_PROCARGS2`（`MihomoControllerDiscovery.processArguments`）读启动参数，`ExecutablePathNormalizer.scriptProgramName` 取第一个非选项参数。`python -m pip` 取模块名，`brew.rb` 记 brew，`node_modules/<包>/…` 取包名，`bin` 下的脚本取文件名，`index.js` / `main.py` 这类通用文件名取所在目录名，`-e` / `-c` 内联代码没有脚本名。
- `exec:<路径>`：其余可执行文件用 `ExecutablePathNormalizer.normalize` 后的路径：版本号目录（`2.1.314`、`v24.17.0`、`0.164.0-aarch64-apple-darwin`）、内嵌版本（`node-v22.22.2` → `node-*`）、16 位以上十六进制哈希与 UUID 目录折叠成 `*`。展示名优先用路径派生名（nettop 进程名最多 15 字符，自更新 CLI 的进程名可能就是版本号）。
- `process:<名称>` / `unknown:<FNV哈希>`：读不到路径的进程。

其他规则：

- 跨宿主的「程序」身份是 `programKey.isEmpty ? appKey : programKey`（`ProgramUsageRecord.programIdentity`），程序视图按它汇总。
- `ProcessAttributionCache` 以 `(pid, processStartTime)` 为键，规避 pid 复用；另记住每个 nettop 进程名最近一次解析成功的归属（含程序），进程在读到路径前就退出时沿用，同名不同路径取最近一次。名称映射落在 `process_names` 表（进程名 → `app_key` + `program_key`），启动时用 `rememberedProcessAttributions()` 预填：已记录的映射优先，其次按各应用、各程序可执行文件名的前 15 个字符推出。
- 常见系统守护进程的中文用途在 `SystemProcessDescriptions`（按可执行文件名匹配，mDNSResponder 标为「局域网/Bonjour」），用于副标题。
- **nsurlsessiond 无法归属到委托应用**：用后台 URLSession 实测，它的套接字 `epid` 是自己的 pid、`euuid` 是自己的二进制 UUID，nettop 不提供委托方信息，因此归「macOS 系统」并只显示用途说明，不要再尝试按 epid 拆分。
- 分类 `AppCategory`：`userApp` / `systemProcess`（可执行文件位于 `/System/`、`/usr/lib/`、`/usr/libexec/`、`/usr/sbin/`、`/sbin/`；`/usr/bin/`、`/bin/` 下是用户运行的命令行工具，不算）/ `proxyTransport` / `unclassified`。宿主与程序各有分类；分类只用于图标、用途说明、虚拟宿主选择和排除代理传输。
- 新增代理进程：在 `ProxyClassifier.defaultClassifier` 加一条 `ProxyRule`（可按 bundleID / 可执行路径 / 进程名匹配）。静态规则之外，补充通道里本地端点等于系统代理端点的 lo0 连接所属进程（代理监听端）会被自动登记为代理（`TrafficFilter.proxyListenerProcessTokens` → `ProcessAttributionCache.registerDetectedProxy`），路径持久化在 `UserDefaults` 键 `ByteTrace.detectedProxyExecutables`；代理内核常以 root 运行，lsof 看不到它的监听套接字，所以用 nettop 数据识别。代理流量**单独记录、不做反向抵扣、不计入应用总量、界面不展示**（总量卡片已有经代理流量）——UI 各处统一用 `category != .proxyTransport` 过滤，新增汇总逻辑时必须沿用。

## 存储

自己封装的 `SQLiteDatabase`（直接调 SQLite3 C API，无第三方依赖），WAL + `busy_timeout=5000` + `foreign_keys=ON`。路径：`~/Library/Application Support/com.nanvon.ByteTrace/usage.sqlite3`。

**打开失败**（`ByteTraceViewModel.openStore`）：`SQLiteDatabase` 把主结果码 `SQLITE_CORRUPT` / `SQLITE_NOTADB` 归为 `.corrupt`，`migrate()` 遇到更高的 `user_version` 抛 `.unsupportedSchema`，应用层用 `UsageStore.isCorruption` / `isNewerSchema` 判断。损坏时先临时获取数据目录锁（拿不到说明另一个实例在用，不动文件），`UsageStore.quarantineDatabase` 把主文件和 `-wal`、`-shm` 改名为 `usage.corrupt-<时间>.sqlite3` 保留在同目录，再新建空库并记 `database_quarantined` 事件，主窗口状态栏提示到用户点「知道了」。版本过新只提示升级，**绝不隔离重建**；权限、磁盘满等其他错误照旧报错。只覆盖打开与迁移阶段读到的损坏，运行期读取循环里的 `stepFailed` 不识别；旧文件不自动删除、不抢救数据。

八张表：`apps`（宿主：GUI 应用、虚拟宿主 `host:*`、代理 `proxy:*`）、`programs`（键 `program_key`，程序的展示名、分类、可执行路径）、`daily_usage`（键 `accounting_version`+`day`+`app_key`+`program_key`）、`usage_buckets`（键 `accounting_version`+`bucket_start`+`app_key`+`program_key`，分钟粒度）、`daily_route_usage`（键 `accounting_version`+`day`+`app_key`+`program_key`+`route`）、`daily_domain_usage`（键 `accounting_version`+`day`+`app_key`+`domain`+`host`+`route`，`host` 为空串表示没有记录到主机名）、`process_names`（键 nettop 进程名 → 最近一次解析到的 `app_key` + `program_key`，覆盖写入，只用于重启后预填名称缓存）、`collector_events`。`program_key` 为空串表示宿主应用自身。应用级查询（`dailyUsage`、`bucketUsage`）跨程序 GROUP BY；程序级查询是 `programUsage`、`bucketProgramUsage`、`programRouteUsage`，`bucketTimeline(programIdentity:)` 按程序身份过滤，都排除代理传输。

**流量路径**（`TrafficRoute`）：外部通道的非代理进程记 `direct`；补充通道（系统代理 lo0 / TUN utun）记 `proxied`，读到 mihomo 连接表时细分为 `proxy_node` / `proxy_rule_direct`。路径只写 `daily_route_usage` 一张旁表，`daily_usage` / `usage_buckets` 的总量与口径不变；代理传输不记路径。路径上线前的历史没有路径行，界面把「日汇总 − 路径合计」显示为「未区分」。「最近 1 小时」没有分钟级路径，按今天的拆分近似并注明。卡片标题与列表行的「走节点 X%」／「经代理 X%」只在已区分路径的流量里计算，且已区分部分不足全部流量的一半时不显示（`RouteBreakdown.Share.isRepresentative`），避免升级初期被「未区分」压成接近 0；覆盖不足 99% 时标题加「已区分部分中」。

**域名用量**：只统计开启记录后，经 mihomo 匹配到主域名的补充通道流量。短连接、仅有 IP 的连接、外部直连和开启前的历史流量可能没有域名。残差只在最近 30 秒仅出现一个域名且没有未知域名连接时归入该域名；主机名同理，只出现一个主机名时才记，否则主机名记空串。主机名由 `DomainName.hostname` 规范化（小写、去末尾 `.`），主域名由 `DomainName.registrable` 按内置公共后缀表归并；都不含网址路径、IP 和端口。schema 16 之前的记录只有主域名。域名日汇总随总量事务写入，长期保留，清空全部统计会一并删除。

**迁移**：`UsageStore.migrate()` 用 `PRAGMA user_version`（当前 `schemaVersion = 16`）做累加式 `if currentVersion <= N` 分支。新增表/列时追加一个分支、在块内 `PRAGMA user_version = N+1`，并同步 `UsageStore.schemaVersion`。版本 5 会删除已废弃的 `host_usage_buckets` 实验表；版本 6 为日汇总和分钟桶加入 `accounting_version`；版本 7 把带版本号的 `exec:` appKey 合并到归一化路径；版本 8 新增 `daily_route_usage`；版本 9 曾新增 `app_launchers`（版本 12 删除）；版本 10、11 曾按旧的「归到启动者」规则合并过历史记录并新增 `process_names`，那段合并代码已删除，正式库里合并过的数据不可还原。版本 12（`migrateHostsAndPrograms`，计划由 `hostProgramPlan(for:)` 生成）在一个事务里重建三张用量表加入 `program_key`，旧记录重新落位：应用记录的宿主就是它自己；嵌套在另一个 `.app` 里的归外层应用；附属应用归主应用、程序为它自己；`Application Support` 下的附属包与框架里的 `.app` 按程序处理，宿主是目录名对应的唯一应用（bundle ID 或展示名匹配），系统框架里的归 `host:system`，找不到时为 `host:other`；命令行记录（`command:` / `exec:` / `process:` / `unknown:`）按新规则重算程序键，有路径时按路径判断是否系统目录（旧版本曾把 `/usr/bin/` 标成系统进程），系统目录归 `host:system`，位于某应用数据目录（`Application Support/<目录>/`、`.cache/<名称>/`）的归该应用自身，编辑器扩展目录的归编辑器，其余以前没记下宿主，归 `host:other`「命令行工具」，不按最近一次启动者猜（`app_launchers` 只记了每个程序最近一次的启动者，且多是 opencode、pnpm 这类命令行工具）。`process_names` 同步改到新位置，`app_launchers` 删除，字节总量不变。这次重建在主线程打开数据库时执行，正式库（约 75 万行分钟桶）实测约 8 秒。版本 13（`mergeLegacyHost`）：开发期的版本 12 曾把这些记录放在单独的 `host:legacy`「历史记录」，并入 `host:other`（可执行文件在系统目录的归 `host:system`），同一位置的行累加合并。版本 14 创建空的 `daily_domain_usage`，无需搬运历史数据。版本 15 删除 `idx_usage_buckets_start`：它的列 `(accounting_version, bucket_start)` 是分钟桶主键的前缀，删除后各分钟桶查询改走主键索引，约束条件不变。版本 16（`migrateDomainHosts`）重建 `daily_domain_usage`，加入 `host` 列并纳入主键，已有记录的 `host` 记空串。旧口径标为 1 并保留，系统代理双通道口径为 2，当前系统代理＋TUN 补充口径为 3；查询只返回当前口径，避免新旧数据直接相加。

**写入是累加而非幂等**：所有 upsert 都是 `ON CONFLICT ... DO UPDATE SET x = x + excluded.x`。同一批聚合重复 flush 会双计。`flush()` 成功后必须清空 pending（现有代码已如此）。

**时间口径混用，改动前先确认字段类型**：`daily_usage.day` 是本地日历的 `yyyy-MM-dd` 字符串；`usage_buckets.bucket_start` 是 epoch 秒 `INTEGER`；`apps.first_seen_at` / `last_seen_at` 是 `String(format: "%.6f")` 的文本。

**保留策略**只删分钟桶表（`purgeBuckets`）并按 30 天上限清理 `collector_events`（`purgeCollectorEvents`），`daily_usage` 与 `apps` 不受影响；`clearAll()` 才清空全部表。大量删除后按需 `VACUUM`（阻塞操作，在后台队列执行，绝不在主线程）。

## 应用层

`ByteTraceApp` 用 `MenuBarExtra` + `.menuBarExtraStyle(.window)`，纯菜单栏形态由 `Info.plist` 的 `LSUIElement` 与 AppDelegate 里的 `setActivationPolicy(.accessory)` 共同保证。主窗口是独立的 `Window(id: "main")`。退出时 `applicationWillTerminate` → `ByteTraceViewModel.shutdown()` 落盘并只回收自己创建的子进程。

`ByteTraceViewModel`（`@MainActor`、`ObservableObject`）是唯一的编排者，持有应用级采集器、`UsageStore`、聚合器、定时器与生命周期监听。需要留意：

- **并发约定**：`NettopCollector` / `UsageStore` / `UsageAggregator` / `ProcessAttributionCache` / `SystemProxyEndpointMonitor` 都是 `@unchecked Sendable` + 锁；两个采集器分别在串行队列解析，回调经 `Task { @MainActor }` 跳回主线程。`SystemProcessIdentityResolver` 读 `NSRunningApplication` 时若不在主线程会 `DispatchQueue.main.sync`——不要从任何会阻塞主线程的路径调用它。
  `UsageStore` 用 **`NSRecursiveLock` 保护每个 public 方法**（可重入是因为 `dailyUsage(for:)` 转调 `dailyUsage(from:through:)`）。锁必须留在 `UsageStore` 这一层：`apply` 与 `purgeBuckets` 都是 `BEGIN IMMEDIATE … COMMIT` 的多语句事务，下沉到 `SQLiteDatabase` 的单条语句上保护不了事务边界。主线程落库与后台队列的保留策略共用同一个 sqlite3 连接，无锁并发会撞上 `cannot start a transaction within a transaction` **并真的丢样本**（见 `UsageStoreConcurrencyTests`）。
- **停止时的尾帧**：`collector.stop()` 解析出的最后一帧经 `DispatchQueue.main.async` 投递，`receive` 对主线程上的解析事件用 `MainActor.assumeIsolated` 就地处理，不再包一层 `Task`，否则会排到 `flushAfterStop` 的落库之后。`stop()` 的数据目录锁在 `flushAfterStop(releasingInstanceLock: true)` 落库之后才释放（其间又 `start()` 则保留），另一个实例接管前尾帧已写入。
- **两个通道独立重连**，退避均为 `[1, 2, 5, 10, 30]` 秒；睡眠/唤醒（`NSWorkspace` 通知）与网络路径切换（`NWPathMonitor`）都会先停两个采集器 + `flushNow()` 再走重连。
- **UI 刷新由 5 秒 flush 定时器驱动**（`flushNow()` 内部调 `refresh()`），没有独立的轮询。定时器带 `tolerance = 1`，允许系统合并唤醒以降低能耗；落库最多晚 1 秒，聚合结果仍在内存里，一条不丢。
- **UI 刷新受可见性门控**：`refreshIfNeeded` 在 `visibleSurfaceCount == 0` 时直接返回，菜单栏面板与主窗口各自用 `beginObservingUsage()` / `endObservingUsage()` 加减计数（`onAppear` / `onDisappear`），从 0 变 1 时立即补一次刷新。终止路径（`stop` / `shutdown` / 网络切换）传 `force: true` 绕过门控。采集与落库完全不受影响。
  **因此数据保留策略不能挂在 `refresh()` 里**——它已移到 `flushTimerFired`，否则无人打开界面时清理永远不会执行。
- **「今天」是双数据源**：汇总数字来自 `daily_usage`，趋势图来自 `usage_buckets`（`usesBucketSummary` 与 `usesFineGrainedTimeline` 两个开关分别控制）。「最近 10 分钟 / 1 小时」两者都用分钟桶，「本周 / 本月」两者都用日汇总。
- **nettop 的时间字段只有时钟没有日期**，`NettopSampleClock.date(for:)` 把「今天」的年月日嫁接上去；结果比当前时间晚 1 小时以上时回退一天，零点前采样、零点后处理的帧仍记入前一天。
- 设置持久化：`UserDefaults` 键 `ByteTrace.usageRetentionPolicy`（默认 90 天）、`ByteTrace.readsMihomoConnections`（默认开启）、`ByteTrace.recordsDomains`（默认关闭，仅在代理分流开启时有效）、`ByteTrace.detectedProxyExecutables`（运行时识别出的代理内核路径）、`ByteTrace.storageRecoveryNotice` / `ByteTrace.storageRecoveryFile`（数据库隔离后的提示与旧文件路径，点「知道了」清除）；登录时启动用 `SMAppService.mainApp`。
- **主窗口只有一个应用列表**（按宿主），默认显示前 20 个（`collapsedRowLimit`），其余折叠到「显示其余 N 个」，只多出一两个时直接全部列出；菜单栏面板默认 10 个。没有单独的程序列表：点击应用行在行下展开详情：趋势小图、一行上行/下行与直连/代理图例（与顶部总览共用 `LegendLabel`），宿主里运行过其他程序时再列出程序排行（前 8 个，其余合并为「其他 N 个」，「应用本身」单独一项；列宽与应用行对齐），最后是用途说明与路径。只有程序这类实体用列表行，比例用图例。界面各处上行在前、下行在后。菜单栏与主窗口的行副标题写「含 X、Y 等 N 个程序」。虚拟宿主用 SF Symbols 图标（`AppIconView`）。
- 导出 `formatVersion` 硬编码在 `exportCurrentRange(to:)`，结构变更时需同步 bump；当前为 7，含 `programUsage` 和 `domainUsage`（每个主域名带 `hosts` 明细，`host` 空串表示未记录主机名）。域名只在应用详情展开时查询，导出时按所选日期范围查询所有宿主。

## 代码风格约定

- **所有面向用户的文案、错误消息、`displayName` 兜底值都是中文**（如 `"未知进程"`、`"无法识别/其他"`）。
- **字节累加一律饱和处理**：`addingReportingOverflow` 溢出时取 `Int64.max`，仓库里有多处同名 `saturatingAdd` 私有辅助方法，沿用就近的那个而不是新造。
- `ByteTraceCore` 的 public 类型显式书写 `public init`，模型一律 `Equatable, Sendable`。
- 应用更新已使用 Sparkle 2.10.0；采集与存储不依赖第三方库。不要额外引入第三方依赖。

## 发布

版本号真值在 `Packaging/Info.plist` 的 `CFBundleShortVersionString`。发布时 git tag 必须是 `v<版本号>`，由 `Scripts/check-release-version.py` 在 CI 与 release 流程中强制校验；README 的 release badge 自动跟随最新 Release，不用手改。

- CI 与发布固定使用 Xcode 27.1（27A9275）和 macOS 27.0 SDK，运行要求为 macOS 26+、Apple Silicon。
- `ci.yml`：push main / PR 时并行跑两个 job——`meta`（Ubuntu，脚本与元数据校验）与 `check`（`xcode-27` 单台 macOS 串行完成编译探针 + `swift test` + release 构建 + plist 校验 + ad-hoc 打包校验；不再 debug 编译整个 App，实测拆成两台 macOS 会因 runner 争用/冷启动反而更慢更抖）；同一 PR / 分支连续推送取消旧运行，main 不取消；仅文档改动（`*.md`、`docs/`、`designs/`、`LICENSE`）不触发；SwiftPM 依赖层（`.build/checkouts|artifacts|repositories`）用 `actions/cache` 按 `Package.resolved` 缓存。
- `release.yml`：推 `v*` tag 触发，先校验版本和更新说明，再构建 Apple Silicon 产物、生成 DMG / ZIP / SHA-256 并建 Release；macOS 打包 job 复用 CI 同一个依赖缓存键。
- `package_app.sh` 显式传入链接 SDK 与最低系统版本，并在打包前校验 Mach-O 的 `sdk`、`minos` 和 `arm64` 架构，防止 SwiftPM 错写 SDK 标记造成界面外观差异。
- 全程 ad-hoc 签名，不使用 Developer ID 证书、不公证。

### 更新说明

每个版本的 Release 正文来自手写的 `release-notes/v<版本号>.md`，格式与撰写规则见 [release-notes/README.md](release-notes/README.md)。CI 会校验该文件存在且非空，缺失就直接失败、不创建 Release；正文原样使用，末尾由 workflow 自动追加 ad-hoc 签名放行说明，不用手写。这不是聚合 `CHANGELOG.md`，每个版本只留一份面向用户的说明。

### 标准发布流程（用户说「发版」时）

「发版」是预先授权的固定发布指令，出现这句话（或「发布一下」「发个新版本」等同义表述）时按下面四步顺序执行，**不用逐步等确认**：

1. **提交代码**：把工作区未提交的改动按仓库惯例的 commit message 风格提交；无关改动分开提交，不要混在一起。
2. **编写用户更新说明**：对比上一个 `v*` tag 与当前代码、提交和文档，只提炼真实、用户可感知的新增功能、问题修复、体验优化和必要注意事项；不要罗列 commit、文件、重构、CI 或版本号。创建 `release-notes/vX.Y.Z.md`。
3. **版本号 +1**：改 `Packaging/Info.plist` 的 `CFBundleShortVersionString`，patch 位 +1（如 `0.1.9` → `0.1.10`），除非用户明确要求升 minor/major；同时将 `CFBundleVersion` 更新为相同版本，供 Xcode 本地运行使用。版本号和 `release-notes/vX.Y.Z.md` 一起单独提交，message 形如 `chore: 发布 vX.Y.Z`。
4. **触发远程构建发布**：推送分支 + 打带 `v` 前缀的 tag 触发 `release.yml`：

   ```bash
   git push origin main
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

- tag 必须和已提交的 `CFBundleShortVersionString` 一致，tag 本身不改版本号，只是给已提交好的版本打标记；打错可撤销：`git tag -d vX.Y.Z && git push origin :vX.Y.Z`。
- `git push origin vX.Y.Z` 成功即代表本地发版操作完成；只汇报版本号、提交和 Actions / Release 链接，**不得主动查询、等待或轮询** CI、Release 或产物状态。只有用户明确要求「看进度」「确认发布成功」或「检查产物」时，才查询远端状态。
- 用户只说「打个正式版」而工作区本来就干净时，照样按这四步走，第 1 步无改动则跳过。

## 边缘目录

- `NetworkExtensionLab/` — **已冻结的研究工程**，独立 Xcode 项目（XcodeGen 生成），不在 `Package.swift` 里，不属于产品链路。除非明确要求，不要改动或尝试把它接入主应用。

图标资源的真实生产路径是 `Packaging/Resources/Brand/` 下的设计稿 PNG（`ByteTraceAppIconCentered.png` 1024x1024、`ByteTraceMenuBarIconSource.png` 199x199），经人工处理后手动导出为 `ByteTrace.iconset/` / `ByteTrace.icns` / `MenuBar/*.png|pdf`，不经任何脚本自动生成。曾存在的 `Sources/ByteTraceIconLab/` 图标生成工具与这条路径已脱钩（导出结果与实际图标资源存在几何差异），于 2026-08-03 移除，不要再新增或恢复。
