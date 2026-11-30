# 排障指南

本文汇总 `Enable-RdpSsh.ps1` 使用过程中最常见的问题。排查前先确认三件事：

1. 脚本是以**管理员权限**运行的；
2. 日志在 `C:\ProgramData\RdpSshSetup\setup-<时间戳>.log`，最后一次运行的路径会打印在控制台末尾；
3. 可以先执行 `.\Enable-RdpSsh.ps1 -VerifyOnly`，只检查、不改配置。

---

## RDP：端口已监听，但握手失败

典型输出：

```text
RDP: FAIL - listening but handshake failed ... 远程主机强迫关闭了一个现有的连接
```

端口已经监听，但 TermService 在 TLS / X.224 握手阶段重置了连接。常见原因有两个：

### 1. RDP 证书私钥的 ACL 不完整

`New-SelfSignedCertificate` 创建的私钥文件默认只有 `SYSTEM` 和 `Administrators`，而 RDP 还需要：

- `NETWORK SERVICE`（读取）
- `NT SERVICE\SessionEnv`（完全控制）
- `NT SERVICE\TermService`（读取）

只对 `MachineKeys` 父目录执行 `icacls` **不会生效**，因为这些私钥文件带保护 ACL、不继承父目录权限。脚本会定位 `Crypto\RSA\MachineKeys` 或 `Crypto\Keys` 下的私钥文件并直接补齐 ACL。

### 2. RDP 证书是 SHA1 签名

旧版脚本调用 `New-SelfSignedCertificate` 时没有指定 `-HashAlgorithm`，PowerShell 5.1 默认生成 `sha1RSA` 证书。加固后的 Server 2022 / Schannel 策略可能拒绝 SHA1 证书，结果同样是端口能监听、TLS 握手被重置。

确认方法：

```powershell
certutil -store "Remote Desktop"
```

或打开证书属性查看「签名算法」。

### 脚本会自动做什么

1. 找到 `Remote Desktop` 存储中证书对应的私钥文件（支持 `Crypto\RSA\MachineKeys` 和 `Crypto\Keys`）；
2. 直接对私钥文件补齐 `NETWORK SERVICE` / `NT SERVICE\SessionEnv` / `NT SERVICE\TermService` 的 ACL；
3. 自动删除 `CN=<计算机名>` 的旧 SHA1 证书，使用 `-HashAlgorithm SHA256` 重新生成；
4. 删除指向不存在或已过期证书的 `SSLCertificateSHA1Hash` 注册表值；
5. 重启 TermService 后在 30 秒内重试 X.224 握手，失败时输出相关事件日志、证书和私钥可读性。

重新运行一次完整脚本即可修复（不需要删除现有证书）：

```powershell
.\Enable-RdpSsh.ps1
```

如果仍然失败，把日志中 `RDP: FAIL` 后面的 `[ERR]` 行（尤其是 Event 17/33、TermDD 事件）贴到 Issue 里即可继续定位。

---

## RDP：mstsc 登录后蓝屏，只显示「拒绝访问 / Access Denied」

先说结论：如果看到的是 RDP 窗口变成蓝色、中间只有「拒绝访问 / Access Denied」和一个「确定」按钮，**这不是 Windows 蓝屏死机（BSOD）**。它表示 TCP、TLS、NLA 都已经通过，服务器是在**会话授权 / 用户登录**阶段拒绝了登录。排查方向是「这个账户有没有远程登录权限、能不能加载用户配置文件」，不是显卡驱动。

按以下顺序检查目标机：

### 1. 账户远程登录权限（最常见）

- `lusrmgr.msc`：用户必须在 `Remote Desktop Users` 或 `Administrators` 组；
- `secpol.msc` → 本地策略 → 用户权限分配：
  - 「允许通过远程桌面服务登录」至少包含 `Administrators` 和 `Remote Desktop Users`；
  - 「拒绝通过远程桌面服务登录」不能包含该用户或其所属组（拒绝优先于允许）；
- 域环境用 `gpresult /h report.html` 检查域 GPO 是否覆盖了本地设置。

### 2. 空密码与账户状态

- 默认 `LimitBlankPasswordUse=1`：空密码账户只能本地登录，RDP 会表现为认证通过后「拒绝访问」；
- 用 `net user <用户>` 确认 `Password required`、`Password expires`、`Account active`，以及登录时段 / `Log On To` 限制。

### 3. 凭据与保存的密码

- 工作组的机器用 `.\<用户>` 或 `<计算机名>\<用户>`，不要用 `MicrosoftAccount\...`；
- `cmdkey /list` 查看旧凭据，`cmdkey /delete:TERMSRV/<IP>` 删除后重新输入。

### 4. 用户配置文件损坏

`C:\Users\<用户>` 权限损坏或 `ProfileList` 状态异常时，认证通过后桌面加载失败，也会显示「Access Denied」。用另一个管理员登录，在「系统属性 → 高级 → 用户配置文件」删除该缓存配置后重登。

### 5. RDP Wrapper / 第三方 termsrv 补丁

- 检查 `(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters').ServiceDll`；
- 正常值应为 `C:\Windows\System32\termsrv.dll`。若指向 `rdpwrap.dll`，说明装过 RDP Wrapper；
- RDP Wrapper 不支持 Windows Server 2022 build 20348（内置 `rdpwrap.ini` 只到 10.0.17763），可能导致 TermService 崩溃或登录被拒。卸载并恢复原生 DLL：

