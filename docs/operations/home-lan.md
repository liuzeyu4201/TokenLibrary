# 家庭 Wi-Fi 与 iPhone 自动更新

书库运行在家里的 Mac 上。Mac 和 iPhone 登录同一套家庭服务。书库同步不需要公网域名、端口映射或外网隧道。iPhone 应用由这台 Mac 上的 Xcode 构建和签名，签名及下载构建依赖时可能需要访问互联网。

## 启用家庭服务

1. Mac 连上家中 Wi-Fi，开启 Docker Desktop。需要当前版本的 Docker Compose v2、Python 3.9+、完整 Xcode、OpenSSL 和 nginx。通过 Homebrew 安装 nginx 后，项目会独立启动自己的实例，无需启用默认网站。
2. 已有本机 `.env` 时保留原文件。新环境按[部署文档](deployment.md)前五步准备目录、数据库和书库账号。使用 `DEPLOYMENT=local`，保留 `PUBLIC_BASE_URL=http://127.0.0.1:8080`，关闭 `TOKENLIBRARY_TEST_HOOKS`。不要打开公网部署模式。
3. 在项目根目录执行 `make lan-start`。首次运行登记当前 Wi-Fi 网段、路由器的网络签名和 Mac 本地主机名。几秒后运行 `make lan-status`，应看到 `https://<Mac 本地主机名>.local:8443` 和 `"ready":true`。
4. 家庭配置生成后，在项目根目录运行 `make mac-install` 安装并打开 Mac 客户端。首次打开时允许访问本地网络，点「测试连接」，再使用家庭书库账号登录。

局域网入口只监听登记网络中 Mac 的 Wi-Fi 私有 IPv4 地址，限制同一子网。它约每 10 秒检查网络，离开后停止监听，回家或 DHCP 地址变化后自动恢复。路由器上的访客隔离、禁止组播或 macOS 防火墙拒绝 nginx 入站都可能导致 iPhone 找不到 Mac。家庭 Wi-Fi 和有线网络若共用一个子网，该网段内的有线设备也能访问登录入口。书库仍要求账号密码。

服务器所在的 Mac 使用 `https://127.0.0.1:18443` 连接本机，避免本地域名解析到其他程序占用的回环端口。iPhone 和其他 Mac 仍通过家庭域名的 8443 端口连接。两条路径使用同一家庭 CA 验证证书，书库与钥匙串仍按原家庭域名识别。`make lan-status` 分别检查 Wi-Fi 和本机 HTTPS 入口。

Go 服务仅映射到 `127.0.0.1:8080`。PostgreSQL 不发布宿主机端口。家庭入口仅转发健康检查、原生客户端和[家庭 AI 接口](home-ai.md)，关闭测试钩子并阻止独立的导入管理接口。AI 使用书库账号密码，可读写文档、管理文件夹、导入 EPUB 与 PDF 和恢复回收站内容。请勿给 8443 做路由器端口映射。已登记家庭模式的工作目录会对普通 `make start` 保留限制。

## 安装和更新 Mac 客户端

当前用户的正式副本固定在 `~/Applications/TokenLibrary.app`。从 Finder 按 ⇧⌘G 可以打开这个路径。首次安装后可以把这里的应用固定到程序坞。Xcode 普通编译和调试只生成构建产物，不会退出或覆盖正式版。

| 场景 | 操作 |
| --- | --- |
| 在开发机安装或升级 | 先完成手头的编辑，在仓库运行 `make mac-install`。它会从当前工作区构建 Release 版、生成安装包，随后安装并打开 |
| 只打包，稍后安装 | 运行 `make mac-package`。解压 `.local/releases/` 中的 `TokenLibrary-…-Installer-….zip`，双击「安装 TokenLibrary」，点「安装并打开」 |
| 测试升级与回退 | 在已登录的 Mac 上运行 `make mac-install-test`，用独立标识的临时应用验证，正式版继续运行 |

安装器先在同一磁盘校验新版的签名和应用标识，再请求旧版正常退出。若保存失败、旧版仍在运行或其他位置有运行中的副本，安装会停止。请检查未完成的编辑和弹窗，必要时先退出其他副本。安装器不会强制结束进程。

更新时，新旧应用在同一磁盘交换位置。安装器从正式路径打开新版，确认进程完成启动并继续运行两秒后，删除暂存的旧版。若启动失败，安装器会尝试恢复旧版，并在旧版原本运行时重新打开它。如果无法安全回退，提示框会给出旧版的暂存路径。回退只涉及应用程序，书库、偏好设置、钥匙串、服务器和历史安装包均单独保留。

安装包沿用构建机架构和家庭网络配置，仅在本机做临时签名，未经过 Apple 公证。请使用自己构建的安装包。当前流程不需要管理员权限或公网更新服务。

## 本机自动登录

