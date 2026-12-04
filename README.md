# WeChatRedPacketWatcher

![WeChatRedPacketWatcher Icon](icon.png)

macOS 原生 Swift 菜单栏工具 —— 静音微信普通群消息，仅在收到红包时响铃、弹窗并自动唤起微信窗口。

## 核心特性

- **零依赖原生实现**：基于 Swift Package Manager 模块化组织（`WatcherCore` + `WeChatRedPacketWatcher`），直接调用 macOS 内置 `SQLite3`、`PropertyListSerialization`、`NSSound`、`NSWorkspace` 与 `UserNotifications`，通过 Darwin 原生 `confstr` 与内核 `kqueue` 在后台串行队列监听通知数据库变动，真正零子进程、不阻塞主线程、内存占用极低。
- **不侵入微信客户端**：仅以只读方式监听 macOS 通知中心本地数据库（`usernoted/db2/db`），支持数据库锁表重试、`WAL` 断联自动重连、`rec_id` 重置自愈与单实例防重，无封号风险。
- **菜单栏常驻控制**：不占用 Dock 图标，点击顶部 `🧧` 图标即可一键暂停/恢复（`🧧⏸`）、查看/清空最近捕获的 5 条红包记录、测试提醒效果，并会在开启横幅但缺少系统通知权限时主动提醒。
- **精准过滤与提醒配置**：默认匹配正文中的 `[微信红包]`、`收到红包`、`[红包]`（排除群名匹配以防止「群名带红包」误报，并跳过唤醒前的积压旧通知），支持在菜单栏编辑监听群名（留空监听全部）、自定义触发关键词、切换多款系统提示音或静音，以及开关「自动唤起微信窗口」「弹出系统通知横幅」。
- **内置开机自启开关**：接入 macOS 原生 `ServiceManagement`（`SMAppService.mainApp`），在菜单栏直接勾选「开机自启」即可，无需手动写 `launchd` 配置。
- **省心权限引导**：缺少权限时顶部显示 `🧧⚠️`，点击菜单即可打开系统「完全磁盘访问权限」设置，并在设置窗口旁显示可拖拽的本 App 图标，直接拖入列表即可授权（基于开源库 [PermissionGuide](https://github.com/fcjr/PermissionGuide)）；授权后后台自动检测生效。

## 编译与打包

需要 macOS 14.0+ 且已安装 Xcode Command Line Tools（系统自带 `swiftc`）：

```bash
chmod +x build.sh
./build.sh --install
```

`--install` 会按需增量生成 `AppIcon.icns`、用 SwiftPM 编译 release 产物、停掉旧进程并将 `.app` 移入 `/Applications` 单副本安装后启动（避免项目目录与 `/Applications` 双副本导致权限与自启冲突）。若仅需在当前目录打包而不安装，运行 `./build.sh` 即可。

如本机钥匙串已存在名为 `WeChatRedPacketWatcher Local` 的代码签名证书，脚本会自动选用；也支持手动指定其它证书：

```bash
CODESIGN_IDENTITY="你的本地证书名称" ./build.sh --install
```

### 运行单元测试

```bash
swift test
```

## 首次使用配置

1. **安装并启动**：推荐直接运行 `./build.sh --install`（会自动覆盖安装至 `/Applications/WeChatRedPacketWatcher.app` 并启动），或手动将编译好的 `WeChatRedPacketWatcher.app` 拖入 `/Applications`（应用程序）文件夹后双击打开，注意不要在项目目录保留重复副本。
2. **授予「完全磁盘访问权限」**：
   - 点击顶部菜单栏 `🧧⚠️` →「打开『完全磁盘访问权限』设置…」，系统设置会自动打开，并在窗口旁出现一个带本应用图标的浮层。
   - 直接把浮层里的应用图标拖进权限列表（或点击左下角 `+` 添加），然后打开开关；如系统提示「退出并重新打开」，确认即可。
3. **设置微信静音（但保留通知写入）**：
   - 在微信中**关闭**目标群的「消息免打扰」，并在微信「设置 → 通知」中开启「通知显示消息详情」。
   - 在 macOS「系统设置 → 通知 → 微信」中关闭「横幅弹窗」和「提示音」，但**保持开启「允许通知」和「在通知中心显示」**。
4. **按需配置菜单栏选项**：
   - 点击 `🧧` →「编辑监听群名…」，输入要关注的群名（多个用中英文逗号分隔，留空表示监听所有群和私聊）。
   - 如需随系统启动，直接在菜单中勾选「开机自启」。

## 常见问题

- **为什么重新编译后需要重新授予「完全磁盘访问权限」或「通知权限」？**  
  默认未找到本地证书时使用 `codesign --sign -` 临时签名，每次重编后签名哈希会变化，macOS TCC 与通知中心都会视其为新应用。若使用临时签名重编后开关失效，请先在「完全磁盘访问权限」里选中旧项点左下角 **`−` 删除**，再重新添加。  
  **一劳永逸的解决办法**：用 3 步创建本地自签名证书，之后 `./build.sh --install` 会自动识别复用：
  1. 打开系统「钥匙串访问」→ 顶部菜单「证书访问（或钥匙串访问）→ 证书助理 → 创建证书…」。
  2. 名称填 `WeChatRedPacketWatcher Local`，身份类型选「自签名根证书」，证书类型选「**代码签名**」，点击创建并信任。
  3. 之后直接运行 `./build.sh --install`，重编后磁盘权限、通知权限与开机自启都会继续有效。
- **「系统设置 → 通知」里找不到 `WeChatRedPacketWatcher`？**  
  应用在系统设置中的显示名称为 **「微信红包监听」**（按中文排序通常在列表底部）。若此前因双副本或临时签名导致状态异常，建议先用 `./build.sh --install` 保持 `/Applications` 单副本，并在该设置页开启「允许通知」与「持续」样式。
- **通知列表里图标一直是灰色通用图标？**  
  这是 macOS 系统级图标缓存（`/Library/Caches/com.apple.iconservices.store`）残留了旧版破损图标，与应用本身无关。执行下面两行后重新打开「系统设置 → 通知」即可恢复，随后在应用通知页重新打开「允许通知」：
  ```bash
  sudo rm -rf /Library/Caches/com.apple.iconservices.store
  sudo killall iconservicesd
  ```
- **为什么微信群不能开「消息免打扰」？**  
  微信群开启免打扰后，微信客户端不会向 macOS 通知中心投递该群消息，因此系统数据库不会产生记录。按上述步骤在 macOS 系统层关闭微信弹窗与声音，即可做到普通消息零打扰、仅红包提醒。

## License

[MIT](LICENSE)
