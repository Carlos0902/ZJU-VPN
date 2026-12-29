# ZJU-VPN

在 macOS 或 Windows 终端输入 `zju-vpn`，即可启动浙大 aTrust 校园 VPN。连接时在本机输入上网账号、密码，并按提示完成验证码。此项目是基于 [ZJU Connect](https://github.com/Mythologyli/zju-connect) 的第三方启动工具。

## 复制给 AI 安装

把下面整段复制给能操作你电脑终端的 AI：

```text
请在我的电脑上安装 https://github.com/Carlos0902/ZJU-VPN 。先识别系统和 CPU 架构，下载该仓库的 main 分支到临时目录（有 Git 可 clone，没有 Git 可下载源码 ZIP 并解压），阅读 README 后在源码根目录运行对应安装脚本：macOS 用 bash install.sh，Windows 用 powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1。请实际完成安装，按 README 刷新当前终端的 PATH，切换到源码目录以外，运行 zju-vpn --version 和 zju-vpn --help 验证，并告诉我以后输入哪个命令启动。到此停止，让我自己在本机交互登录，不要索取账号、密码或验证码。
```

## 手动安装

下载并解压[项目源码 ZIP](https://github.com/Carlos0902/ZJU-VPN/archive/refs/heads/main.zip)，在解压后包含安装脚本的目录打开终端。安装脚本会下载并校验对应架构的 ZJU Connect v1.3.1。Windows 还会下载并校验 [Wintun 0.14.1](https://www.wintun.net/)。

**macOS（Apple 芯片或 Intel）**

```bash
bash install.sh
export PATH="$HOME/.local/bin:$PATH"
zju-vpn --version
```

**Windows（x64 或 ARM64，使用 PowerShell）**

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
$env:Path += ";$env:LOCALAPPDATA\ZJU-VPN\bin"
zju-vpn --version
```

两个平台都应显示 `ZJU Connect v1.3.1`。安装器会设置用户命令路径；Windows 若在已打开的终端应用中仍找不到命令，可完全退出终端应用后重新打开。macOS 默认支持 zsh 和 bash，使用其他 shell 时请将 `~/.local/bin` 加入 PATH。

## 启动与断开

安装完成后，在任意目录执行：

```console
zju-vpn
```

TUN 模式需要创建虚拟网卡和路由。macOS 会通过 sudo 请求本机管理员权限，Windows 会弹出 UAC 提示。随后输入浙大**上网账号**及其密码。如需开通账号或管理密码，可访问[浙大 VPN 自助服务](https://myvpn.zju.edu.cn/)。保持连接窗口打开，在该窗口按 **Ctrl+C** 断开。

换设备时，请输入已成功登录过的**同一个完整上网账号**。例如，若登录成功时用的是 `…@intl.zju.edu.cn`，在另一台设备上也要保留完整邮箱和后缀。使用纯数字上网账号的用户继续输入原账号。若网关返回 `75500000` 并提示剩余次数，先核对两端实际输入的账号，再决定是否重试。

Windows 使用上游推荐的 aTrust TUN、DNS 劫持和 Fake IP 配置。macOS 对 `zju.edu.cn` 和 `cc98.org` 使用分域 DNS，并在网络恢复或切换后尝试重连。

### macOS 长时间运行

- 连上后约每分钟通过当前 VPN 网卡向 `www.cc98.org` 发一次 HTTPS HEAD 请求，失败时再检查 `www.zju.edu.cn`。收到任意 HTTP 状态码都算连通。至少成功过一次后，若两个站点连续三轮都不通，启动器会重建隧道。失败后约每 5 秒复查一次。
- 60 秒内出现三轮 `tcp tunnel connection not allowed`（每轮至少相隔 5 秒）也会触发重连。单个目标可能受网关策略限制，因此每次启动只会单凭这类报错重连一次。重连会中断现有连接，也无法改变网关权限。
- 密码认证被拒后停止自动重试。若网关要求验证码或二次认证，需要在原终端完成。更新启动脚本后，在原窗口按 **Ctrl+C**，再运行 `zju-vpn` 生效。

## 安装验证

### Windows 登录故障诊断

`zju-vpn --diagnose` 查询网关当前公布的认证方式，不提交账号或密码。`zju-vpn --debug` 运行一次正常的交互登录，并记录认证步骤、网关返回的密码错误码、剩余尝试次数（如有）和进程退出码。出现账号锁定提示时请先核对账号状态。

日志位于 `%LOCALAPPDATA%\ZJU-VPN\logs`，文件名和时间戳使用 UTC。`preflight-*.log` 和 `login-*.log` 是 UTF-8 文本，可复制到 Mac 查看。调试登录会记录实际提交给客户端的账号、启动参数、认证步骤和完整报错。

在 Mac 上运行 `zju-vpn --diagnose | tee ~/zju-vpn-mac.log` 可对照客户端版本、认证域、网关提供的登录方式及本地会话缓存是否存在。这条命令不会尝试登录。查看一次成功连接的终端输出，`Already logged in` 表示网关接受了已有会话，`Perform POST /passport/v1/auth/psw` 才表示客户端实际提交了密码认证。仅有缓存文件不足以判断使用了哪条路径。

`zju-vpn --version` 和 `zju-vpn --help` 均可在普通终端运行，无需校园网账号。仓库的[安装测试](https://github.com/Carlos0902/ZJU-VPN/actions/workflows/install.yml)在 macOS 和 Windows 上下载真实客户端，从源码目录以外调用启动命令，并用空账号检查登录入口；Windows 还会实际加载 Wintun DLL。认证、建隧道以及校内资源访问需要使用者在本机登录后验证。
