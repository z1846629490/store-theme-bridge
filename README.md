# store-theme-bridge

把 **Microsoft Store 下载的主题**转换成本地主题，让它重新出现在
**设置 → 个性化 → 主题** 里。

> 面向 Windows 11 26H2（build 26300.x）上"商店主题装了却看不到、也应用不上"的问题。
> 纯 PowerShell，不需要管理员权限，不改系统文件。

---

## 现象

在 Microsoft Store 里下载主题（例如 *Mountain Dwellings*）：

- 商店显示已安装，`设置 → 应用 → 已安装的应用` 里也能看到；
- 但 `设置 → 个性化 → 主题` 的列表里**没有**它；
- 商店页面上的「应用主题」按钮点下去，什么也没发生。

## 原因

经过逐层排查，断点很明确——**不是主题包坏了，也不是商店坏了，是"解包"这一步没有发生**：

1. **主题包注册正常。** 用系统自带的 App Extension 接口查询：

   ```powershell
   [Windows.ApplicationModel.AppExtensions.AppExtensionCatalog, Windows.ApplicationModel.AppExtensions, ContentType=WindowsRuntime] | Out-Null
   $cat = [Windows.ApplicationModel.AppExtensions.AppExtensionCatalog]::Open('com.microsoft.windows.deskthemepack')
   # → extensions found: 1  (Microsoft.MountainDwellings)
   ```

   系统能枚举到它，说明 appx 和扩展注册都没问题。

2. **设置页不负责这件事。** 把 `C:\Windows\ImmersiveControlPanel` 整个目录按 ASCII 和
   UTF-16 两种编码扫一遍，**没有任何文件包含 `deskthemepack` 字符串**；只有
   `themecpl.dll`（双击 `.deskthemepack` 时调用的处理器）有。

3. **商店的「应用主题」写出的是悬空路径。** 把手工放好的主题目录挪走后点它会得到：

   ```ini
   DisplayName=未保存的主题
   Wallpaper=%USERPROFILE%\AppData\Local\Microsoft\Windows\Themes\Mountain Dwellings\DesktopBackground\10_gettyimages-637246446_super_resized.jpg
   ```

   系统**期望**主题文件已经在 `%LOCALAPPDATA%\Microsoft\Windows\Themes\<主题名>\` 下，
   但安装 appx 时从来没有把它解到那里。目录不存在，于是主题卡片不显示、应用也无效。

## 原理

本工具补上的就是这个缺失的步骤：

1. 枚举所有已安装、清单里声明了 `com.microsoft.windows.deskthemepack` 扩展的 appx；
2. 用 `expand.exe` 解开包内 `Theme\*.deskthemepack`（本质是 CAB）；
3. 解到 `%LOCALAPPDATA%\Microsoft\Windows\Themes\<主题名>\`；
4. 把 `.theme` 里的 `Wallpaper` / `ImagesRootPath` 从相对路径改成**绝对路径**
   （不改的话只会切浅色/深色，壁纸不动——这一点在实测中确认过）；
5. 把 `.theme` 统一转成 **UTF-16LE + BOM**。不少第三方主题包里的 `.theme` 是纯 ANSI
   或者"UTF-16LE 的 BOM + 单字节正文"，Windows 会**静默忽略**这种文件：`CurrentTheme`
   能设置成功，但壁纸和配色一动不动。这也是「主题点了没反应」的常见原因。

转换完成后，该主题和"你自己保存的主题"完全等价：出现在列表里、可应用、可另存、可删除。

## 安装

**方式一：一行命令**（开始菜单搜「终端」或「PowerShell」，粘贴回车）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "iwr https://codeload.github.com/z1846629490/store-theme-bridge/zip/refs/heads/main -OutFile $env:TEMP\stb.zip; Expand-Archive $env:TEMP\stb.zip $env:TEMP\stb -Force; & $env:TEMP\stb\store-theme-bridge-main\install.ps1"
```

**方式二：下载后双击**

