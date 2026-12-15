# CampusConnect 校园网一键连接（v3）

适用于：Windows 11 + 校园网门户认证（门户 58.240.51.118）+ Clash Verge Rev（系统代理 + TUN）。
开机后系统代理还开着，浏览器打不开门户；本工具用桌面快捷方式一键完成：
**关闭系统代理 → 打开门户（手动登录）→ 启动 Clash Verge Rev → 尝试开启 TUN → 恢复系统代理**。

> 本工具**没有在 Windows 上实际运行过**。在 Linux 上只做了 PowerShell 语法检查，并用本地模拟服务测试了门户地址发现、配置读取和 Clash API 调用。第一次使用请看着窗口输出。

## 一、安装

1. 把 `CampusConnect.zip` 解压到任意文件夹。
2. 双击 **`install.bat`**。它会：
   - 把文件复制到 `%LOCALAPPDATA%\CampusConnect\`（例如 `C:\Users\<你的用户名>\AppData\Local\CampusConnect\`）；
   - 在桌面创建快捷方式 **CampusConnect**（带盾牌 + Wi-Fi 图标）。
3. 以后每次开机没网时，双击桌面上的 **CampusConnect** 即可。

不需要管理员权限。安装不会修改注册表、服务或开机启动项。

## 二、每次运行时发生什么

1. 备份当前系统代理设置到安装目录下的 `logs\`。
2. 关闭系统代理（`ProxyEnable=0`），并通知 Windows 刷新。
3. 直连检测是否已联网（不走代理）。
4. 如果没联网：自动找出当前的门户地址并在默认浏览器中打开。门户地址里的 `wlanuserip` 会变，脚本按以下顺序确定：
   1. 联网检测返回的跳转地址（3xx Location）里如果是 58.240.51.118，就用它；
   2. 否则看返回页面正文里的跳转地址；
   3. 再不行，用当前联网网卡的 IPv4 拼成 `http://58.240.51.118/?wlanuserip=<本机IPv4>&basname=&ssid=school`；
   4. 最后用你提供的原始地址。
   
   请在浏览器里登录门户。脚本每 3 秒检测一次，最多等 180 秒。
5. 联网后启动 Clash Verge Rev（如果没在运行）。程序路径从开始菜单 `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Clash Verge\` 里的快捷方式解析，失败时再找常见安装路径。
6. 自动读取 Clash Verge Rev 的配置，找到外部控制器地址和 secret，然后通过 API 开启 TUN 并校验（TUN 状态、虚拟网卡、连通性），最多重试 3 次。如果 TUN 本来就开着，就不再重复切换。
7. **恢复系统代理**（按你的要求默认恢复）。恢复放在启动 Clash 之后，避免 Clash 还没监听端口时系统代理指向空端口。
   - 如果上次运行中途失败，系统代理停在关闭状态，这次会按之前记录的“系统代理开启时”的设置恢复（`logs\desired-proxy.json`）。

结束时的退出码：

| 退出码 | 含义 |
| --- | --- |
| 0 | 全部完成：已联网，TUN 已开启，系统代理已恢复 |
| 1 | 无法修改代理注册表 |
| 2 | 等待门户登录超时 |
| 3 | 找不到或无法启动 Clash Verge Rev（系统代理仍会恢复） |
| 4 | 已联网，系统代理已恢复，但没能通过 API 确认 TUN 已开启，需要手动打开 TUN |

## 三、如何让脚本自动开启 TUN：启用外部控制器

Clash Verge Rev 默认**不开启**外部控制器的 TCP 端口，这时脚本无法自动切换 TUN，会提示你手动打开。开启方法（菜单名来自 Clash Verge Rev 源码中的中文界面文字，实际版本的位置可能略有不同）：

1. 打开 Clash Verge Rev，进入左侧 **「设置」**。
2. 在 **「Clash 设置」** 区域点击 **「外部控制」**。
3. 打开 **「启用外部控制器」**。
4. **「外部控制器监听地址」** 保持默认 `127.0.0.1:9097` 即可。
5. **「API 访问密钥」** 可以自己设置一个；脚本会自动从配置文件读取，不需要填到脚本里。
6. 保存。

脚本读取配置的位置（已从源码核实）：`%APPDATA%\io.github.clash-verge-rev.clash-verge-rev\` 下的 `clash-verge.yaml`（运行时配置）、`config.yaml`、`verge.yaml`。

另外，TUN（「虚拟网卡模式」）需要安装「服务模式」，或者以管理员身份运行 Clash Verge Rev。

## 四、校园网账号密码

- 目前**没有实现自动登录**。调研没有找到针对 58.240.51.118 的可信登录接口：能找到的旧版南航自动登录项目针对的是 222.192.72.253 / 211.65.106.6 的 Dr.COM 接口，和现在的门户地址、参数格式不同。所以现在仍然是打开门户页，由你手动登录。
- 工具可以提前把账号密码加密保存在本机，供以后接入自动登录时使用：
  - 保存或修改：双击运行安装目录里的 `campus-connect.bat`，并加上参数 ` -SetCredential`；或者运行 `powershell -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\CampusConnect\campus-connect.ps1" -SetCredential`。会弹出 Windows 凭据输入框。
  - 清除：同上，参数换成 `-ForgetCredential`。
