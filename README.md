# JoyConBridge

macOS 菜单栏小工具：通过 IOKit HID 直连 Nintendo Switch Joy-Con（左/右各一只），将**双手独立体感数据**以 **Cemuhook DSU 协议**（UDP 26760）广播给本地模拟器（Astris 等 Ryujinx 系），让《有氧拳击》（Fitness Boxing）一类需要双手挥拳体感的游戏在 macOS 上真正可玩。

## 功能特性

- 双 Joy-Con 各自独立 IMU（加速度计 + 陀螺仪），slot 0 = 左手、slot 1 = 右手
- 标准 Cemuhook DSU 服务端（`DSUC`/`DSUS`，版本 1001），端口 `26760`
- 蓝牙 HID 直连，自动完成初始化序列：启用震动 → 启用 IMU → 读取 SPI 工厂/用户校准 → 切换 0x30 全报文模式
- 校准数据按官方公式换算（accel = 4/(sens−origin) G，gyro = 936/(sens−origin) °/s），静止时 |a| ≈ 1 g
- 初始化带超时重试（单手柄休眠唤醒、双手柄竞争均可自愈）
- 按键 / 摇杆数据同样经 DSU 镜像（配合 `dsuMirrorInput` 可走 DSU 输入）
- 菜单栏实时状态：连接状态、上报频率（Hz）、客户端订阅数、日志

## 系统要求

- macOS 13 (Ventura) 及以上
- 蓝牙（Joy-Con 通过系统蓝牙配对）
- 构建需 Xcode Command Line Tools（Swift 5.9+）

## 安装

**方式一：下载发布包**

1. 下载 `JoyConBridge-1.0-macOS.dmg`，打开后把 `JoyConBridge.app` 拖入「应用程序」
2. 首次打开如提示未验证，右键 →「打开」，或执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/JoyConBridge.app
   ```

**方式二：从源码构建**

```bash
git clone git@github.com:ubui/JoyConBridge.git
cd JoyConBridge
zsh scripts/assemble-app.sh
# 产物：dist/JoyConBridge.app 与 dist/JoyConBridge-1.0-macOS.dmg
```

仅编译不打包：

```bash
swift build -c release --disable-sandbox
```

## 使用说明

### 1. 配对 Joy-Con

1. 系统「系统设置 → 蓝牙」中，长按 Joy-Con 侧面小圆钮进入配对模式，分别配对左、右两个手柄
2. **注意**：手柄长时间不用会自动休眠，此时连不上属于正常现象——按一下手柄任意键唤醒即可，不是软件故障

### 2. 启动 JoyConBridge

打开 `JoyConBridge.app`，菜单栏出现图标。点开面板可看到：

- DSU 服务状态（`:26760 运行中`）
- 左 / 右 Joy-Con 连接状态与上报频率（正常静止约 60 Hz）
- DSU 客户端订阅数

**手柄连接顺序**：两个手柄都唤醒后各按一下任意键；若某只手柄未连接，点菜单「停止服务」再「启动服务」重试，或关闭蓝牙再打开。

### 3. 配置 Astris（原版模拟器）

以 Astris 1.0.32 为例（其他 Ryujinx 系同理）：

1. 打开 Astris → 设置 → 控制器（Input）
2. 开启 **「Route motion through DSU (CemuHook)」**（体感走 DSU）
3. DSU 服务器填 `127.0.0.1`，端口 `26760`
4. 槽位分配：
   - **玩家 1 → slot 0（左手柄体感）**
   - **玩家 2 → slot 1（右手柄体感）**（双手体感游戏如《有氧拳击》按此分配）
5. 按键部分可选 Gamepad（macOS 原生 Joy-Con 支持）；如需按键也走 DSU，开启 `dsuMirrorInput`

也可以直接写配置文件 `~/Library/Preferences/Astris.plist` 的 `ryujinxOptionsKey`（JSON）：

```json
"playerInputConfig": {
  "player1": {
    "backend": "gamepad",
    "controllerType": "joyconPair",
    "enableMotion": true,
    "enableCemuHookMotion": true,
    "dsuServerHost": "127.0.0.1",
    "dsuServerPort": 26760,
    "dsuSlot": 0,
    "dsuAltSlot": 1
  }
}
```

### 4. 进游戏验证

- 静止放桌上：不应触发挥拳（若触发说明该手柄校准异常，见下方排障）
- 挥动右手：应对应右手出拳；左手同理
- 若轴向反了（挥右手动了左手），改槽位分配（对调 0/1）即可

## 工作原理

```
Joy-Con (蓝牙 HID)
   │  IOKit IOHIDManager  ·  报文 0x30（按钮/摇杆/IMU 60Hz）
   ▼
JoyConBridge (本工具)
   │  SPI 0x6020/0x8026 校准换算  ·  IMU 双手分槽
   ▼
DSU Server (UDP 127.0.0.1:26760, Cemuhook 协议)
   ▼
Astris / Ryujinx 系模拟器  →  游戏体感
```

- 每只 Joy-Con 是独立 HID 设备（VID `0x057E`，PID `0x2006` 左 / `0x2007` 右）
- 初始化序列参考 SDL `SDL_hidapi_switch.c`：`0x48` 启用震动 → `0x40` 启用 IMU → `0x10` SPI 读校准 → `0x03` 切 0x30 报文模式
- SPI 读回复含 5 字节请求回显头，剥离后再解析校准；用户校准（`0x8026`，magic `0xA1B2`）优先于工厂校准（`0x6020`）
- DSU 报文：加速度单位 g，陀螺仪单位 °/s，时间戳微秒

## 排障

| 现象 | 原因 / 解决 |
|------|------------|
| 菜单栏看不到「已连接」 | 手柄休眠了——按任意键唤醒；或重新走一遍蓝牙配对 |
| 连上了但游戏无体感 | 检查 Astris 是否开启 CemuHook DSU 且端口 26760、槽位 0/1 是否分配 |
| 静止放着也触发挥拳 | 该手柄初始化失败（校准未读到）：重启 JoyConBridge，看日志是否 `init complete` |
| 挥拳方向对应错乱 | 对调 Astris 里的 dsuSlot / dsuAltSlot |
| macOS 提示应用已损坏 | `xattr -dr com.apple.quarantine` 后重开 |

## 目录结构

```
JoyConBridge/
├── Package.swift              SwiftPM 清单（macOS 13+）
├── Sources/JoyConBridge/
│   ├── JoyConBridgeApp.swift  菜单栏 UI
│   ├── BridgeModel.swift      HID ↔ DSU 桥接、按键映射
│   ├── JoyConHIDService.swift IOKit HID 直连、init 序列、报文解析、IMU 校准
│   ├── DsuServer.swift        Cemuhook DSU UDP 服务端
│   └── Crc32.swift            DSU 包 CRC32
├── Resources/                 应用图标
├── scripts/assemble-app.sh    构建 + 打包 .app / DMG
└── tools/probe_dsu.py         DSU 协议自检脚本
```

## License

MIT
