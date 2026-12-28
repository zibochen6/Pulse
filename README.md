# Pulse

Pulse is an early-stage, local-first macOS menu bar assistant for people who use AI services every day. The intended product brings AI usage status and daily to-dos into one quick daily entry point.

**Pulse 0.1.50** adds [focus sounds](#focus-sounds). Choose a local audio file, adjust its volume and preview five sounds for the end of a 30-minute session.

The usage indicator in the menu bar shows Codex. Select a provider to inspect its own usage, or connect an optional service from its status card. Tasks support independent tag lists, quick entry, daily repeat and deletion undo. Tasks stay on your Mac and API keys are stored in macOS Keychain. See [UI and interaction](docs/ui-layout-refactor.md) and [motion](docs/popover-motion.md) for the current behavior.

[View the earlier interface and 18-second demo](docs/media/ui-redesign/README.md) in English or Simplified Chinese. All preview values and tasks are clearly labelled sample data.

## Download and install

Download [Pulse 0.1.50](https://github.com/zibochen6/Pulse/releases/tag/v0.1.50)
for macOS 13 or newer (Apple Silicon and Intel). Open the DMG and drag Pulse
to Applications. Quit the previous Pulse instance before replacing it, then
launch `/Applications/Pulse.app`; its settings and task storage are retained.
The release publishes `Pulse-0.1.50.dmg` with a SHA-256 checksum for manual
installs, plus `Pulse-0.1.50.zip` and its checksum for the in-app updater. The
DMG and ZIP contain the same signed app.

This preview is signed with an Apple Development certificate, **not Developer ID
signed or notarized**. macOS may block first launch. If you trust the downloaded
build, use the available **Open Anyway** option in System Settings → Privacy &
Security after attempting to launch; follow [Apple's guidance](https://support.apple.com/102445)
and do not disable Gatekeeper. Source builds
remain available below. See [0.1.50 release notes](docs/releases/0.1.50.md) for
changes and current limits.

## Focus sounds

Open **Settings → General → Focus sounds** to choose a local MP3, M4A, WAV or AIFF file. Pulse keeps a copy on this Mac for offline use. You can move the original after import. No personal audio is bundled in the download. If this Mac already has a default rain loop, you can restore it after trying another sound.

Click the timer on Home to start. The background fades in, loops while the panel is closed and fades out when you stop. Drag **Background volume** at any time. It starts at 35% and remembers your choice. Zero mutes the background while leaving the completion sound available.

Choose **Glass**, **Tink**, **Ping**, **Bottle** or **Pop** and click **Preview** to hear it. Only a completed session plays the chime automatically. Click the timer again to end early without a chime. A session that expires during sleep chimes once on wake.

## Resource Monitor

Click the CPU and memory strip on Home, or open **Toolbox → Resource Monitor**. Select CPU, memory, disk or network to change the graph and sort order. Expand an app to inspect its processes or switch to **All processes** and search by name or PID. System CPU uses the whole Mac as 100%. Each process uses one core as 100%, so multicore work can exceed that value.

Live readings update while the pointer is over the table, but the rows stay in place. Click a row to hold its position after moving away. Choose **Resume sorting** to clear the selection. Without interaction the list reorders about every five seconds.

Click a spike on the graph to see the ranking at that time. **Locate** takes you to the same running instance in Live. Check its name, path and PID before choosing **Quit** for an app or **End** for a background task. If the request does not work, **Force Quit** requires separate confirmation and may lose unsaved work. Protected or unverified targets are read-only. Pulse never ends a task in response to a spike.

While Pulse is running and the Mac is awake, the monitor keeps five minutes of samples in memory, including when the panel is closed. It does not save the history to disk. A dash means no reading is available. Brief processes may finish between samples. Memory pressure describes the system as a whole. Disk rates cover readable process counters. Network totals use active Ethernet and Wi-Fi interfaces. Per-process rates can include local and proxy traffic, so their sum can differ from the interface total. Resource sampling is independent of website checks.

**Settings → General → Resource alerts** is off by default. Enable it to receive a local notification after one minute above 90% system CPU or at critical memory pressure. Each condition has a 15-minute cooldown. Clicking a notification opens the monitor.

## Network status on Home

Hover over the flag and time to see the public IPv4 or IPv6 address, system proxy and each site's time to first byte. Click to refresh. The green dot means under 500 ms, amber means 500–1500 ms and red means over 1500 ms. Gray means there are fewer than three valid samples.

Home shows the cached result first while the route is unchanged. By default, updates run only while Home is visible. **Settings → General → Background network checks** also allows updates with the panel closed. The normal interval is about a minute, rising to five minutes after five minutes of inactivity or in Low Power Mode with the panel closed. Checks pause during sleep and back off on repeated failures. Network changes invalidate cached addresses.

On Macs with the existing managed V2 selector, quit the standalone monitors before enabling the integrated mode. Set `defaults write dev.zibochen.Pulse integratedRouteMonitor -bool true` and relaunch Pulse. Use `false` to turn it off. Right-click the Home network badge for site checks, seven-day aggregates, pause and notifications. Quitting Pulse stops checks and failover. Longmao checks only raise alerts. After a confirmed crash, Pulse can reopen the official app in the background if its automatic and silent startup options are both enabled.

With a live managed Clash Verge rule-mode TUN and no competing system proxy, this mode reads local Verge profiles including connection credentials, updates the existing OVERSEAS_V2 inline selector and checks alternatives via the local core socket. It skips expired, exhausted and excluded nodes. Manual changes get a 15-minute hold. Credentials stay in local Verge configuration and memory. This mode does not create a selector or start a tunnel. The default mode leaves proxy configuration alone.

With Longmao Guard running on the matching local global proxy, Pulse can read recent measurements from its private local status files. The tooltip shows the source and individual sample times. These samples can come from different moments. Home requests a Cloudflare trace for the address when needed. If the data is missing, stale or for another route, or you click the indicator, Pulse checks Cloudflare, Google, YouTube, GitHub, ChatGPT and an Antigravity API host in parallel using the system libcurl. These checks use no account credentials. The median uses at least three valid times to first byte, including connection setup. A node ping, download throughput and account availability are separate measurements.

Cloudflare's trace endpoint reports the address and region it observes. Pulse only keeps the address in memory. Other destinations may use different exits under split routing. Pulse follows the system HTTP CONNECT or SOCKS proxy, or uses a direct request when no proxy is enabled. Failed proxy checks never retry directly. Automatic proxy scripts, discovery or inconsistent routes display an unavailable state.

## Automatic updates

Pulse 0.1.3 and later check the public GitHub latest-release feed about ten
seconds after launch and every six hours while running. Settings → Updates has
a manual **Check for updates** action, and automatic checks can be turned off there.
Draft and prerelease releases are ignored.

Before anything is staged, Pulse verifies the download over HTTPS, checks the
redirect hosts, compares SHA-256 against the release `.sha256` asset and the
GitHub asset digest, requires exactly one `Pulse.app` in the archive, checks
the bundle identifier and embedded version, and verifies the Apple code
signature (TeamIdentifier `9Y4B7WBUU2`, Apple Development authority). Any
mismatch discards the download and leaves the installed app untouched.

A verified update installs itself only when the popover and Settings are
closed, no unfinished task/settings draft remains and no local save is pending; otherwise a "Pulse 0.1.x is ready" banner with **Restart**
and **Later** appears above the task list, and quitting applies it. Task data,
existing preferences and Keychain items are not touched. The current app is
backed up to `~/Library/Application Support/Pulse/Backups/` and restored if
replacement fails; progress is logged to
`~/Library/Logs/Pulse/update.log`.

Updates work only when Pulse runs from a user-writable `/Applications/Pulse.app`;
development builds report that updates are disabled. Updates are enabled from
0.1.3 onward, so replacing 0.1.2 is a manual DMG install. The preview remains
Apple Development signed, not Developer ID signed or notarized. See
[the auto-update contract](docs/auto-update.md) for the verification chain and
failure behavior.

## Record your screen

1. Click **Screen Recording** next to the scissors on Home. Select one display, one window or a region on one display. Drag the region or resize it by its edges, then click **Done**. macOS may ask for screen recording permission. On macOS 14 or later, the system picker handles display and window selection.
2. Check **System Audio** and the folder, then click **Start Recording**. Sound defaults to on. Click the speaker before or during recording to mute or restore sound in the video. The Mac's playback volume and input device stay unchanged.
3. Click the red stop control in the menu bar. You can also reopen **Screen Recording** or use **Control–Option–Command–R** when the shortcut is available. Once Pulse has finished saving, use **Show in Finder** to locate the MP4.

Pulse remembers the folder you choose. The default is `~/Movies/Pulse/`. Filenames start with `Pulse-YYYY-MM-DD-HHmmss` and receive a numeric suffix when needed. If a destination drive is missing, reconnect it or choose another folder. The editor's Downloads selection rules stay separate.

A window recording follows that window. Audio may include other windows from the same app. A region records everything visible inside its bounds and may include sound from outside the rectangle. Muting replaces the corresponding system audio samples with silence before encoding. System audio can still reach memory while muted. Pulse never requests microphone access or uploads the video. A folder you choose may have its own sync service.

Pulse uses ScreenCaptureKit and hardware H.264 encoding at up to 30 fps within a 4K frame, with AAC for system audio. If the hardware encoder cannot handle the chosen size, try a smaller area. Locking the Mac or putting it to sleep ends the recording. Pulse tries to save the recorded portion and reports any interruption.

## Edit a recording

In **Settings → Recording edits**, choose a workspace that already contains the `talking-head-autoclip` project skill. The workflow uses its local Python environment at `~/.talking-head-autoclip/venv/bin/python`, FFmpeg, transcription model, and signed-in publishing profiles. These dependencies stay on your Mac. Set the model and reasoning effort here for future edits; the defaults are `gpt-6.2-sol` and `low`.

Click **Edit recording** to use the latest `rec_<digits>.MP4` or `IMG_<digits>.MOV` added to Downloads. Follow the five stages on Home, from source checks through transcription, edit review, media and covers, and platform drafts. A half-filled segment marks the current stage. The bar can move back during a retry and fills only after all four drafts are verified. Click the bar for elapsed time and the five latest timestamped activities. Finished media and the review page are under the workspace’s `output/` folder. Douyin, Xiaohongshu, Kuaishou, and Bilibili each have a separate draft status. You decide when to publish. Click **Done** on the Home result when you finish. Right-click **Edit recording** and select **Last editing task** to revisit it.

## Build and run

Requirements: macOS 13 or newer and Xcode 26.6 or a compatible Xcode version.

1. Open `Pulse.xcodeproj` in Xcode.
2. Select the `Pulse` scheme and **My Mac**, then Run.
3. Sign in to Codex if needed, then click the Codex icon in the menu bar. The Home popover shows Tasks first; click its compact Codex status for quota details, or the gear for Settings. Usage returns to Home; Settings opens in its own window and is also available with **⌘,**. Click the menu bar item again or click outside to dismiss the popover. Pointer departure from both it and the menu bar item starts a 180 ms grace interval; returning cancels the close. Opening and dismissal use native macOS animation, with a short 300 ms opening guard that also waits for presentation to finish. System **Reduce Motion** disables panel and custom transitions and uses static busy indicators. Choose **Quit Pulse** in Settings to exit. Pulse has no Dock icon.

Command-line build:

```sh
xcodebuild -project Pulse.xcodeproj -scheme Pulse -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/PulseDerivedData CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Pulse.xcodeproj -scheme Pulse -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/PulseDerivedData CODE_SIGNING_ALLOWED=NO test
```

After rebuilding, quit any running Pulse instance and launch the new build. A menu bar app can keep displaying the previous icon and readout until its process restarts.

`project.yml` is the [XcodeGen](https://github.com/yonaskolb/XcodeGen) source for the checked-in Xcode project. XcodeGen is only needed if you change project structure: run `xcodegen generate` and commit the updated `.xcodeproj` together with `project.yml`. The app has `App`, `Core`, `Features`, and `UI` source directories. Unit tests use synthetic usage responses, a mock usage provider, and a simulated login item service. The test scheme disables live provider refresh in its app host, so tests do not query a real account.

## Publishing a release

Releases are cut with one command:

```sh
./scripts/release.sh <version>
```

Run it from a clean `main` checkout with an authenticated `gh` account and the
local Apple Development signing identity available; `--dry-run` runs the
preflight checks without changing anything.

The script runs the tests, bumps `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` in `project.yml`, regenerates `Pulse.xcodeproj` with
XcodeGen, builds a universal Release app, signs it with the local Apple
Development identity, packages and verifies the DMG and ZIP, then installs the
verified build locally. Finally it commits, tags, pushes and creates the GitHub
release with four assets: `Pulse-<version>.dmg` and
`Pulse-<version>.dmg.sha256` for manual installs, and `Pulse-<version>.zip`
plus `Pulse-<version>.zip.sha256` for the in-app updater.

The verified build is installed before anything is pushed or tagged, so the
locally installed app and the published assets are the same signed build. The
DMG and ZIP contain that one app; the updater consumes the ZIP and rejects a
bundle whose identifier, version or signature does not match. Release notes
live in `docs/releases/<version>.md`.

## Current settings

**Launch at login** requests registration through macOS Login Items. Pulse shows the actual system status separately from the saved preference; macOS may require approval in System Settings or reject registration from a development build. **Show Pulse name in menu bar** adds “Pulse” before the Codex readout. Both preferences start off and are stored in UserDefaults. Automated tests never modify the machine's Login Items.

## Codex usage

Pulse launches the local Codex app-server and requests its ChatGPT rate-limit state. With one reported window, the menu bar and Home summary show only the remaining percentage, such as `98%`; with multiple windows, they use short labels, such as `5h 66% 7d 63%`. Loading, unavailable data, and errors never become a fabricated percentage. The separate Usage page gives window, reset, update, and refresh details. Pulse refreshes at startup and while running. It reads no Codex authentication files and stores no usage credentials.

If the app cannot find Codex, install or launch Codex and check that its CLI works in a terminal. Development builds can also use the `CODEX_BIN` environment variable to point to the executable. A failed explicit override is reported as an error. The local CLI protocol and app bundle layout can change, so please report reproducible failures without sharing account secrets.

## 88VIP balance

Open **Settings → AI services**, enter your 88VIP API key, and select **Save and verify**. Pulse stores the key only in your macOS Keychain. It queries 88API's documented billing subscription and usage endpoints, calculates the remaining balance in USD, and shows it beside Codex in the popover. The full Usage page includes the limit, used amount, remaining amount, available expiry, update time, and a manual refresh action.

88VIP refreshes at launch and every ten minutes. Opening the popover refreshes a reading older than 60 seconds; selecting a configured service's compact status or the Usage page's refresh control requests it immediately. Network requests time out instead of leaving refresh controls busy indefinitely. A missing key shows **Connect** and opens that service in Settings. Other unavailable/error states show an error marker, with the detailed reason on the Usage page. Partial responses are retried on a later popover open after a 60-second cooldown. Pulse never converts a USD value to another currency or fabricates a remaining balance. Clicking the Codex status likewise requests a fresh reading.

## DeepSeek balance

Open **Settings → AI services**, enter your DeepSeek API key, and select **Save and verify**.
Pulse stores it only in macOS Keychain, independently of 88VIP. **Manage connection**
reveals **Save and verify** for a replacement key and **Disconnect** for removal.
Changing or removing the key immediately invalidates the previous reading.
The integration uses the [official account balance endpoint](https://api-docs.deepseek.com/api/get-user-balance);
it monitors API account balance rather than a chat subscription or token history.

The Home status shows the reported total with `¥` for CNY or `$` for USD. When
both are reported, Home prefers CNY and Usage lists the totals separately with
explicit currency labels. Pulse neither converts nor sums currencies. Zero and
negative reported totals remain valid readings. Click the DeepSeek whale status
for Usage details, update time, setup/error guidance, and manual refresh.

DeepSeek refreshes at launch and every ten minutes, on popover open when the
reading is older than 60 seconds, and immediately after a key change or manual
refresh. Requests time out after 20 seconds. Missing keys show **Connect** and
open Settings; failed requests show `!` in Home and explain the reason in Usage.
An old amount is never kept as
the current result after a failure. Provider controls sit toward the leading
edge and wrap as complete controls when amounts or quota windows need space.
Only a readout wider than the entire row scrolls horizontally; ordinary amounts
and their decimal digits remain visible in full within the 400 × 520 popover,
which never grows as content changes.

## Built-in tasks

Pulse has independent native to-do lists. **Todo** always holds tasks without a
custom tag; each custom tag is another list, and each task belongs to one list.
Use the tab bar's **+** to create an empty tag. The selected tag's **…** menu exposes rename, move and removal; **All tags** opens searchable management without a tag-count cap. Drag any tab to set the order,
or use **Move left** / **Move right** from its context menu, or **Move up** /
**Move down** in Settings → Tasks; the order is saved and survives relaunch. A left-aligned **+ Add task**
row follows all task rows and expands quick entry; Enter saves and collapses it
again.
Collapse without saving to retain a draft for later. Options expose single-list
selection, **New tag…** and **Repeat daily**. The compact editor has explicit
Cancel/Save actions and list/repeat settings. Moving a task changes its list.
Completed tasks stay in place, dimmed and struck through.

Delete a task directly and use **Undo** to restore it. The last 20 task/list
deletions stay available until Pulse quits. Deleting a custom tag requires
confirmation and removes that list and all its tasks together. One Undo restores
the tag and tasks at their original relative positions. An affected unfinished
draft must first be saved or explicitly discarded; it is never silently lost.
Quick-entry drafts survive list/page switches and popover closure.
Legacy data is normalized with an original-file backup, so previously hidden
untagged tasks become reachable in Todo. Data stays local in schema-version-1
JSON. See [the task interaction and storage contract](docs/builtin-tasks.md)
for failure behavior, compatibility and manual acceptance.

## Obsidian Today Tasks

Install the compatible **Personal Dashboard** plugin (0.6.10 or later) in
Obsidian desktop and enable it for the vault you want to connect. In Pulse, open
**Settings → Tasks → Choose Vault** and select that vault's folder. **Today Tasks** becomes the first tab next to your
local lists. Checking an item or receiving a sync confirmation keeps the other
tasks in place. Switch away and back or reopen the panel on Today to see
unfinished items first. Local lists keep their saved order.

Both apps share the dashboard's Today Tasks, including project tasks scheduled
for today. Deleting a quick capture removes its Markdown checkbox. Removing a
project task from Today preserves the checkbox in its project note. While
Obsidian is closed, Pulse shows queued edits and sends them when the connected
vault opens again. Coordination is local to this Mac.

## Direction

- **AI status:** Codex, 88VIP, and DeepSeek are connected. Provider-specific capabilities for OpenAI API, GLM, OpenRouter, and custom endpoints are planned. A balance and a rate-limit window are displayed as different kinds of information.
- **Tasks:** Native lists support tags and daily repeat. The optional Obsidian connection brings the dashboard's Today Tasks into the same menu bar panel.
- **Quick Copy:** open Copy in the Home toolbar to save named prompts and commands. Click an entry's name to copy its full text to the clipboard.
- **Privacy:** the app runs locally. 88VIP and DeepSeek API keys are stored in macOS Keychain. Native tasks, the paired vault preference and its sync state stay on this Mac. Pulse has no analytics.

See [UI layout and interaction](docs/ui-layout-refactor.md), [Codex integration](docs/phase2-codex-provider.md), [Phase 1 foundation](docs/phase1-foundation.md), [menu bar status requirements](docs/08-menu-bar-status-requirements.md), [the roadmap](docs/06-mvp-roadmap.md), [architecture decisions](docs/02-architecture-decisions.md), and [reference analysis](docs/01-reference-analysis.md). Contributions and issue reports are welcome. Please do not post API keys or private notes in issues.

## 中文简介

**0.1.50 新增专注声音。** 在「设置 → 通用 → 专注声音」选择本地音频，点击首页计时按钮即可开始 30 分钟专注。收起面板后背景声仍会循环。背景音量默认 35%，随时可调，调到零仍能听到结束提醒。可试听五种结束音效，只有自然到点才会自动响一次。提前停止时背景声平滑淡出。

Pulse 会保留一份本机副本，导入后可以移动原文件。在已配置默认雨声的 Mac 上，换过文件后可以点击「恢复默认雨声」。公开安装包不含个人音频。

**录屏。** 点击首页剪刀左侧的红色圆圈，选择「整屏」「窗口」或「框选区域」，确认声音和保存目录后点「开始录制」。框选时可拖动或调整边缘，选好后点「完成」。首次使用时，按 macOS 提示允许录制所选内容。

录制时点菜单栏的扬声器可随时静音或恢复，点红色停止键结束。快捷键可用时也能按 ⌃⌥⌘R 停止。视频自动保存为 MP4，默认位置是 `~/Movies/Pulse/`，更换文件夹后会记住。保存完成后可点「在访达中显示」。

Pulse 不会打开麦克风，也不改变耳机或电脑的播放音量。系统声音默认开启。录制窗口时可能包含同一应用其他窗口的声音，框选也可能录入区域外的声音。关闭声音后，系统音频仍可能短暂进入内存，对应片段写入视频前会替换为静音。

**待办在原地打勾、划线、变浅。** 在「今日待办」里连续勾选时，任务和同步提示都留在原位。切到其他标签或页面再回来，或关掉面板重新打开时，未完成项才会排到前面。工作、思考等本地列表保留原顺序。

鼠标进入排行后，数值继续刷新，行的位置保持不动。点击一行可持续选中，点击「恢复排序」即可解除。 点击首页的 CPU 和内存摘要，或打开「工具箱 → 资源监控」。点选曲线上的峰值即可回看当时的占用排行。点击「定位」找到仍在运行的同一任务，核对名称、进程号和路径后再决定是否退出。强制退出可能丢失未保存的数据。记录仅在本机内存中保留最近 5 分钟。「设置 → 通用 → 资源异常提醒」默认关闭。

Pulse 是本地优先的 macOS 菜单栏工具，将 AI 服务状态和每日待办放在一起。0.1.38 支持把监测合入 Pulse。集成模式默认关闭，开启后右键网络徽标可查看各站检测、线路历史、暂停和通知。龙猫云只提醒。已有托管策略组的 Clash TUN 可在没有其他系统代理时同步本机订阅和故障切换。退出 Pulse 即停止监测。首页左上角显示出口地区和多站首字节时间的中位数。悬停可查看完整公网 IP 和各站明细，点击即可重新检测。在「设置 → 通用」可开启后台检测，活跃时约每分钟更新，空闲时降低频率。可用时复用龙猫守护的近期测速，IP 只保存在内存中。今日待办跟随文件变化更新。可从上方链接下载新版本。

- **AI 状态**：Codex 额度、88VIP USD 余额和 DeepSeek 原币种余额。点击哪个服务，就查看哪个服务；未配置、验证中、连接成功和失败分别表达，保存密钥不冒充连接成功。
- **标签即列表**：Todo 固定保留，自定义标签可通过可见的省略号菜单编辑、删除和排序；全部标签入口支持搜索，没有人为数量上限。删除标签会一并删除列表任务，一次撤销可恢复整组；最多保留当前运行内最近 20 次删除，并保护未提交草稿。
- **日常操作**：列表下方添加任务，支持每日重复；完成任务原地显示，删除任务可以撤销。跨标签、页面和窗口保留草稿；中文输入法确认候选词不会误提交。
- **快速复制**：从首页打开「快速复制」，给常用提示词或指令命名。点击名称即可复制全文，条目上会短暂显示「已复制」。
- **设置与动画**：使用齿轮或 ⌘, 打开独立设置。保留鼠标移出 180 毫秒后关闭面板的习惯，输入、菜单和拖拽期间暂停；跟随系统减少动态效果。
- **今日待办同步**：在 Pulse 的「设置 → 待办」选择已安装兼容看板插件的知识库。两端可新增、勾选、撤销完成和删除，Obsidian 关闭时操作会在本机排队。断开知识库后可访问原有本地清单。
- **本地数据**：原有任务文件保持 schema 1，密钥保存在 macOS Keychain，待办同步通过本机文件完成。

更多细节见 [界面与交互](docs/ui-layout-refactor.md)、[本地任务](docs/builtin-tasks.md) 和 [推广展示](docs/07-community-launch-plan.md)。

## License

MIT. See [LICENSE](LICENSE). The menu bar icon is copied from `codex-usage-status` under MIT; see [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and license terms. No reference application source code is copied into Pulse.
