# 更新记录

> 版本化规则：当前最新状态 = 最新一个版本号；每次更新时递增版本号并新增对应小节（不含预置占位）。

---

## V0

### 核心功能

- **蓝键循环切换音频输出设备**
  - ThinkVantage 蓝键（EC 键盘矩阵坐标 `(5,10)`，无 i8042 扫描码）按下后，循环切换 Windows 默认音频输出设备。
  - 通过 PawnIO + LpcIO 模块只读采样 EC 矩阵识别按键，PowerShell 实现，不依赖 Python。
  - 切换时同时切换 Default / Console / Communications 三个 role，效果与 Windows 自带切换一致。
- **上一页 / 下一页扩展键 → 浏览器后退 / 前进**
  - 键盘「上一页 / 下一页」印刷键同为无扫描码的 EC 矩阵键（实测 `(6,11)` / `(7,11)`），
    识别后注入 `VK_BROWSER_BACK`(0xA6) / `VK_BROWSER_FORWARD`(0xA7)，效果与鼠标侧键一致。
  - 与蓝键共用同一常驻监控进程，不额外增加常驻进程；使用独立状态机实例与独立冷却，互不干扰。
- **OSD 屏显提示**：每次切换弹出设备名提示，约 1.6 秒后淡出。
- **去抖与误触发抑制**：去抖状态机（Feed-Detector，timer 重装载判按键次数）+ 切换冷却。
- **循环过滤**：可配置哪些播放设备不参与蓝键切换。
- **熄屏抑制**：熄屏时按键不触发动作（避免无效 OSD 与误操作）。
- **开机自启**：`-InstallRunKey` 安装为「最高权限、隐藏窗口」计划任务 `ThinkVantageBlueKeyAudio`，
  脚本与 EC 模块复制到纯 ASCII 路径 `C:\BlueKeyAudio\`。

### 涉及文件

- `BlueKeyAudio.ps1`：核心脚本
- `install-BlueKeyAudio.bat` / `uninstall-BlueKeyAudio.bat`：安装 / 卸载脚本
- `payload/LpcIO-0.2.11.bin.b64`：EC 模块（base64）

### 验证

- `-Selftest` 通过；`-SampleOnce` 打印扩展键判定；`-Watch`（仅监控模式）可打印蓝键/扩展键事件。
- 实机验收：蓝键循环切换音频；浏览器内按「上一页/下一页」可正常后退/前进。
