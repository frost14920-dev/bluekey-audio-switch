# 蓝键切换音频输出 —— 部署包说明

## 这是什么

把 X210 蓝键「循环切换 Windows 默认音频输出」的一整套部署，打包成可在**同类机器**上双击安装的 bat。

## 包里有什么

| 文件 | 作用 |
|---|---|
| `install-BlueKeyAudio.bat` | 一键部署：拷文件 + 检查 PawnIO 驱动 + 注册开机自启 + 立即启动 |
| `uninstall-BlueKeyAudio.bat` | 一键卸载：停进程 + 删任务 + 删 Run 项 + 删目录 |
| `BlueKeyAudio.ps1` | 核心脚本（110088 字节：蓝键切音频 + 上一页/下一页→浏览器后退/前进 + OSD 屏显） |
| `payload/LpcIO-0.2.11.bin.b64` | EC 模块（18076 字节）的 base64 形式。**仓库里没有原始 `.bin`**——二进制经文本通道传会被损坏，所以改存 base64，安装 bat 会用 `certutil -decode` 还原成字节完全一致的 `.bin`（MD5 `05f0aec0…`），还原后脚本照常校验哈希 |

> 拿到 `.bin` 的老版本包可以直接用；从 GitHub 克隆的包里没有 `.bin`，安装时自动解码，不需要你手动处理。

## 从 GitHub 取包

```cmd
git clone https://github.com/frost14920-dev/bluekey-audio-switch.git
cd bluekey-audio-switch
install-BlueKeyAudio.bat
```

没有 git 也行：网页上点 `Code → Download ZIP`，解压后双击 `install-BlueKeyAudio.bat`。

## 在别的电脑上用，必须先满足这三个条件

1. **装好了 PawnIO 2.0.0 驱动** —— 脚本依赖 `C:\Program Files\PawnIO\PawnIOLib.dll`（版本锁死 2.0.0，哈希 `d71f62627...`）。驱动不在本部署包里，需自行安装。
2. **是同 EC 主板的机型**（X210 / 同类）—— 蓝键靠读 EC 矩阵坐标 `(5,10)` 识别，行寄存器 `0xFA`、列 `0xFB`、Fn `0xCA`、timer `0x25`。**不同主板坐标多半不同，装了也触发不了**，需先 `-SampleOnce` 采样确认。
3. **绑核核号要重算** —— 脚本里 `$CPU_AFFINITY = @(20,21)` 是 Core Ultra 9 185H 的 2 个 LP-E 核。别的 CPU 要按逻辑核拓扑改，纯 P 核机器可留空 `@()`。

## 部署步骤

1. 在目标机装好 PawnIO 2.0.0 驱动。
2. 把整个部署包文件夹拷过去。
3. 双击 `install-BlueKeyAudio.bat`（会自动请求管理员权限）。
4. 按蓝键测试，屏幕下方应弹出设备名并循环切换。

## 扩展键：上一页 / 下一页 → 浏览器后退 / 前进

除蓝键切音频外，本脚本也接管了键盘上的「上一页 / 下一页」印刷键 —— 它们和蓝键一样是没有扫描码的 EC 矩阵键
（坐标 上一页=(6,11)、下一页=(7,11)），按下后映射为浏览器后退 / 前进（`VK_BROWSER_BACK`/`VK_BROWSER_FORWARD`），
效果与鼠标侧键一致。无需额外配置，脚本部署后即生效。
## 换机后一定要先做的验证

```powershell
# 看蓝键在目标机上的真实 EC 坐标（关键！不一定是 5,10）
powershell -ExecutionPolicy Bypass -File "BlueKeyAudio.ps1" -SampleOnce

# 确认 PawnIO 版本与模块哈希
powershell -ExecutionPolicy Bypass -File "BlueKeyAudio.ps1" -Check

# 列出输出设备与循环顺序（不用管理员）
powershell -ExecutionPolicy Bypass -File "BlueKeyAudio.ps1" -ListAudio
```

如果 `-SampleOnce` 按蓝键时坐标不是 `(5,10)`，需要改脚本开头的 `$KEY_COORD = @(5,10)` 和相关的行/列寄存器地址，再重新部署。

## 卸载

双击 `uninstall-BlueKeyAudio.bat`，或运行：

```powershell
powershell -ExecutionPolicy Bypass -File "C:\BlueKeyAudio\BlueKeyAudio.ps1" -UninstallAutostart
```

## 完整技术细节

见用户级技能 `thinkvantage-bluekey` 的 `SKILL.md`（含 EC 三字节语义、去抖状态机、踩坑清单、重启自检判据）。
