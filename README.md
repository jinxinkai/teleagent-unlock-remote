# teleagent-unlock-remote

**面向 TeleAgent 云电脑的 Windows 远程访问工具箱 —— 一键开启并验证 RDP 与 OpenSSH Server，幂等、可回滚。**

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue.svg)](#系统要求)
[![Windows](https://img.shields.io/badge/Tested%20on-Windows%20Server%202022-0078D4.svg)](#系统要求)

> **English:** `teleagent-unlock-remote` restores native RDP and OpenSSH Server access on TeleAgent cloud PCs where standard remote channels are disabled or restricted. It configures certificates, firewall rules and services idempotently, then verifies both with real protocol-level checks. Tested on Windows Server 2022.

TeleAgent 云电脑默认通过官方客户端 / 网页入口连接，部分镜像会关闭标准 RDP、限制 SSH 或修改防火墙策略；在**自有或已获授权管理**的云电脑上，手工恢复又涉及注册表、TLS 证书、防火墙、服务账户、`sshd_config` 等多个环节，容易漏配，也难以确认是否真的可用。本项目把整个流程收敛成一个脚本：

- **幂等**：重复运行只修复偏离项，不破坏已有配置；
- **真实验证**：不只是启动服务，还执行 RDP X.224 握手和 SSH banner 检查；
- **可回滚**：所有改动都是标准系统配置，提供回滚命令和配置备份。

## 适用场景与边界

- 核心目标：在受限制的 TeleAgent 云电脑上解锁并启用 Windows 原生 RDP / SSH，用于命令行、自动化和远程运维；
- 主要面向**中国电信 TeleAgent 云电脑**（Windows Server 2022 镜像）及默认关闭 / 限制标准远程通道的 Windows 云主机；
- 前提：你对目标云电脑拥有管理员权限，并已获得使用原生 RDP / SSH 的授权；
- 脚本只修改 Windows 本机配置（注册表、证书、防火墙、服务、`sshd_config`），**不修改 TeleAgent 客户端 / Agent，也不绕过云端控制面或账号体系**；
- 云电脑服务条款、企业安全策略可能限制第三方远程通道，请在合规前提下使用。

## 功能特性

- **RDP**
  - 开启远程桌面，启用 NLA（网络级认证）+ TLS；
  - 自动创建 / 修复自签名证书（RSA 2048 / SHA256），补齐私钥文件 ACL；
  - 兼容中文系统的内置「远程桌面」防火墙规则；
  - TermService 自动启动，加固镜像上自动回退服务账户；
  - X.224 协议级握手验证，失败时自动收集事件日志和证书状态。
- **SSH**
  - 优先使用 Windows Capability 安装 OpenSSH Server，失败时自动回退 GitHub 版 Win32-OpenSSH；
  - 生成主机密钥并收紧 ACL；
  - 可配置端口、密码认证、默认 shell；
  - `sshd` / `ssh-agent` 服务与防火墙规则；
  - banner 验证。
- **通用**
  - 参数化端口、来源 IP 白名单；
  - 详细日志，便于审计和排障；
  - `-VerifyOnly` 只读检查模式。

## TeleAgent 云电脑已知限制

> 原生 RDP / SSH 不等于 TeleAgent 官方客户端：系统可以连接，不代表官方客户端的所有功能都能用。以下是常见限制摘要，完整说明、原因和建议见 [docs/known-limitations.md](docs/known-limitations.md)。

| 类别 | 已知限制 | 影响 / 建议 |
| --- | --- | --- |
| 剪贴板 | RDP 剪贴板重定向通常不可用 | 本地与云电脑之间无法复制粘贴文本、图片、文件；SSH 的复制粘贴仅限本地终端窗口 |
| 文件 / 磁盘 | 本地驱动器重定向通常不可用；官方文件入口一般只挂载 `D:\data` | 用 `scp` / `sftp` 或 `D:\data` 中转，不要把唯一副本放在 C 盘 |
| USB / 外设 | USB、打印机、智能卡、摄像头、麦克风、音频重定向通常不可用 | USB Key、加密狗、本地打印机等业务可能无法直接在云电脑使用 |
| 显示 / 图形 | 多显示器、动态分辨率、GPU / 3D 加速受限 | 建议固定单屏、固定分辨率；Blender、CAD、视频等负载性能明显下降 |
| 会话 | 通常为单会话；RDP 登录可能踢掉官方客户端 / 网页会话 | 不要同时使用两种入口，切换前保存工作 |
| 系统盘 / 持久化 | 部分镜像关机、重启、换镜像后系统盘和配置会还原 | 重要文件放 `D:\data` 并外部备份；重启后可能需要重跑脚本 |
| 网络 / 端口 | 云电脑多在 NAT / 网关后，平台安全组可能只放行官方端口 | 原生 RDP/SSH 可能需要 VPN / 内网访问；不要把 3389/22 直接暴露公网 |
| 账户 | 本地 Administrator 密码可能由平台托管或随机生成 | 不知道本地密码时无法直接登录；修改密码可能导致官方客户端自动登录失效 |
| 输入 / 快捷键 | 输入法、`Ctrl+Alt+Del`、`Win`、`Alt+Tab` 可能被客户端拦截 | 用 mstsc 菜单「发送 Ctrl+Alt+Del」；中文输入异常时可改用文件传输 |
| 审计 / 合规 | 原生通道不经过官方客户端的水印、录屏、DLP / 审计 | 受监管环境慎重使用，仅限自有或已授权设备 |
| 性能 | 可能没有 UDP / RemoteFX / GPU 加速 | 图形和视频体验低于官方客户端，建议以命令行和远程运维为主 |

如果你主要需要剪贴板、外设和图形办公，官方客户端通常更合适；本项目更适合命令行、自动化和远程运维场景。

## 系统要求

| 项目 | 要求 |
| --- | --- |
| 操作系统 | Windows Server 2022（实测 10.0.20348）；Server 2019 / Windows 10 / 11 理论可用但未完整测试 |
| PowerShell | Windows PowerShell 5.1+ |
| 权限 | 管理员（脚本会自动请求提升，`Enable-RdpSsh.cmd` 也能自动提权） |
| 网络 | 使用 Windows Capability 安装 OpenSSH 时需要访问 Windows Update；否则需要能访问 GitHub 下载 Win32-OpenSSH |

## 快速开始

### 1. 获取代码

```powershell
git clone https://github.com/<your-username>/teleagent-unlock-remote.git
cd teleagent-unlock-remote
```

也可以直接下载 ZIP 解压。如果脚本来自浏览器下载，可能带有「网络标记」，先解除：

```powershell
Unblock-File .\Enable-RdpSsh.ps1
```

### 2. 运行

最简单：右键 `Enable-RdpSsh.cmd` →「以管理员身份运行」（直接双击也会自动请求 UAC）。

在管理员 PowerShell 中：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Enable-RdpSsh.ps1
```

### 3. 常用示例

```powershell
# 只验证当前状态，不做任何修改
.\Enable-RdpSsh.ps1 -VerifyOnly

# 自定义端口 + 只允许指定来源 IP（公网机器强烈建议）
.\Enable-RdpSsh.ps1 -RdpPort 13389 -SshPort 2222 -AllowedSourceAddress 203.0.113.10,10.0.0.0/24

# 只开 RDP / 只开 SSH
.\Enable-RdpSsh.ps1 -SkipSsh
.\Enable-RdpSsh.ps1 -SkipRdp
```

- 退出码：`0` = RDP 与 SSH 均验证通过；`1` = 有项目未通过（详见日志）。
- 日志：`C:\ProgramData\RdpSshSetup\setup-<时间戳>.log`。

## 参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-RdpPort` | `3389` | RDP 监听端口（同时同步防火墙规则） |
| `-SshPort` | `22` | sshd 监听端口 |
| `-RdpServiceAccount` | `LocalSystem` | TermService 运行账户：`LocalSystem` / `NetworkService` |
| `-NoAccountFallback` | 关 | 关闭「NetworkService 失败后自动退回 LocalSystem」的行为 |
| `-PasswordAuthentication` | `yes` | sshd 是否允许密码登录（`yes` / `no`） |
| `-DefaultShell` | `powershell` | SSH 默认 shell（`powershell` / `cmd` / `pwsh` / 绝对路径） |
| `-AllowedSourceAddress` | 空（不限） | 防火墙允许的来源地址，如 `192.0.2.10`、`10.0.0.0/24` |
| `-OpenSshVersion` | `v10.4.0.0p1-Preview` | Windows 功能安装失败时，从 GitHub 下载的 Win32-OpenSSH 版本 |
| `-SshInstallRoot` | `C:\Program Files\OpenSSH` | GitHub 回退安装目录 |
| `-SkipRdp` / `-SkipSsh` | 关 | 跳过对应部分 |
| `-VerifyOnly` | 关 | 仅验证，不做任何修改 |

## 脚本做了什么

### RDP

1. 注册表：`fDenyTSConnections=0`、`TSUserEnabled=1`；`WinStations\RDP-Tcp` 下设置 `PortNumber`、`UserAuthentication=1`（NLA）、`SecurityLayer=2`（TLS）、`MinEncryptionLevel=2`。
2. 修正 `Services\TermService\RequiredPrivileges` 的类型（必须为 `REG_MULTI_SZ`；写成 `REG_SZ` 会导致服务报「参数不正确」而无法启动）。
3. 证书：`LocalMachine\Remote Desktop` 中没有 `CN=<计算机名>` 且带私钥的有效证书时，自动生成自签名证书（RSA2048 / SHA256 / SChannel，5 年）并发布到该存储；旧版本生成的 SHA1 证书会被删除并重建，因为加固后的 Server 2022 / Schannel 可能拒绝 SHA1 证书（表现为端口已监听但握手被重置）。同时直接对证书私钥文件授予 `SYSTEM` / `Administrators` / `NETWORK SERVICE` / `NT SERVICE\SessionEnv` / `NT SERVICE\TermService` 访问权限（只改父目录 ACL 对 `MachineKeys` 下受保护的私钥文件无效）；新建证书时还会写入 `SSLCertificateSHA1Hash` 固定使用该证书，并清理指向已删除 / 过期证书的旧值。
4. 防火墙：启用内置「远程桌面」组（按语言无关的 group id `@FirewallAPI.dll,-28752` 匹配），并额外创建 `RDP-Tcp-<端口>` 入站规则。
5. 服务：`TermService` 设为自动，按需切换运行账户、重启，并最多等待 45 秒确认端口真正进入 LISTEN。
6. 验证：TCP 连接 + 发送 X.224 Connection Request，要求收到 `0x0e 0xD0` 协商应答，并解析协商出的协议（RDP / TLS / CredSSP）；TermService 刚启动时可能短暂拒绝连接，脚本会在 30 秒内重试，失败时自动收集最近 10 分钟的 RDP 事件日志和证书状态。

### SSH

1. 安装：优先 `Add-WindowsCapability -Name OpenSSH.Server*`；若失败（例如 WSUS 指向不可用源，报 `0x80240438`）自动回退为下载 GitHub [Win32-OpenSSH](https://github.com/PowerShell/Win32-OpenSSH/releases) 包，解压到 `C:\Program Files\OpenSSH` 并执行 `install-sshd.ps1`。
2. 主机密钥：`ssh-keygen -A`；私钥 ACL 收紧为 `SYSTEM` + `Administrators`；存在 `FixHostFilePermissions.ps1` 时一并执行。
3. `C:\ProgramData\ssh\sshd_config` 重写（自动备份 `.bak-<时间戳>`）：端口、日志、`PubkeyAuthentication yes`、`PasswordAuthentication`、`PermitRootLogin no`、`StrictModes yes`、`MaxAuthTries 5`、`Subsystem sftp`，并让 `administrators` 组使用 `administrators_authorized_keys`。
4. 默认 shell：`HKLM\SOFTWARE\OpenSSH\DefaultShell`。
5. 服务：`sshd`、`ssh-agent` 均设为自动并启动 / 重启。
6. 防火墙：`OpenSSH-Server-In-TCP-<端口>` 入站放通（同步内置 OpenSSH 规则）。
7. 验证：连接端口并读取 banner，必须以 `SSH-` 开头。

## 验证

脚本结束时会打印摘要，例如：

```text
RDP: OK  - listening on 0.0.0.0:3389, X.224 negotiation ok (protocol: CredSSP/NLA)
SSH: OK  - 0.0.0.0:22 -> SSH-2.0-OpenSSH_for_Windows_10.4
TermService: Running / Auto (account LocalSystem)
sshd: Running / Auto , ssh-agent: Running / Auto
```

## 安全建议

1. **改端口 + 限来源**：`-RdpPort 13389 -SshPort 2222 -AllowedSourceAddress <你的固定IP>`。不传 `-AllowedSourceAddress` 时，两个端口默认对所有来源开放。
2. **改用密钥登录**：把公钥写入
   - 普通用户：`C:\Users\<用户>\.ssh\authorized_keys`
   - 管理员组：`C:\ProgramData\ssh\administrators_authorized_keys`（脚本已创建并设好 ACL）

   确认密钥可登录后，再执行 `.\Enable-RdpSsh.ps1 -PasswordAuthentication no`。
3. **RDP 保持 NLA**（`UserAuthentication=1`）+ 强密码 / 账户锁定策略。
4. **云厂商安全组同样需要放通对应端口**（脚本只改本机防火墙）。
5. **关于 LocalSystem**：如遇加固镜像的 Event 17 问题，TermService 会以 `LocalSystem` 运行，权限高于 `NetworkService`。请务必保持 NLA 并限制来源 IP；详见 [docs/troubleshooting.md](docs/troubleshooting.md#加固镜像termservice-以-networkservice-启动时-event-id-17)。

## 已知问题与排障

### TermService 以 NetworkService 启动时 Event ID 17

部分经过等保 / 安全加固的 Windows Server 2022 镜像上，`TermService` 以默认账户 `NT AUTHORITY\NetworkService` 运行时，每次启动都会产生 `Microsoft-Windows-TerminalServices-LocalSessionManager/Operational` 的 **Event ID 17**：「远程桌面服务启动失败，状态代码 0x80070005（拒绝访问）」，且 3389 永远不会进入监听。改为 `LocalSystem` 后立即恢复。

脚本默认使用 `LocalSystem`；如显式传入 `-RdpServiceAccount NetworkService`，失败后会自动回退到 `LocalSystem` 并记录告警（可用 `-NoAccountFallback` 关闭）。详细分析见 [docs/troubleshooting.md](docs/troubleshooting.md#加固镜像termservice-以-networkservice-启动时-event-id-17)。

### RDP 端口监听但握手失败

通常是 RDP 证书私钥 ACL 不完整，或证书是 SHA1 签名。脚本会自动修复，重新运行一次即可。详见 [docs/troubleshooting.md](docs/troubleshooting.md#rdp端口已监听但握手失败)。

### mstsc 登录后蓝屏，只显示「拒绝访问 / Access Denied」

这不是 BSOD，而是会话授权 / 用户登录阶段被拒绝，常见原因是账户没有远程登录权限、空密码限制、凭据缓存或用户配置文件损坏。排查清单见 [docs/troubleshooting.md](docs/troubleshooting.md#rdpmstsc-登录后蓝屏只显示拒绝访问--access-denied)。

更多 SSH 问题和诊断信息收集方法也见 [docs/troubleshooting.md](docs/troubleshooting.md)。

## 回滚

```powershell
# 关闭 RDP 与 SSH 服务
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 1
Stop-Service sshd; Set-Service sshd -StartupType Disabled

# 删除本脚本创建的防火墙规则（按实际端口替换）
Remove-NetFirewallRule -Name RDP-Tcp-3389, OpenSSH-Server-In-TCP-22 -ErrorAction SilentlyContinue

# 删除自签名 RDP 证书
Get-ChildItem 'Cert:\LocalMachine\Remote Desktop' | Where-Object Subject -eq "CN=$env:COMPUTERNAME" | Remove-Item
```

`sshd_config` 的历次版本保留在 `C:\ProgramData\ssh\sshd_config.bak-<时间戳>`。如果修改过端口，记得同步恢复 `WinStations\RDP-Tcp\PortNumber` / `sshd_config` 中的端口。

## 项目结构

```text
.
├─ Enable-RdpSsh.ps1        # 主脚本
├─ Enable-RdpSsh.cmd        # 双击入口（自动请求管理员权限）
├─ README.md
├─ LICENSE
├─ .gitattributes           # 统一脚本换行符（CRLF）
├─ .gitignore
└─ docs/
   ├─ known-limitations.md  # TeleAgent 云电脑已知限制
   └─ troubleshooting.md    # 常见问题与深度排障
```

## 贡献

欢迎提交 Issue 和 Pull Request。提交前建议：

1. 在干净的 Windows 虚拟机中测试，并说明系统版本 / build；
2. 不要提交本机备份、日志、证书、私钥或任何敏感信息；本机排障备份已移到仓库外，`.gitignore` 也会忽略 `_local-backup/`；
3. 保持脚本幂等：重复执行不应产生副作用或覆盖用户有意修改的配置。

## 免责声明

本项目会修改系统注册表、证书存储、防火墙和服务配置。请仅在**你拥有或已获授权管理**的机器上使用，并在生产环境操作前做好快照 / 备份。

## License

[MIT](LICENSE)
