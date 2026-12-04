import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        BridgeModel.shared.startAll()
        if ProcessInfo.processInfo.arguments.contains("--selftest") {
            BridgeModel.shared.runSelfTest()
        }
    }
}

@main
struct JoyConBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = BridgeModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.serverRunning ? "gamecontroller.fill" : "gamecontroller")
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuContent: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("JoyConBridge").font(.headline)
                Spacer()
                Text(model.serverRunning ? "DSU :26760 运行中" : "DSU 已停止")
                    .font(.caption)
                    .foregroundStyle(model.serverRunning ? .green : .secondary)
            }
            Divider()
            statusRow(title: "左 Joy-Con", connected: model.leftConnected, hz: model.leftHz, slot: 0)
            statusRow(title: "右 Joy-Con", connected: model.rightConnected, hz: model.rightHz, slot: 1)
            Divider()
            HStack {
                Label("原版 Astris 客户端", systemImage: "link")
                Spacer()
                Text("\(model.clientCount) 个订阅")
                    .foregroundStyle(model.clientCount > 0 ? .green : .secondary)
            }
            .font(.callout)
            Divider()
            Toggle(isOn: Binding(
                get: { model.watchdogEnabled },
                set: { model.setWatchdog($0) }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("假连接看门狗")
                    Text("蓝牙在线但 HID 睡死时自动踢下线重连")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(
                get: { model.loginItemEnabled },
                set: { model.setLoginItem($0) }
            )) {
                Text("登录时自动启动")
            }
            Divider()
            Text("原版设置：控制器 → 开启「Route motion through DSU (CemuHook)」→ 服务器 127.0.0.1 端口 26760 → 玩家1 选槽位 0、玩家2 选槽位 1")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(model.serverRunning ? "停止服务" : "启动服务") {
                    model.serverRunning ? model.stopServer() : model.startServer()
                }
                Spacer()
                Button("退出") { model.quit() }
            }
            if !model.logLines.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.logLines.suffix(8).reversed(), id: \.self) { line in
                            Text(line).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxHeight: 90)
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func statusRow(title: String, connected: Bool, hz: Double, slot: Int) -> some View {
        HStack {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
            Text(title).font(.callout)
            Spacer()
            if connected {
                Text("slot \(slot) · \(Int(hz)) Hz")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("未连接").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
