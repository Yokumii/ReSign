<div align="center">

<img src="Resources/AppIcon.png" alt="ReSign 图标" width="96" height="96" />

# ReSign

[核心能力](#核心能力) · [设计原则](#设计原则) · [工作流程](#工作流程) · [快速开始](#快速开始) · [功能详解](#功能详解) · [架构说明](docs/ARCHITECTURE.md)

<p>
  <a href="https://github.com/Yokumii/ReSign/releases/latest"><img src="https://img.shields.io/github/v/release/Yokumii/ReSign?style=flat-square&logo=github&label=Release&color=0A84FF" alt="Latest Release" /></a>
  <a href="https://github.com/Yokumii/ReSign/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Yokumii/ReSign/ci.yml?style=flat-square&logo=githubactions&label=CI" alt="CI Status" /></a>
  <a href="https://github.com/Yokumii/ReSign/actions/workflows/release.yml"><img src="https://img.shields.io/github/actions/workflow/status/Yokumii/ReSign/release.yml?style=flat-square&logo=githubactions&label=Build" alt="Release Build" /></a>
  <img src="https://img.shields.io/badge/macOS-27%2B%20(arm64)-1C1C1E?style=flat-square&logo=apple&logoColor=white" alt="macOS 27+ arm64" />
  <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Yokumii/ReSign?style=flat-square&label=License&color=34C759" alt="License GPL-3.0" /></a>
</p>

</div>

![ReSign 在 MacBook Pro 与 iPhone 上的签名与自动续签体验](docs/images/hero-showcase.jpg)

ReSign 是一款使用 SwiftUI 编写的原生 macOS iOS 应用签名与自动续签工具。登录 Apple 开发者账号并导入 IPA 后，它会在启动、Mac 唤醒、设备重连与定时轮询时静默检查临近到期的托管应用，通过 USB 或局域网自动完成重签与覆盖安装。

所有账号会话、签名私钥、Anisette 身份与 GitHub Token 均保存在 macOS 钥匙串中，不存储 Apple 账号密码；关闭主窗口后常驻菜单栏运行。

> [!IMPORTANT]
> 当前版本要求 **macOS 27+**（Apple Silicon `arm64`）与外部 **Anisette v3 服务**。macOS 27 上旧式本机 AOSKit 认证不可用，本项目不内置认证服务。

## 界面预览

![ReSign 浅色与深色双模式窗口展示](docs/images/preview-dual-theme.jpg)

<div align="center">
  <img src="docs/images/preview-main-light.png" width="49%" alt="ReSign 主界面（浅色模式）" />
  <img src="docs/images/preview-main-dark.png" width="49%" alt="ReSign 主界面（深色模式）" />
  <p><sub>主界面：USB／局域网／IP 直连设备列表、托管应用卡片、到期倒计时与 LiveContainer 容器托管</sub></p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/preview-settings-dark.png" />
    <img src="docs/images/preview-settings-light.png" width="49%" alt="ReSign 设置弹窗" />
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/preview-update-source-dark.png" />
    <img src="docs/images/preview-update-source-light.png" width="49%" alt="ReSign 软件更新来源弹窗" />
  </picture>
  <p><sub>设置与软件更新来源弹窗</sub></p>
</div>

## 核心能力

| 模块 | 职责与特性 | 状态 |
| --- | --- | --- |
| **签名与自动续签** | 单 Apple 账号（GSA 与设备／短信 2FA）、开发证书复用、默认不足 **48 小时**续签（12～72 小时可调） | 稳定支持 |
| **软件源自动更新** | 导入时自动识别或手动绑定 **GitHub Releases** 与 **AltStore JSON**，每小时检查、SHA-256／版本校验与单份回滚 | 稳定支持 |
| **App Extension** | 支持单层 `NSExtension` 多组件独立签名、Widget 引用重写与版本同步 | 稳定支持 |
| **App Groups 兼容** | 自动映射非本团队共享组，注入 `ReSignAppGroups.framework` 重定向容器与 `UserDefaults` | 稳定支持 |
| **无线与 IP 直连** | 局域网自动发现（双通道优先 USB），组播受限网络支持 IPv4／IPv6 直连、身份校验与心跳会话 | 稳定支持 |
| **LiveContainer 托管** | 宿主重签与权限放行、导出 JIT-less `.p12` 证书，客体应用覆盖安装、图标拉取、自动更新与数据备份／恢复 | `main` 分支已就绪 |

## 设计原则

| 原则 | 表现 |
| --- | --- |
| **原生克制** | 遵循 macOS 27 Liquid Glass 语言，使用 `.glassEffect`、`.safeAreaBar` 与原生语义色，不堆砌花哨自定义主题。 |
| **状态一目了然** | 在线设备、签名阶段、到期倒计时、更新来源与错误原因都在主视图直观呈现；支持跟随系统／浅色／深色三态实时预览。 |
| **失败保底** | 网络、钥匙串、签名或更新异常时绝不清空本地状态；`library.json` 原子写入，新版安装成功前始终保留上一份 IPA。 |
| **安全边界清晰** | 拒绝路径穿越、符号链接与 FairPlay 加密 IPA；GitHub Token 仅向 `https://api.github.com` 携带并在跨主机重定向时剥离。 |
| **零打扰常驻** | 窗口关闭后继续在菜单栏静默守护，支持登录 Mac 自启动；安装期间暂停设备扫描，避免干扰无线连接。 |

## 工作流程

```mermaid
flowchart LR
    Import["导入 IPA / 绑定更新源"] --> Inspect["安全解压与校验<br/>Extension · 图标 · App Groups"]
    Inspect --> Sign["Apple 签名流水线<br/>Anisette v3 · 证书 · 描述文件"]
    Sign --> Transport{"设备连接通道"}
    Transport -->|"优先"| USB["USB 直连"]
    Transport -->|"自动发现"| LAN["局域网 Wi-Fi"]
    Transport -->|"组播受限"| IP["IP 直连 + 心跳"]
    USB & LAN & IP --> Install["安装 / 覆盖更新<br/>AFC · Installation Proxy"]
    Install --> Watch["常驻菜单栏守护<br/>到期续签 · 定时更新 · 单份回滚"]
    Watch -.->|"剩余 12~72h 或发现新版"| Sign
```

## 快速开始

| 环境要求 | 说明 |
| --- | --- |
| 系统与架构 | **macOS 27+**，Apple Silicon（`arm64`） |
| 开发工具 | 支持 **Swift 6**、含 iPhoneOS 设备 SDK 的完整 Xcode（构建共享组兼容组件） |
| 原生依赖 | Homebrew：`libplist`、`libusbmuxd`、`libimobiledevice-glue`、`openssl@4`、`pkgconf` |
| 构建脚本 | 构建时需要 Python 3；应用运行时不需要 Python |
| 认证服务 | Anisette v3 服务（部署模板见 [`deploy/anisette/`](deploy/anisette/)） |

### 1. 安装依赖与构建

```sh
# 安装原生依赖
brew install libplist libusbmuxd libimobiledevice-glue openssl@4 pkgconf

# 完整 release 构建，生成 dist/ReSign.app（也可双击 build.command）
bash scripts/build-app.sh

# 打包 DMG 安装镜像
python3 scripts/package-dmg.py dist/ReSign.dmg
```

打开 DMG，将 `ReSign.app` 拖入“应用程序”即可安装。CI 构建产物与 Release 附件均使用 DMG 格式。

<details>
<summary>使用自定义 macOS 代码签名身份构建</summary>

脚本默认使用 ad-hoc 签名；如需指定 macOS 代码签名身份：

```sh
RESIGN_CODESIGN_IDENTITY="Developer ID Application: Example" bash scripts/build-app.sh
```

这里的 Mac 应用签名与为 iOS IPA 申请的开发证书相互独立。

</details>

### 2. 首次使用

1. 打开 `ReSign.app`，连接并解锁 iPhone／iPad，按设备提示信任这台 Mac。
2. 在**设置**中填写 Anisette v3 服务根地址，登录 Apple 账号并选择开发团队。
3. 在侧边栏选择设备，导入可重签的普通 IPA 或带 App Extension 的 IPA（自动提取并缓存主应用图标）。
4. 首次运行安装后的应用时，按 iOS 提示完成信任和开发者模式设置。
5. 保持 ReSign 在菜单栏运行；设备在线且应用临近到期时会自动续签。

> [!NOTE]
> 远程 Anisette 服务只参与 Anisette 身份注册和 OTP 生成，Apple 账号认证请求由客户端直接发送给 Apple。服务地址必须使用 HTTPS；明文 HTTP 仅允许 `localhost`、`127.0.0.1` 和 `::1`。

## 功能详解

### 软件版本自动更新

导入 IPA 时，ReSign 会扫描包内配置与二进制文件以识别更新来源：找到唯一明确来源时自动绑定，否则打开“软件更新来源”窗口供选择候选或手动填写。之后可随时在应用卡片的“更新来源…”中修改或清除绑定。

| 更新源类型 | 配置说明 | 特点 |
| --- | --- | --- |
| **GitHub Releases** | 仓库地址（如 `https://github.com/owner/repo`） | 检查最新正式 Release 的 IPA 附件；多附件支持通配符（如 `*_ios_*.ipa`）；可选在设置中配置钥匙串保存的 Token |
| **AltStore JSON** | HTTPS 软件源 JSON 地址 | 按原始 Bundle ID 查找应用，按源内顺序选择兼容当前设备系统版本的条目 |

运行期间每小时自动检查一次，也可在应用菜单中手动检查。下载的新版 IPA 会校验文件大小、SHA-256（如提供）、原始 Bundle ID 及版本号，仅在版本或构建号更高时替换本地安装源，并在设备就绪后重签覆盖安装。异常时可随时选择“恢复上一份 IPA 并暂停更新”。

### App Extension 与 App Groups

支持随主应用嵌入 `PlugIns/*.appex`、通过 `NSExtension` 声明的标准 iOS App Extension，包括分享、Action、WidgetKit、通知服务／通知内容、自定义键盘、照片编辑、Intents 等扩展类型：

- **多组件签名**：主应用与各扩展分别使用独立的稳定 Bundle ID 与描述文件，扩展 ID 保留原主应用 ID 后的后缀。
- **扩展与 Widget 引用**：保留 `NSExtension` 配置，并同步重写主应用中对内嵌 Widget 的 Bundle ID 引用。
- **App Groups 映射与兼容**：当前团队已拥有的共享组继续复用；其他组自动映射为稳定的 `group.io.resign.<团队 ID>.<原组名摘要>` 并在当前团队下注册，必要时注入 `ReSignAppGroups.framework` 重定向标准 `FileManager` 共享容器与 `UserDefaults` suite 访问。
- **版本同步与续签**：签名时自动将各扩展版本同步为主应用版本；自动续签以证书及所有组件描述文件中最早的到期时间为准。

### 连接方式对比

| 通道 | 适用场景 | 前置条件 | 优先级 |
| --- | --- | --- | --- |
| **USB 连接** | 首次配对、大包安装、稳定性优先 | 解锁设备并信任此 Mac | 最高（双通道在线时默认选用） |
| **局域网自动发现** | 家庭／办公 Wi-Fi 日常无感续签 | 已 USB 配对并在 Finder 启用“接入 Wi-Fi 时显示此设备” | 次高 |
| **IP 直连** | 校园网等组播受限但 IP 可达的网络 | 已 USB 配对并记录设备，手动填写设备 IPv4／IPv6 地址 | 仅在自动发现不可用时使用 |

<details>
<summary>展开查看局域网连接与 IP 直连详细步骤</summary>

#### 局域网连接

1. 首次通过 USB 连接 iPhone／iPad，解锁设备并信任这台 Mac。
2. 在 Finder 侧边栏选择设备，打开“通用”，勾选“接入 Wi-Fi 时显示此 [设备]”，点击“应用”。参见 [Apple 的 Wi-Fi 连接说明](https://support.apple.com/zh-cn/guide/mac-help/mchlada1d602/mac)。
3. 确认设备与 Mac 位于同一局域网，拔掉 USB，在 ReSign 中点击“扫描设备”，或等待下一轮自动扫描（每轮完成后间隔 10 秒）。
4. 设备状态显示“局域网已连接”后即可导入、安装和自动续签。

普通局域网中无需手动填写 IP；如 macOS 提示局域网访问权限请允许访问。若未发现设备，请先确认 Finder 中可以无线看到设备，并排除访客网络或无线客户端隔离。

#### 校园网等组播受限网络（IP 直连）

1. 先通过 USB 配对设备、开启 Finder 的 Wi-Fi 显示，并让 ReSign 保存设备记录。
2. 在设备“设置 → Wi-Fi → 当前网络 ⓘ”中查看 IP 地址。
3. 在 ReSign 中选中该设备，点击工具栏“通过 IP 连接”，填写 IPv4 或可路由的 IPv6 地址，保存后自动连接（也可右键设备进入）。
4. 拔掉 USB 后，状态显示“IP 直连已连接”即可使用此通道安装和续签。

地址保存到设备记录中，重启后继续使用；变化后需手动更新，留空保存可恢复自动发现。暂不支持主机名、端口、带作用域的 IPv6 链路本地地址或整段网络扫描。IP 直连校验设备身份与配对证书并在连接期间维护无线心跳，安装期间暂停设备扫描以避免干扰。底层通信使用内置固定版本的 libimobiledevice 动态库，详见 [Vendor/MobileDevice/UPSTREAM.md](Vendor/MobileDevice/UPSTREAM.md)。

</details>

## 项目结构

```text
ReSign
├── Sources/ReSign           SwiftUI 界面、状态中枢、签名 / 更新 / 设备 / 容器服务
├── Sources/NativeBridge     设备通信、无线心跳、容器读写与认证桥接（C / Obj-C）
├── Resources                Info.plist、图标与 AppGroupRuntime 兼容框架
├── Vendor                   内置依赖源码、固定版本记录与许可证
├── Tests                    默认隔离单元测试与显式集成测试
├── scripts / Makefile       构建、一致性校验、依赖打包与发布脚本
├── deploy/anisette          Anisette v3 与 Cloudflare Tunnel 部署模板
└── docs                     架构、测试、发布流程、版本说明与展示图
```

延伸文档：[贡献指南](CONTRIBUTING.md) · [AI 协作规范](AGENTS.md) · [设计规范](DESIGN.md) · [架构说明](docs/ARCHITECTURE.md) · [测试说明](docs/TESTING.md) · [发布流程](docs/RELEASING.md) · [后续路线](docs/ROADMAP.md)

## 运行时数据

资料保存在 `~/Library/Application Support/io.resign.mac/`（权限 `0o700`）：

| 路径 | 用途 |
| --- | --- |
| `library.json` | 设备、托管应用、有效期、失败次数与设置（原子写入，写盘失败不更新内存态） |
| `IPAs/` | 导入的 IPA 副本及更新前的单份回滚副本 |
| `Icons/` | 从 IPA 提取的应用图标缓存 |
| `Work/` | 签名与更新校验的临时工作区 |
| `Anisette/` | 认证提供方路由缓存（ADI 身份与密钥保存在钥匙串） |

停止托管只删除本地记录和 IPA 副本，不卸载设备上的应用。退出账号会删除登录会话，但保留已有签名证书，供同一团队再次登录后复用。

## 测试

```sh
make check                    # 静态一致性检查 + 默认单元测试
swift test --filter ReSignTests
```

默认测试不访问真实 Apple 账号或外部 Anisette 服务。真机枚举、匿名 Anisette 集成测试与 GSA 探测需显式开启环境变量，详见 [docs/TESTING.md](docs/TESTING.md)。

## 已知限制

- 支持普通 IPA 和通过 `NSExtension` 声明的单层 App Extension；不处理 ExtensionKit 扩展、嵌套扩展、Watch 子应用／WatchKit 扩展、App Clip、符号链接、特殊文件或 FairPlay 加密的 IPA。
- 仅支持单 Apple 账号，未实现 App Store 应用和多账号；共享组兼容库仅用于 App Groups 访问重定向，不提供通用插件注入功能。
- 局域网连接依赖设备与 Mac 已配对且 Finder 已启用 Wi-Fi 显示；自动连接还需系统能够发现设备。
- 应用退出或 Mac 关机后无法续签；设备需可通信，Apple 服务需可用。
- 令牌过期或再次要求双重认证时，需要用户重新登录。
- 工具为导入的应用生成自己的稳定 Bundle ID，不接管其他工具安装的应用，也不迁移其应用数据。
- Anisette 后端兼容性取决于 Apple 当前认证服务和后端版本。

## 版本与发布

当前版本为 1.1.4，版本号以 `Resources/Info.plist` 为唯一来源。版本说明见 [docs/releases/1.1.4.md](docs/releases/1.1.4.md)。推送 `v主版本.次版本.修订版本` 标签后，GitHub Actions 会运行测试、构建 arm64 应用、打包源码和依赖，并创建 Draft Release。签名、运行器和附件说明见 [docs/RELEASING.md](docs/RELEASING.md)。

## 许可证

项目以 [GPL-3.0](LICENSE) 分发。组件来源和许可证见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