从 [Releases](https://github.com/z1846629490/store-theme-bridge/releases) 或 Code → Download ZIP 下载、解压，双击 `install.cmd`。

**方式三：git clone**

```powershell
git clone https://github.com/z1846629490/store-theme-bridge.git
cd store-theme-bridge
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

安装脚本会：

- 把转换器复制到 `%LOCALAPPDATA%\StoreThemeBridge`；
- 注册计划任务 `StoreThemeBridge`；
- 立刻跑一次转换。

不需要管理员权限，不弹 UAC，不装服务，没有常驻进程。

## 验证

1. 商店里装一个主题；
2. 正常 10 秒内（事件触发）就会转换，最迟等到下次登录或中午 12:00 的兜底任务；
3. 打开 `设置 → 个性化 → 主题`，应出现同名卡片，副标题是「N 个图像」，点一下即可应用。

想立刻跑一次：

```powershell
Start-ScheduledTask -TaskName StoreThemeBridge
Get-Content "$env:LOCALAPPDATA\StoreThemeBridge\bridge.log" -Tail 5
```

![主题出现在设置里](docs/themes-page.png)

## 触发时机与开销

| 项目 | 值 |
|---|---|
| 触发条件 | 登录 / appx 部署事件（`AppXDeploymentServer` 事件 400，延迟 10 秒）/ 每日 12:00 兜底 |
| 单次耗时 | 约 0.75 秒（缓存就绪时） |
| 单次 CPU | 约 0.65 秒 |
| 峰值内存 | 约 144 MB（PowerShell 进程本身，跑完即退） |
| 常驻进程 / 服务 | 无 |
| 网络访问 | 无 |
| 写入位置 | 仅 `%LOCALAPPDATA%` |
| 弹窗 | 无（`wscript.exe` + `WshShell.Run(..., 0, ...)` + `-WindowStyle Hidden`） |

`scanned.json` 会记住"检查过且不是主题"的包，因此常规运行只枚举已安装包，不会反复读
`WindowsApps` 里的上百个清单。包卸载后缓存条目会自动剔除。

## 回退

双击解压目录里的 `uninstall.cmd`，或者：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1
# 连转换出来的主题一起删：
powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveThemes
```

只删计划任务和 `%LOCALAPPDATA%\StoreThemeBridge`；`-RemoveThemes` 只删 state.json 里记录过的
主题目录，你自己保存的主题不受影响。

## 限制

- 只处理声明了 `com.microsoft.windows.deskthemepack` 扩展的包；包里没有 `.theme` 或不是 CAB
  结构时会在日志里记 `WARN` 并跳过；
- 转换后仍需在设置里手动点选，不会自动应用（`install.ps1 -Apply` 可让首次转换后立即应用）；
- 依赖 `expand.exe`（Windows 自带）；
- 这是**针对微软侧缺陷的绕过方案**。如果后续 Windows 版本把解包步骤补上了，本工具会自然空转
  （扫不到未处理的包就什么都不做），可以放心留着，也可以直接卸载。

## 测试环境

- Windows 11 26H2，build 26300.9974（专业版，已激活）
- 主题样例：*Mountain Dwellings*（`Microsoft.MountainDwellings 1.0.0.0`，微软商店签名）

## 免责声明

非微软官方工具，与 Microsoft 无隶属关系。按现状提供，使用风险自负。
建议先在一台可回退的机器上验证；所有改动都集中在 `%LOCALAPPDATA%`，回退脚本已提供。

## License

MIT，见 [LICENSE](LICENSE)。

---

## English summary

On Windows 11 26H2 the Store installs theme appx packages but never extracts
`Theme\*.deskthemepack` into `%LOCALAPPDATA%\Microsoft\Windows\Themes\<name>\`.
The Settings theme list therefore stays empty and the Store's *Apply theme* button
only writes an "unsaved theme" pointing at a path that does not exist.

This repo fixes that missing step: it scans installed appx packages that declare the
`com.microsoft.windows.deskthemepack` app extension, unpacks the bundle into the user
themes folder, and rewrites the relative `Wallpaper` / `ImagesRootPath` entries to
absolute paths. The theme then behaves exactly like a theme you saved yourself.

Run `install.ps1` (no admin required). It registers a scheduled task that runs on
logon, ~10 s after any appx deployment, and once a day as a fallback. `uninstall.ps1`
removes every change.
