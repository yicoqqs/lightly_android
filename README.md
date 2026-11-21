# 轻浏览器 Android

独立 Android 项目，应用 ID 为 `io.lightlyapp.browser`，从 `0.1.0+1` 开始维护。可以和原「轻」Android 版同时安装。此目录包含 Flutter、Android 和 Rust 下载引擎源码，可单独检出与构建。

- 浏览器位于首页，地址栏在底部。首页提供书签、历史、下载和打开文件的入口。标签列表按卡片显示页面。
- 网页下载进入任务列表。支持 HTTP/HTTPS、种子、磁力、夸克网盘，以及本地 PDF 和视频打开、支持的 MP4 边下边看。
- 从「浏览器菜单 → 设置 → 同步」配置与 Windows 相同的 GitHub Gist 或 Gitee 代码片段。可同步书签、设置和网站密码。每个应用有自己的本机下载目录、历史记录和凭据。

## 构建与发布

Windows 构建需 Flutter、JDK 17、Android SDK 36、NDK 28.2.13676358、CMake 3.22.1 和 Visual Studio C++ Build Tools。Rust 目标通过 `rustup target add aarch64-linux-android` 安装。将 `ANDROID_HOME` 指向 Android SDK。若 NDK 工具无法解析中文路径，可从指向本项目的英文路径入口运行脚本。

```powershell
# 生成 ARM64 调试 APK
.\scripts\build.ps1

# 配置发布签名后生成 ARM64 Android App Bundle
.\scripts\build.ps1 -Release
```

发布签名配置按 `android/key.properties.example` 在本机填写 `android/key.properties`。`storeFile` 可用绝对路径或相对于 `android` 目录的路径。版本名称和版本号统一在 `pubspec.yaml` 更新。调试 APK 可用于覆盖安装本项目以往的调试版本，正式分发使用发布密钥签名的产物。

运行 `flutter test` 可验证页面、下载设置、网盘解析和同步。同步文件兼容性见 [同步协议](docs/sync-protocol.md)。
