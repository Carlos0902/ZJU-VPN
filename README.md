# ZJU-VPN

在 macOS 或 Windows 终端输入 `zju-vpn`，即可启动浙大 aTrust 校园 VPN。连接时在本机输入上网账号、密码，并按提示完成验证码。此项目是基于 [ZJU Connect](https://github.com/Mythologyli/zju-connect) 的第三方启动工具。

## 复制给 AI 安装

把下面整段复制给能操作你电脑终端的 AI：

```text
请在我的电脑上安装 https://github.com/Carlos0902/ZJU-VPN 。先识别系统和 CPU 架构，下载该仓库的 main 分支到临时目录（有 Git 可 clone，没有 Git 可下载源码 ZIP 并解压），阅读 README 后在源码根目录运行对应安装脚本：macOS 用 bash install.sh，Windows 用 powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1。请实际完成安装，按 README 刷新当前终端的 PATH，切换到源码目录以外，运行 zju-vpn --version 和 zju-vpn --help 验证，并告诉我以后输入哪个命令启动。到此停止，让我自己在本机交互登录，不要索取账号、密码或验证码。
```

## 手动安装

下载并解压[项目源码 ZIP](https://github.com/Carlos0902/ZJU-VPN/archive/refs/heads/main.zip)，在解压后包含安装脚本的目录打开终端。macOS 使用 ZJU Connect v1.3.1。Windows 从固定的[上游提交 85a7b6d](https://github.com/Mythologyli/zju-connect/commit/85a7b6d287c6cf2c084b6920039ab1542614afe0) 构建开发版，包含登录后继续刷新会话的修复。

**macOS（Apple 芯片或 Intel）**

```bash
bash install.sh
export PATH="$HOME/.local/bin:$PATH"
zju-vpn --version
```

**Windows（x64 或 ARM64，使用 PowerShell）**

更新前请在原 VPN 窗口按 **Ctrl+C** 断开。安装器会校验源码、Go 1.27.5 和 [Wintun 0.14.1](https://www.wintun.net/) 的 SHA-256，在临时目录中构建并验证客户端。无需预装 Go，安装时需要联网下载依赖，可能耗时几分钟。安装器优先使用已有的 `GOPROXY`，未设置时依次尝试 `proxy.golang.org`、`goproxy.cn`。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
$env:Path += ";$env:LOCALAPPDATA\ZJU-VPN\bin"
zju-vpn --version
```

Windows 应显示 `ZJU Connect dev-85a7b6d`，macOS 应显示 `ZJU Connect v1.3.1`。安装器会设置用户命令路径；Windows 若在已打开的终端应用中仍找不到命令，可完全退出终端应用后重新打开。macOS 默认支持 zsh 和 bash，使用其他 shell 时请将 `~/.local/bin` 加入 PATH。

macOS 安装器会在本机有 C 编译器时编译一个小型钥匙串 helper 并安装到应用目录，用于可选凭据缓存；没有开发工具或编译失败不会中断安装，只是无法自动保存凭据，仍可交互登录。

## 启动与断开

安装完成后，在任意目录执行：

```console
zju-vpn
```

TUN 模式需要创建虚拟网卡和路由。macOS 会通过 sudo 请求本机管理员权限，Windows 会弹出 UAC 提示。随后输入浙大**上网账号**及其密码。如需开通账号或管理密码，可访问[浙大 VPN 自助服务](https://myvpn.zju.edu.cn/)。保持连接窗口打开，在该窗口按 **Ctrl+C** 断开。

换设备时，请输入已成功登录过的**同一个完整上网账号**。例如，若登录成功时用的是 `…@intl.zju.edu.cn`，在另一台设备上也要保留完整邮箱和后缀。使用纯数字上网账号的用户继续输入原账号。若网关返回 `75500000` 并提示剩余次数，先核对两端实际输入的账号，再决定是否重试。

Windows 使用上游推荐的 aTrust TUN、DNS 劫持和 Fake IP 配置。macOS 对 `zju.edu.cn` 和 `cc98.org` 使用分域 DNS，并在网络恢复或切换后尝试重连。

### 可选保存上网账号密码

默认运行 `zju-vpn` **不会保存**账号密码；没有已保存凭据时仍逐次交互输入，输入的新密码也不会被保存。

| 用法 | 行为 |
| --- | --- |
| `zju-vpn` | 若存在本工具保存的凭据则自动使用；否则交互输入但不保存。需要验证码或二次认证时仍按终端提示操作。 |
| `zju-vpn --remember` | 强制手动输入账号和密码，不使用旧缓存。仅在本次确实提交了密码认证并成功启动 VPN 客户端后才保存或替换凭据（客户端的 `VPN client started` 出现在实际密码认证 `Perform POST /passport/v1/auth/psw` 之后）；`Already logged in` 不算验证密码成功。认证失败不会覆盖原有凭据。 |
| `zju-vpn --no-cache` | 强制手动输入，跳过缓存的读取和写入，也不使用任何旧客户会话。 |
| `zju-vpn --forget` | 幂等删除本工具保存的凭据；不删除其他钥匙串项，也不删除已有的 `client_data.json`。helper 缺失或钥匙串不可用时会报错并返回非零。 |
| `zju-vpn --diagnose` | 只查看客户端版本和网关认证方式，不提交密码。 |

已保存的密码若被网关拒绝，启动器会删除这份缓存、停止自动重试，并允许改为手动重试；仅网络故障不会删除缓存。`--remember` 的保存发生在客户端启动成功时，因此即使随后按 **Ctrl+C** 断开也已保存。

两个平台的语义一致，但存储方式不同：

- **macOS**：使用当前登录用户的原生 login Keychain（固定 service `ZJU-VPN`，不存到 root 或系统钥匙串）。小型 C helper 在安装时链接 `Security` 框架编译，密码仅经标准输入写入，不经过命令行参数、日志或持久明文文件；启动器以当前登录用户身份调用 helper。钥匙串不可用或 helper 缺失时自动回退为手动登录，不阻断连接。临时受限配置仍按原有方式仅短暂保存在私有临时目录中供客户端读取。
- **Windows**：使用当前 Windows 用户的 DPAPI 加密保存，其他 Windows 用户无法解密读取；同样支持上述模式，Windows 凭据文件与 `client_data.json` 会话缓存相互独立。

`client_data.json` 是 ZJU Connect 的会话缓存（可能包含登录会话/Cookie），不是本工具保存的密码。现在每次登录尝试都使用独立临时 `client_data`，不复用旧 `client_data.json` 或上一次尝试的会话，避免自动登录串号；旧文件会原样保留，可自行决定是否删除。

### Windows 会话刷新

启动器默认每 60 秒请求刷新一次 aTrust 会话。看到 `aTrust session refreshed` 表示网关已确认刷新。若仍出现 `invalid SID`，先暂停其他设备上同一账号的自动重连，再运行 `zju-vpn --no-cache` 重新登录。刷新无法恢复已被网关注销的会话。

客户端自动选择底层网络接口，使用建立隧道前默认 IPv4 网卡的 DNS 解析 VPN 网关。SOCKS 和 HTTP 代理默认只监听 `127.0.0.1:1080` 和 `127.0.0.1:1081`。已设置的 `ZJU_CONNECT_SESSION_REFRESH_INTERVAL`、`ZJU_CONNECT_BIND_INTERFACE`、`ZJU_CONNECT_AUTO_DETECT_INTERFACE`、`ZJU_CONNECT_LOCAL_DNS_SERVER`、`ZJU_CONNECT_SOCKS_BIND` 和 `ZJU_CONNECT_HTTP_BIND` 优先。

### macOS 长时间运行

- 连上后约每分钟通过当前 VPN 网卡向 `www.cc98.org` 发一次 HTTPS HEAD 请求，失败时再检查 `www.zju.edu.cn`。收到任意 HTTP 状态码都算连通。至少成功过一次后，若两个站点连续三轮都不通，启动器会重建隧道。失败后约每 5 秒复查一次。
- 60 秒内出现三轮 `tcp tunnel connection not allowed`（每轮至少相隔 5 秒）也会触发重连。单个目标可能受网关策略限制，因此每次启动只会单凭这类报错重连一次。重连会中断现有连接，也无法改变网关权限。
- 密码认证被拒后停止自动重试；若使用的是已保存凭据，还会删除该缓存。若网关要求验证码或二次认证，需要在原终端完成。更新启动脚本后，在原窗口按 **Ctrl+C**，再运行 `zju-vpn` 生效。

## 安装验证

### Windows 登录故障诊断

`zju-vpn --diagnose` 查询网关当前公布的认证方式，不提交账号或密码。`zju-vpn --debug` 运行一次正常的交互登录，并记录认证步骤、网关返回的密码错误码、剩余尝试次数（如有）和进程退出码。出现账号锁定提示时请先核对账号状态。

日志位于 `%LOCALAPPDATA%\ZJU-VPN\logs`，文件名和时间戳使用 UTC。`preflight-*.log` 和 `login-*.log` 是 UTF-8 文本，可复制到 Mac 查看。调试登录会记录实际提交给客户端的账号、启动参数、认证步骤和完整报错。

在 Mac 上运行 `zju-vpn --diagnose | tee ~/zju-vpn-mac.log` 可对照客户端版本、认证域、网关提供的登录方式；若旧的根目录 `client_data.json` 存在，诊断会标记为 legacy/ignored，因为每次登录尝试现在都使用私有临时 `client_data`。这条命令不会尝试登录。查看一次成功连接的终端输出，`Already logged in` 表示网关接受了已有会话，`Perform POST /passport/v1/auth/psw` 才表示客户端实际提交了密码认证。自动保存严格要求本次实际提交密码认证并启动客户端，不会把 `Already logged in` 当成密码验证成功。

`zju-vpn --version` 和 `zju-vpn --help` 均可在普通终端运行，无需校园网账号。仓库的[安装测试](https://github.com/Carlos0902/ZJU-VPN/actions/workflows/install.yml)在 macOS 上下载客户端、在 Windows 上从固定版本的源码构建客户端，从源码目录以外调用启动命令，并用空账号检查登录入口；Windows 还会实际加载 Wintun DLL。认证、建隧道以及校内资源访问需要使用者在本机登录后验证。
