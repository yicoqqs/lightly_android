# 轻（lightly）Android

独立 Android 项目，应用 ID 为 `io.lightlyapp.browser`，从 `0.1.0+1` 开始维护。可以和原「轻」Android 版同时安装。此目录包含 Flutter、Android 和 Rust 下载引擎源码，可单独检出与构建。

- 首页底栏依次是书签管理、标签页、下载和设置。进入网页后，底栏依次是主页、标签页、地址栏、下载和菜单。点菜单可打开书签管理、加入当前网页书签或进入设置。点地址栏可编辑网址，长按可刷新、复制或分享网页。
- 在书签管理里点击书签，会在当前标签页打开。
- 点击标签页数字可打开全屏卡片切换界面。已浏览的网页会显示本次会话的预览。底部可返回、新建或关闭全部标签页。重启应用时只打开一个主页标签。
- 从首页搜索卡片左下角切换搜索引擎，选择会保存在本机。输入网址可直接打开。点击图片按钮可选图并预览，进入百度识图后点上传即可提交选中的图片。
- 点首页输入框会打开搜索页。搜索记录位于上方，输入区贴在系统键盘上方。
- 首页搜索卡片右侧的「扫一扫」可用相机或相册识别二维码。长按可打开浏览器菜单。
- 从网页左边缘向右滑可以后退，从右边缘中段向左滑可以前进。
- 点击下载图标进入任务列表，支持按格式、来源和状态筛选。已下载的内容在「文件」中查看，新建下载、打开种子和下载设置可从底部打开。支持 HTTP/HTTPS、种子、磁力、夸克网盘分享链接，以及本地 PDF 和视频打开、支持的 MP4 边下边看。
- 播放本地视频时，点左侧信息按钮可查看编码、色深、色域、动态范围和解码方式。识别到 BT.2020 的 PQ 或 HLG 视频后，点右上角「HDR」或「SDR」可切换模式。默认「自动」按屏幕能力选择原生输出或尝试转换为 SDR。「HDR 原生播放」仅在支持对应格式的屏幕上可选。「SDR 兼容模式」通过 Media3 实时映射到 BT.709，不改动原文件。切换视频后恢复自动模式。杜比视界由系统处理。
- 在「新建下载」粘贴 UC 网盘或蓝奏云分享，可提取、预览并勾选文件免转存下载。UC 分享需要登录时，可在「网盘登录会话」连接账号。
- 在「新建下载」粘贴迅雷网盘链接或含提取码的分享文字，点击「预览迅雷分享」进入官方分享页。勾选需要的文件后，按页面提示保存到迅雷网盘，再在迅雷 App 内下载。
- Android 下载设置共用一个下载目录，支持仅 Wi-Fi 下载、调整 HTTP 下载线程数和下载完成提示。开启自动转换后，未加密的 MPEG-TS 点播 M3U8 可转换为 MP4。全局 HTTP 限速和同时下载数位于「高级下载设置」。
- 从浏览器菜单或首页快捷入口打开「文件快传」，可发送文件、接收附近设备的分享和查看接收历史。发送方可选填配对码。设备可使用同一局域网或按页面提示连接热点。
- 从「设置 → 同步」配置与 Windows 相同的 GitHub Gist 或 Gitee 代码片段。可同步书签、设置和网站密码。每个应用有自己的本机下载目录、历史记录和凭据。

## 构建与发布

Windows 构建需 Flutter、JDK 17、Android SDK 36、NDK 28.2.13676358、CMake 3.22.1 和 Visual Studio C++ Build Tools。Rust 目标通过 `rustup target add aarch64-linux-android` 安装。将 `ANDROID_HOME` 指向 Android SDK。若 NDK 工具无法解析中文路径，可从指向本项目的英文路径入口运行脚本。

网页 HLS 的 MP4 合并工具使用 [FFmpeg 7.1.5 官方源码](https://ffmpeg.org/releases/ffmpeg-7.1.5.tar.xz)，按 LGPL 2.1 或更新版本发布。在执行 APK 构建前，用 Bash 和 GNU Make 运行 `ANDROID_NDK_HOME=/path/to/ndk bash scripts/build-android-video.sh /path/to/ffmpeg-7.1.5`。脚本将独立可执行文件和许可证放入 Android 构建目录。随 APK 分发该工具时，同时提供对应的源码和构建脚本。

```powershell
# 生成 ARM64 调试 APK
.\scripts\build.ps1

# 配置发布签名后生成 ARM64 Android App Bundle
.\scripts\build.ps1 -Release

# 生成并验签 ARM64 正式 APK
.\scripts\build.ps1 -ReleaseApk
```

发布签名配置按 `android/key.properties.example` 在本机填写 `android/key.properties`。`storeFile` 可用绝对路径或相对于 `android` 目录的路径，建议用正斜杠，例如 `C:/keys/lightly-release.p12`。版本名称和版本号统一在 `pubspec.yaml` 更新。调试 APK 的包名为 `io.lightlyapp.browser.playlisttest`，中文桌面名称为「轻（测试版）」，可与正式版同时安装。`-ReleaseApk` 会核对包名、版本、架构及 Lightly Android 正式证书，并验证 APK 含有 Rust 下载引擎、FFmpeg 二进制及其许可证。

运行 `flutter test` 可验证页面、下载设置、网盘解析和同步。同步文件兼容性见 [同步协议](docs/sync-protocol.md)。
