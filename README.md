# 清来 Clara

清来是一个自托管家庭记录工具。用 Android App 和网页记录家庭时间线，整理照片与视频，邀请家人共同记录，也可以把选定内容分享给访客。

- [清来官网](https://clara.itcp.site/)
- [Android 下载和版本记录](https://github.com/ccoke/clara/releases)
- [项目源码](https://github.com/ccoke/clara)

## 安装

1. 在 NAS 或服务器上安装 Docker 和 Docker Compose。在源码目录运行 `docker compose -f deploy/compose.public.yaml up -d`。数据保存在 `clara-data` 卷。
2. 在服务端打开 `http://127.0.0.1:8080/`。远程管理时，可用 SSH 端口转发访问。按页面提示创建管理员，然后登录 Web 端。
3. 用 HTTPS 反向代理对外提供实例。将 `CLARA_PUBLIC_ORIGIN` 设置为该 HTTPS 地址，若需要从可信反向代理识别访客来源，按实际部署设置 `CLARA_TRUSTED_PROXIES`。
4. 从 GitHub Releases 下载最新的正式 APK，在 Android 上打开并按系统提示完成安装。然后在 App 内填完整实例地址并登录。

空实例由先完成初始化的人取得管理员权限。请在受控网络完成初始化后再开放访问。可用 `docker compose -f deploy/compose.public.yaml ps` 查看服务状态。

## 开发

准备 Flutter 3.47.0、JDK 17、Android SDK Platform 36 和 Build Tools 36.0.0。后端使用 Go 1.26.11，网页验证码资源使用 Node.js 22 和 npm。构建容器需要 Docker。运行视频转码时需要 FFmpeg，容器已包含。

在仓库根目录构建并运行完整 Web 实例：

```sh
docker build -f deploy/Dockerfile -t clara:dev .
CLARA_IMAGE=clara:dev docker compose -f deploy/compose.public.yaml up -d
```

分别检查 Go、Web 资源和 Flutter：

```sh
(cd server && go test ./... && go build -o clara .)
(cd web/captcha-ui && npm ci && npm run build)
(cd app && flutter pub get && flutter analyze && flutter test)
```

构建本地 Android 测试包：

```sh
cd app
flutter build apk --debug
```

测试包位于 `app/build/app/outputs/flutter-apk/app-debug.apk`。在 Android 设备测试本机实例时，可以运行 `adb reverse tcp:8080 tcp:8080`，连接 `http://127.0.0.1:8080`。

## 正式发行

维护者通过受保护的 `v<版本>` 标签触发 GitHub Actions，标签版本应与 `app/pubspec.yaml` 一致。发行流程用受保护环境中的专用证书签名 APK，并将 APK 和更新清单发布到同一条 GitHub Release。Android 客户端从该渠道检查正式更新。服务器镜像发布到 `ghcr.io/ccoke/clara`（Linux amd64）。其他架构可以使用前述 Docker 命令本地构建。

## 许可证

Clara 源码采用 [MIT License](LICENSE)。预打包 Web 组件的许可证见 [licenses](licenses)，其他第三方依赖适用各自的许可证。安全问题请参阅 [安全报告说明](SECURITY.md)。
