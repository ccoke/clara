# 清来 Android App

清来客户端使用 Flutter。安装、开发和打包步骤见[仓库 README](../README.md)。

连接自托管实例时，填写完整的 HTTPS API 地址，例如 `https://clara.example.com/api/v1`。本机开发可以使用 HTTP 回环地址。在 Android 设备上，可用 `adb reverse tcp:8080 tcp:8080` 将设备上的 `127.0.0.1:8080` 转发到开发机。

正式 APK 从 [GitHub Releases](https://github.com/ccoke/clara/releases) 下载。App 的「关于清来」页面也会通过此处检查稳定版更新。
