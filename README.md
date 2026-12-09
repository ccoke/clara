# 清来 Clara

清来是一个自托管家庭记录工具。用 Android App 和网页记录家庭时间线，整理照片与视频，邀请家人共同记录，也可以把选定内容分享给访客。

- [清来官网](https://clara.itcp.site/)
- [Android 下载和版本记录](https://github.com/ccoke/clara/releases)
- [项目源码](https://github.com/ccoke/clara)

## 快速安装服务（推荐）

在装有 Docker 和 Docker Compose 的 Linux x86-64（amd64）服务器或 NAS 上，新建一个目录，将下方配置保存为 `compose.yaml`。它直接使用 GitHub Container Registry 上发布好的 Clara 镜像。

```yaml
services:
  clara:
    image: ghcr.io/ccoke/clara:latest
    restart: unless-stopped
    ports:
      - "127.0.0.1:${CLARA_PORT:-8080}:8080"
    environment:
      CLARA_PUBLIC_ORIGIN: ${CLARA_PUBLIC_ORIGIN:-}
      CLARA_TRUSTED_PROXIES: ${CLARA_TRUSTED_PROXIES:-}
    volumes:
      - clara-data:/data

volumes:
  clara-data:
```

在 `compose.yaml` 所在目录启动服务：

```sh
docker compose up -d
docker compose ps
```

服务默认监听服务器的 `127.0.0.1:8080`。在服务器上打开 `http://127.0.0.1:8080/`，按页面提示创建管理员。远程管理时，从自己的电脑运行 `ssh -N -L 8080:127.0.0.1:8080 用户名@服务器地址`，再用本机浏览器打开同一个地址。

空实例由先完成初始化的人取得管理员权限。请在完成初始化后再通过 HTTPS 反向代理开放访问。在 `compose.yaml` 同目录的 `.env` 中设置 `CLARA_PUBLIC_ORIGIN=https://你的实例域名`，然后运行 `docker compose up -d` 应用配置。需要从可信反向代理识别访客来源时，按实际部署设置 `CLARA_TRUSTED_PROXIES`。

数据保存在 Compose 管理的 `clara-data` 卷。更新服务时，在同一目录运行 `docker compose pull && docker compose up -d`。

## 安装 Android App

从 [GitHub Releases](https://github.com/ccoke/clara/releases/latest) 下载最新的正式 APK，在 Android 上打开并按系统提示完成安装。打开 App，填写手机可以访问的完整实例地址，再登录。

## 从源码构建服务

需要自定义服务镜像，或使用其他受 Dockerfile 支持的架构时，可用 Docker 从源码构建：

```sh
git clone https://github.com/ccoke/clara.git
cd clara
docker build -f deploy/Dockerfile -t clara:local .
CLARA_IMAGE=clara:local docker compose -f deploy/compose.public.yaml up -d
```

启动后，按上面的快速安装步骤访问 Web 并初始化管理员。

## 开发

准备 Flutter 3.47.0、JDK 17、Android SDK Platform 36 和 Build Tools 36.0.0。后端使用 Go 1.26.11，网页验证码资源使用 Node.js 22 和 npm。构建容器需要 Docker。运行视频转码时需要 FFmpeg，容器已包含。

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