已启用本机自动登录时，服务器所在的 Mac 会优先恢复会话，缺少会话或会话过期时再从 macOS 钥匙串读取该书库的凭据。钥匙串项目的名称以“TokenLibrary 家庭图书馆”开头，按家庭地址和证书区分。应用不会把这个密码写进偏好设置、安装包或运行日志。

在设置里点「退出登录」会暂停自动登录。下次可点「登录并同步」再点「登录」，继续使用已保存的凭据。共用同一 macOS 用户账户的人也能使用这个登录方式。其他设备仍需单独登录。更换家庭证书后需重新配置本机登录，重新签名的应用也可能需要再次授权访问钥匙串。

## 首次安装 iPhone

1. 在 Xcode 设置中登录 Apple 账号，确认项目可选用对应的 Personal Team。首次用数据线连接 iPhone，解锁并信任这台 Mac。在 Xcode 设备管理中完成[配对](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/)，按手机提示[开启开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)。
2. 运行 `make ios-status`。检测到已配对实体 iPhone 后，执行 `make ios-install`。有多台时使用 `IOS_DEVICE=<设备的 UDID> make ios-install`。首次使用其他团队可指定 `IOS_TEAM=<Team ID>`。授权弹窗需要本人确认。
3. 首次启动应用时允许「本地网络」。点「测试连接」并登录同一个家庭书库账号。拔掉数据线，确认同一 Wi-Fi 下 Xcode 依然能连接设备。两台设备打开应用，用一条临时笔记核对双向同步。离家后已缓存的书可以离线阅读，未下载的原件需要回家再打开。
4. 运行 `make ios-auto` 启用当前用户的 LaunchAgent。已启用时无需重复操作。没有完成首次安装绑定前，后台检查会直接退出。

家庭版只信任应用内的家庭证书与固定地址，禁用蜂窝传输和 HTTP 跳转。不会沿用旧公网服务器的凭据发起同步。旧书库缓存和待提交队列留在原位置，第一次切换时可以先选「离线查看已保存的书库」。登录家庭服务后使用独立工作区。这里没有导入旧服务数据或迁移文件原件。

## 日常维护

| 命令 | 效果 |
| --- | --- |
| `make lan-status` | 核对当前网络，使用家庭公钥证书检查 HTTPS 和服务就绪状态 |
| `make lan-stop` | 停止局域网入口并取消其登录自启，保留本机容器、配置和数据 |
| `make lan-start` | 启动或更新服务并恢复局域网入口 |
| `make ios-status` | 显示绑定状态、开发签名身份数量、定时任务与上次安装的描述文件到期时间 |
| `make ios-update` | 立即对已绑定手机检查一次，按需构建和覆盖安装 |
| `make ios-install` | 手动安装，成功后记录绑定。可用于恢复过期安装 |
| `make ios-disable` | 关闭定时更新，保留设备绑定和应用 |

Mac 用户登录后，更新任务每两小时检查一次。需要 Mac 清醒、连着登记的家庭网络且能连接已配对的 iPhone。任务读取本工作目录的客户端源码，包括尚未提交的修改，不会拉取远端代码。开发中需要暂停推送时执行 `make ios-disable`。代码或家庭配置变化，或描述文件剩余不足 48 小时时，任务会尝试自动签名。安装前会检查签名、设备、应用标识、团队、证书配置和有效期。它不会先卸载现有应用。

[Apple 免费开发者账号](https://developer.apple.com/cn/help/account/basics/about-your-developer-account/)的预置描述文件有效期为 7 天。Xcode 可能复用未到期的文件，任务会稍后再试。Mac 睡眠、账号需要重新验证、手机锁定或离线也可能导致更新延迟。若到期仍未更新，请解锁 iPhone 并连接 Mac，检查 Xcode 账号后执行 `make ios-install`。长期部署还需让 Docker Desktop 随登录启动，并在需要同步时保持 Mac 唤醒。

## 配置和排查

- 家庭入口日志位于 `.local/home-lan.log`，更新日志位于 `.local/ios-update.log` 和 `.local/ios/build.log`。构建日志可能包含设备信息，请勿公开。
- `.local/home/` 保存网络登记、家庭 CA 私钥和服务证书。请加密备份，勿加入版本控制。服务证书临近过期时自动换发。客户端的 `clients/Config/HomeLAN.local.xcconfig` 仅包含主机名与公开证书。无需往系统钥匙串安装家庭根证书。普通浏览器可能不信任该地址，使用客户端或 `make lan-status` 验证。
- 路由器或子网更换后，先执行 `make lan-stop`。确认已回到正确的家庭 Wi-Fi 且本地主机名未变，将原 `.local/home/network.json` 另存到安全位置再执行 `make lan-start` 重新登记。保留原 CA 与主机名以沿用现有工作区。
- 同一网络下无法连接时，检查两端的本地网络授权、Mac 睡眠状态、Docker Desktop、Wi-Fi 设备隔离、Bonjour 和防火墙设置。同步和 Xcode 无线安装分别走家庭服务和 Apple 的配对通道，可分别排查。
