<div align="center">
  <img src="app/assets/clara-mark.png" alt="清来 Clara 标志" width="96">
  <h1>清来 Clara</h1>
  <p>记录家庭时间线，和重要的人一起回看</p>
</div>

清来是一个自托管的家庭记录工具，提供 **Android App** 和 **Web 网页端**。家人可以共同记录时间线、整理照片和视频，也可以把选定的内容通过链接分享给访客。

- [清来官网](https://clara.itcp.site/)
- [Android 下载和版本记录](https://github.com/ccoke/clara/releases)
- [项目源码](https://github.com/ccoke/clara)

## App 和 Web 怎么访问

先按下方步骤部署 Clara 服务。Web 和 Android App 都连接同一个实例，使用同一套账号和数据。

| 入口 | 使用方式 |
| --- | --- |
| Web 网页端 | 在电脑或手机浏览器打开 `http://服务器地址:8080/`。首次访问按提示创建管理员，之后登录即可记录和管理时间线。 |
| Android App | 从 [GitHub Releases](https://github.com/ccoke/clara/releases/latest) 下载并安装 APK。打开 App，填写手机能访问的完整实例地址，再用实例账号登录。 |
| 访客分享页 | 直接在浏览器打开收到的分享链接，无需安装 App 或创建账号。设置了访问密码时，按提示输入。 |

局域网部署时，实例地址可以用服务器的局域网 IP 和映射端口，例如 `http://192.168.1.10:8080/`。配置了 HTTPS 反向代理时，填写对应的 HTTPS 地址。

## 功能清单

- **家庭时间线**：按日期记录胶囊，添加文字、照片、视频和地点，把重要时刻标记为里程碑。
- **家庭协作**：邀请家人加入时间线，管理成员权限，并通过评论和点赞互动。
- **分享合集**：把选定的胶囊整理成合集，生成可设置有效期和密码的分享链接。访客可在浏览器预览和下载允许分享的媒体。
- **媒体来源**：上传本地照片和视频，接入 WebDAV，或配置飞牛 AI 相册作为素材来源。服务端支持 HLS 视频播放和可选的 GPU 转码。
- **记录管理**：编辑胶囊、从回收站恢复误删记录，也能在离线时暂存编辑，联网后同步。

## 真机截图

Clara 同时提供 Android App 和 Web 访客分享页。下面是真机页面，点击截图可查看原图。

<p>
  <a href="docs/screenshots/app-timeline.jpg"><img src="docs/screenshots/app-timeline.jpg" alt="Clara Android App 家庭时间线" width="180"></a>
  <a href="docs/screenshots/app-create-capsule.jpg"><img src="docs/screenshots/app-create-capsule.jpg" alt="Clara Android App 新建胶囊并选择素材来源" width="180"></a>
  <a href="docs/screenshots/app-instance-settings.jpg"><img src="docs/screenshots/app-instance-settings.jpg" alt="Clara Android App 实例设置与媒体服务配置" width="180"></a>
  <a href="docs/screenshots/web-share.jpg"><img src="docs/screenshots/web-share.jpg" alt="手机浏览器访问 Clara Web 访客分享页" width="180"></a>
</p>

Android App 的时间线以日期卡片呈现家庭记录，可以查看文字、地点和媒体，也能点赞、评论或分享。新建胶囊时可填写标题与正文、选择日期和里程碑，并从本地上传、WebDAV 或 AI 相册添加照片和视频。实例设置集中管理服务地址、登录安全、WebDAV、飞牛 AI 相册、AI 文案、通知、分享链接和存储转码选项。Web 访客页无需安装 App，打开分享链接即可浏览获准分享的记录和媒体。

## 快速安装服务（推荐）

在装有 Docker 和 Docker Compose 的 Linux x86-64（amd64）服务器或 NAS 上，新建一个目录，将下方配置保存为 `compose.yaml`。它直接使用 GitHub Container Registry 上发布好的 Clara 镜像。

```yaml
services:
  clara:
    image: ghcr.io/ccoke/clara:latest
    restart: unless-stopped
    ports:
      - "${CLARA_BIND_HOST:-0.0.0.0}:${CLARA_PORT:-8080}:8080"
    environment:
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

服务默认监听服务器所有网卡的 `8080` 端口。在浏览器中打开 `http://服务器地址:8080/`，按页面提示创建管理员。也可以在 `.env` 中将 `CLARA_BIND_HOST` 设为指定网卡地址，或将 `CLARA_PORT` 改为其他端口。

空实例由先完成初始化的人取得管理员权限。管理员可在 Clara 的分享设置中配置公网分享链接使用的地址。HTTPS 由用户的反向代理负责。只有需要让 Clara 识别反向代理后面的真实访客 IP 时，才需要设置 `CLARA_TRUSTED_PROXIES`，值应填写反向代理连接 Clara 时使用的来源 IP 或网段。

### 接入飞牛 AI 相册

先在飞牛上开启 SSH，在终端运行 `sudo find / -type f -name photo.db 2>/dev/null` 查找相册数据库。常见位置是 `/usr/local/apps/@appdata/trim.photos/db/photo.db`，不同飞牛版本或安装情况可能不同，请以实际查找结果为准。该数据库只需只读挂载到 Clara 容器。

假设查找到的数据库位于 `/usr/local/apps/@appdata/trim.photos/db/photo.db`，在 `compose.yaml` 的 `clara` 服务 `volumes` 下增加数据库所在目录的只读挂载：

```yaml
      - /usr/local/apps/@appdata/trim.photos/db:/fnnas:ro
```

保留已有的 `clara-data:/data` 卷。若实际数据库目录不同，请将示例中的主机路径改为 `photo.db` 所在目录。然后在 Compose 文件所在目录运行 `docker compose up -d` 重建服务。

接着先在 Clara 的「实例设置 → WebDAV」添加并启用飞牛照片目录，再到「实例设置 → AI 相册」点击「检测并启用」。检测会尝试匹配相册账号、照片目录和 WebDAV 来源。默认容器内数据库路径为 `/fnnas/photo.db`，通常不需要修改高级设置。当前版本要求相册数据库版本为 `1008`。

### 配置 GPU 转码

Clara 的 HLS 视频转码使用 FFmpeg VA-API。Intel 核显和 AMD 显卡在 Linux 上都通过 `/dev/dri` 设备提供 VA-API，Compose 配置方式相同。先在 NAS 上确认渲染设备和其所属组的数字 GID：

```sh
ls -l /dev/dri/renderD*
stat -c '%g' /dev/dri/renderD128
```

在 `compose.yaml` 的 `clara` 服务下增加设备映射、组权限和环境变量。将 `render GID` 替换为上一步查到的数字。如果设备不是 `renderD128`，把下面主机设备路径改成实际路径；容器内仍映射到 `/dev/dri/renderD128`。

```yaml
    devices:
      - /dev/dri/renderD128:/dev/dri/renderD128
    group_add:
      - "render GID"
    environment:
      CLARA_TRUSTED_PROXIES: ${CLARA_TRUSTED_PROXIES:-}
      CLARA_HLS_ENCODER: auto
      CLARA_HLS_VAAPI_DEVICE: /dev/dri/renderD128
```

如果 `environment` 中已有 `CLARA_TRUSTED_PROXIES`，保留原有配置并添加后两项即可。容器还需要与显卡匹配的 VA-API 用户态驱动。当前发布镜像基于 Alpine 并安装 FFmpeg，但没有安装显卡驱动；自行构建镜像时，Intel 可加入 Alpine 的 `intel-media-driver`，AMD 可加入 `mesa-va-gallium`。宿主机本身也需要正常安装并加载显卡驱动。配置后若 VA-API 编码不可用，视频 HLS 会回退到 CPU 编码。

NVIDIA 显卡目前没有 Clara 可用的硬件转码路径。即使通过 NVIDIA Container Toolkit 将显卡暴露给容器，Clara 当前的转码代码仍使用 `h264_vaapi`，没有调用 NVENC，因此这项映射不会启用 NVIDIA 硬件转码。

数据保存在 Compose 管理的 `clara-data` 卷。更新服务时，在同一目录运行 `docker compose pull && docker compose up -d`。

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
