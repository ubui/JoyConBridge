# JoyConBridge

给 macOS 上玩《有氧拳击》写的辅助小工具。菜单栏常驻，读两只 Joy-Con 的体感，转发给 Astris（Ryujinx 系 Switch 模拟器）。

## 为什么会有这个东西

这游戏得靠左右手柄各自的加速度计来识别挥拳动作。问题是 macOS 上 Joy-Con 走系统蓝牙连上以后只是个普通手柄——GCController 压根不吐 Joy-Con 的 IMU 数据（只给 DS4/DualSense 开放）。结果就是游戏能进，出拳没反应。

翻了下 Astris 的配置，发现它内置了 Cemuhook DSU 体感输入，支持左右手两个独立槽位。行，那就绕开系统框架，用 IOKit 直接跟两个 Joy-Con 聊 HID 协议把 IMU 读出来，再用 DSU 协议喂给它。链路很短：

    Joy-Con (蓝牙 HID) → JoyConBridge → DSU (UDP 26760) → Astris → 游戏

## 用法

**1. 装**

下载 `dist/JoyConBridge-1.0-macOS.dmg`，打开拖进「应用程序」。没签名，首次打开右键 → 打开，或者：

    xattr -dr com.apple.quarantine /Applications/JoyConBridge.app

**2. 连手柄**

系统设置 → 蓝牙，长按 Joy-Con 侧面小圆钮进配对模式，左、右各配一个。

先说一个容易踩的坑：手柄久放会自动休眠，休眠了就连不上，按一下任意键唤醒就好。这不是软件坏了，之前调试时我在这上面绕了很久的弯路。

**3. 开软件**

JoyConBridge 打开后菜单栏会有个图标。点开看看：

- DSU 显示「:26760 运行中」
- 左右 Joy-Con 各自显示已连接、约 60 Hz

哪个手柄没连上，点「停止服务」再「启动服务」，或者关一下蓝牙再开。一般手柄唤醒后按个键就都好了。

**4. 配 Astris**

设置 → 控制器：

- 打开「Route motion through DSU (CemuHook)」
- 服务器 `127.0.0.1`，端口 `26760`
- 玩家 1 → 槽位 0（左手柄），玩家 2 → 槽位 1（右手柄）

按键部分走 Gamepad 就行（macOS 原生认 Joy-Con）。如果想按键也从 DSU 过，把 `dsuMirrorInput` 打开。

也可以直接改 `~/Library/Preferences/Astris.plist` 里 `ryujinxOptionsKey` 那段 JSON：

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

**5. 进游戏**

手柄放桌上应该没动静；挥右手出右拳，挥左手出左拳。如果挥右手动的是左手，在 Astris 里把两个槽位对调一下就完了。

## 自己编译

需要 Xcode Command Line Tools（Swift 5.9+），macOS 13 以上。

    git clone git@github.com:ubui/JoyConBridge.git
    cd JoyConBridge
    zsh scripts/assemble-app.sh

产物在 `dist/`，app 和 DMG 都会打好。只想编译不打包的话 `swift build -c release --disable-sandbox` 就行。

## 出问题了

| 现象 | 怎么办 |
|------|--------|
| 菜单栏显示未连接 | 手柄睡了，按个键唤醒 |
| 连上了但游戏没体感 | 检查 Astris 的 DSU 开关、端口 26760、槽位 0/1 |
| 放着不动也挥拳 | 这只手柄初始化失败了（校准没读到），重启 JoyConBridge，日志里应该有 "init complete" |
| 挥拳方向对不上 | 对调 Astris 里的 dsuSlot / dsuAltSlot |
| 提示应用已损坏 | `xattr -dr com.apple.quarantine` |

## 一点技术细节

对每只 Joy-Con（VID 0x057E，PID 0x2006 左 / 0x2007 右）跑一遍初始化：开震动 → 开 IMU → SPI 读校准数据 → 切 0x30 全速报文模式。序列参考了 SDL 的 hidapi switch 实现。

IMU 换算用的公式来自 dekuNukem 的逆向笔记，工厂校准存在 SPI 0x6020，用户校准在 0x8026（有的话优先用）。调试过程中踩过的坑不少：IOKit 的 SetReport 要把 report ID 放 buffer 第一个字节、SPI 回复前面有 5 字节请求回显、缓冲区偏移差一格……都填平了，现在静止时加速度稳定在 1g 左右。

DSU 就是标准 Cemuhook 协议（版本 1001），加速度单位 g、陀螺仪 °/s、时间戳微秒。`tools/probe_dsu.py` 是联调时写的自检脚本，`--selftest` 可以不插手柄跑。

代码没什么花头，想改直接看 `Sources/JoyConBridge/`，总共就五个文件。

## License

MIT