- 保存方式：PowerShell 的 `Export-Clixml`，用 Windows DPAPI 加密，存到 `%LOCALAPPDATA%\CampusConnect\credential.xml`。只有同一台电脑上的同一个 Windows 用户能解密。密码不会以明文保存，也不会写进日志。
- 之所以选 DPAPI + Clixml 而不是 Windows 凭据管理器：它是 PowerShell 内置功能，不需要额外模块或调用系统 API，更简单可靠。
- 首次运行默认**不会**弹凭据框，因为现在保存了也用不上。

## 五、可选：把门户加入系统代理绕过列表

`fix-bypass.ps1` 会把 `58.240.51.118` 和私有网段追加到系统代理绕过列表 `ProxyOverride`（会先备份）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\CampusConnect\fix-bypass.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\CampusConnect\fix-bypass.ps1" -Restore
```

如果 Clash Verge Rev 自己管理系统代理，它可能会覆盖这个列表；更稳妥的做法是在 Clash Verge Rev 的代理绕过设置里加入 `58.240.51.118`。

## 六、脚本改了什么

- 注册表：只改当前用户的 `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`（运行时临时把 `ProxyEnable` 设为 0，结束后恢复）。
- 文件：只写 `%LOCALAPPDATA%\CampusConnect\` 下的日志、备份和凭据文件。
- 不修改服务、网卡、防火墙、任务计划，不设置开机自启。

## 七、恢复原状与卸载

- 手动恢复系统代理设置：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\CampusConnect\campus-connect.ps1" -Restore
  ```
- 卸载：双击解压目录里的 **`uninstall.bat`**（或安装目录里的）。它会先列出要删除的内容并请你确认，然后删除桌面快捷方式和 `%LOCALAPPDATA%\CampusConnect\` 整个目录，**包括里面保存的凭据、日志和代理备份**。


---

# v3 补充：以管理员身份启动 Clash Verge Rev

用户反馈：打开 TUN 需要以管理员身份运行 Clash Verge Rev，v2 双击后没有以管理员身份打开。

## 默认行为（v3）

- 配置项 `ElevateMode = 'ClashOnly'`（在 `campus-connect.ps1` 顶部）。
- 认证成功后，如果 Clash Verge Rev 没有运行，脚本会**以管理员身份启动它**，此时会弹出一次 UAC，请点「是」。
- CampusConnect 本身、浏览器、代理设置都在普通权限下操作；门户页面通过 explorer.exe 打开。
- 如果 Clash 已经在运行但不是管理员，脚本只提示：请在托盘图标右键退出 Clash Verge Rev，然后重新运行本脚本。
- 退出码 6：Self 模式下检测到当前用户与桌面登录用户不一致，已停止。

## 其他模式

- `ElevateMode = 'Self'`：CampusConnect 自己以管理员身份重新启动（弹一次 UAC）。
- `ElevateMode = 'None'`：不提升。适合已经安装 Clash Verge Rev「服务模式」的情况。

## 推荐的长期做法

在 Clash Verge Rev 中安装「服务模式」（安装时需要一次管理员授权）。之后 TUN 不需要主程序以管理员身份运行，也就不用每次弹 UAC。安装后可把 `ElevateMode` 改为 `'None'`。

## 可选文件（默认不会被调用）

- `optional-clash-admin-task.ps1`：创建以最高权限运行 Clash 的计划任务，之后启动不再弹 UAC。**创建计划任务是系统级改动，需要你同意后才运行。**
- `optional-shortcut-runas.ps1`：给 Clash Verge Rev 的快捷方式设置「以管理员身份运行」。

详细比较见 `plan-v3.md`。