```powershell
msiexec /x '{37EA5771-3352-4A52-9FAC-9297331DAEBD}' /qn
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters' -Name ServiceDll -Value 'C:\Windows\System32\termsrv.dll'
Restart-Service TermService -Force
```

### 6. 用事件日志定位卡在哪一步

- `TerminalServices-RemoteConnectionManager/Operational` 的 **1149** = NLA 认证成功；
- `TerminalServices-LocalSessionManager/Operational` 的 **21/22** = 会话登录成功 / Shell 启动；
- 只有 1149、没有 21/22 → 卡在授权或配置文件阶段；
- Security 4625 的 `Status` / `SubStatus` 可区分：
  - `0xC000015B`：无远程登录权限
  - `0xC000006E`：账户限制
  - `0xC0000234`：账户锁定
  - `0xC0000072`：账户禁用

如果确实是带 STOP CODE 的真蓝屏（例如 `DRIVER_IRQL_NOT_LESS_OR_EQUAL`），先关闭 mstsc 的本地驱动器重定向（选项 → 本地资源 → 详细信息 → 取消「驱动器」），再检查 `C:\Windows\Minidump` 与显卡 / 网卡驱动；RDP 的 `rdpdr.sys` 和重定向驱动是常见原因。

---

## 加固镜像：TermService 以 NetworkService 启动时 Event ID 17

**现象：** 在部分经过等保 / 安全加固的 Windows Server 2022 镜像上，`TermService` 以默认账户 `NT AUTHORITY\NetworkService` 运行时，每次启动都会产生：

```text
Microsoft-Windows-TerminalServices-LocalSessionManager/Operational
Event ID 17: 远程桌面服务启动失败，状态代码 0x80070005（拒绝访问）
```

并且 RDP 端口永远不会进入监听。把服务账户改为 `LocalSystem` 后监听立刻建立、RDP 握手正常。

**已排除的方向（在某台加固镜像上实测无效）：**

- RDP-Tcp / 证书 / SystemCertificates / MachineKeys 等注册表与文件 ACL
- `SeTcbPrivilege`、`SeCreateTokenPrivilege`（已按默认值补回）
- `StartRCM` / `TSUserEnabled`
- `CertPropSvc` / `SessionEnv` 依赖服务
- GPO、端口占用、RdpCoreTS 注册、DCOM 限制、WDAC / AppLocker / SRP
- Procmon 全量抓包：整个启动过程仅 1 条可解释为正常重试的 ACCESS DENIED，且失败点之后 termsrv 完全不再产生文件 / 注册表 / 网络 IO

把 `NETWORK SERVICE` 临时加入 `Administrators` 组后监听即可建立，说明拒绝发生在一个 **Procmon 看不到的 ACL / 成员资格检查**上（win32k 对象或 LSA / RPC 服务端），而该镜像的加固策略在其中缺少 `NETWORK SERVICE` 的授权。

**脚本的处理：** 默认使用 `LocalSystem`；如显式传入 `-RdpServiceAccount NetworkService`，脚本会在失败后**自动回退**到 `LocalSystem` 并记录告警（可用 `-NoAccountFallback` 关闭）。

> **安全提示：** 以 `LocalSystem` 运行的 TermService 权限高于 `NetworkService`（Windows 2003 时代 RDP 服务本身就是 SYSTEM）。请务必保持 `UserAuthentication=1`（网络级认证 NLA，脚本已设置），并用 `-AllowedSourceAddress` 限制来源 IP。

---

## SSH

### `Add-WindowsCapability` 失败（0x80240438 等）

常见于 WSUS 指向了不可用源。脚本会自动回退为下载 GitHub [Win32-OpenSSH](https://github.com/PowerShell/Win32-OpenSSH/releases) 包并安装到 `C:\Program Files\OpenSSH`。如果服务器不能访问外网，请先在可联网机器下载对应版本的 `OpenSSH-Win64-<version>.zip`，解压后用 `install-sshd.ps1` 安装，或给脚本提供一个可访问的源。

### 公钥登录不生效

- 普通用户：`C:\Users\<用户>\.ssh\authorized_keys`
- `administrators` 组成员：`C:\ProgramData\ssh\administrators_authorized_keys`

管理员组的公钥文件权限必须是 `SYSTEM` + `Administrators`，且不能继承其他权限。脚本会创建该文件并收紧 ACL；如果手工改过，重新执行一次脚本即可修复：

```powershell
.\Enable-RdpSsh.ps1 -SkipRdp
```

### 修改 `sshd_config` 后连接失败

脚本每次重写前都会备份到 `C:\ProgramData\ssh\sshd_config.bak-<时间戳>`。可以先恢复备份，再检查 `sshd` 服务状态和 Windows 事件日志中的 `sshd` 记录：

```powershell
Get-Service sshd
Get-WinEvent -LogName Application -ProviderName sshd -MaxEvents 20
```

---

## 收集诊断信息

提交 Issue 时，建议附上：

- Windows 版本 / 内部版本号：`winver` 或 `[Environment]::OSVersion.VersionString`
- 脚本完整日志：`C:\ProgramData\RdpSshSetup\setup-*.log`
- `-VerifyOnly` 的输出
- 相关事件日志（TermService、TermDD、sshd）
- 如果涉及证书：`certutil -store "Remote Desktop"` 的输出

请先脱敏：不要上传密码、私钥、主机名、内网 / 公网 IP、域名或任何敏感业务信息。脚本日志默认会记录计算机名和本机 IP，分享前请替换成占位符。
