import SwiftUI

@main struct VaultApp: App {
    @State private var model = AppModel()
    var body: some Scene {
        WindowGroup {
            VaultGate(model: model).tint(Palette.accent)
        }
    }
}

private struct VaultGate: View {
    let model: AppModel
    @Environment(\.scenePhase) private var phase
    @AppStorage("requireOwnerUnlock") private var enabled = false
    @State private var gate = UnlockState()
    @State private var waiting = false
    @State private var denied = false

    var body: some View {
        Group {
            if (enabled || model.launchScreen == "lock") && !gate.open {
                VStack(spacing: 20) {
                    ZStack {
                        Circle().fill(Palette.accent.opacity(0.10)).frame(width: 112, height: 112)
                        Image(systemName: "lock.shield.fill").font(.system(size: 52)).foregroundStyle(Palette.accent)
                    }
                    Text("钥匙库已锁定").font(.title.bold())
                    Text(denied ? "未能验证身份，请再试一次。" : "验证身份后查看钥匙和额度。")
                        .foregroundStyle(.secondary)
                    Button(action: unlock) {
                        Label(waiting ? "验证中…" : "解锁钥匙库", systemImage: "faceid")
                            .font(.headline).padding(.horizontal, 18)
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(waiting)
                    if model.isDemo { Text("示例数据 · 模拟解锁").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas.ignoresSafeArea())
            } else {
                RootView(model: model)
                    .task { model.start(); await model.checkUpdate(manual: false) }
            }
        }
        .privacyCover(when: phase != .active)
        .onChange(of: enabled) { _, _ in
            gate.lock()
            denied = false
            waiting = false
        }
        .onChange(of: phase) { _, next in
            if next == .background {
                gate.lock()
                waiting = false
                denied = false
                model.background()
            }
            if next == .active && (!enabled || gate.open) { model.foreground() }
        }
    }

    private func unlock() {
        guard !waiting else { return }
        waiting = true
        let attempt = gate.epoch
        Task {
            let success = (try? await DeviceSecurity.authenticate()) != nil
            guard gate.epoch == attempt else { return }
            waiting = false
            denied = !success
            if success && phase != .background {
                gate.accept(attempt)
                model.foreground()
            }
        }
    }
}

extension View {
    /// Hides the vault in the app switcher and while the app is not frontmost.
    func privacyCover(when hidden: Bool) -> some View {
        self.accessibilityHidden(hidden)
            .allowsHitTesting(!hidden)
            .overlay {
                if hidden {
                    ZStack {
                        Palette.canvas.ignoresSafeArea()
                        VStack(spacing: 12) {
                            Image(systemName: "key.viewfinder").font(.system(size: 44, weight: .light))
                            Text("钥匙库已隐藏").font(.headline)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityHidden(true)
                }
            }
    }
}

struct RootView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var phase
    @AppStorage("showDetails") private var showDetails = false

    var body: some View {
        tabs
        // Read only the backend's snapshot. Never check providers on a timer.
        .task(id: phase == .active && (model.tab == .home || model.tab == .library) && model.canAct && !model.isDemo) {
            while !Task.isCancelled && phase == .active && (model.tab == .home || model.tab == .library)
                    && model.canAct && !model.isDemo {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                if !Task.isCancelled && model.homePath.isEmpty && model.libraryPath.isEmpty { await model.reload(quiet: true) }
            }
        }
        .overlay(alignment: .top) {
            if let toast = model.toast {
                ToastView(toast: toast)
                    .padding(.top, 6)
                    .allowsHitTesting(false)  // it sits over the top buttons; taps must go through it
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .id(toast.id)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: model.toast)
        // A message about the last page does not follow to the next one.
        .onChange(of: model.tab) { _, _ in model.clearToast(olderThan: 0.5) }
        .onChange(of: model.libraryPath) { _, _ in model.clearToast(olderThan: 0.5) }
        .onChange(of: model.homePath) { _, _ in model.clearToast(olderThan: 0.5) }
    }

    private var tabs: some View {
        TabView(selection: $model.tab) {
            // Balances and a quick copy only mean something once there is an AI key.
            if !model.keys.isEmpty || model.tab == .home {
                HomeView(model: model)
                    .tabItem { Label("总览", systemImage: "square.grid.2x2.fill") }
                    .tag(AppTab.home)
            }
            LibraryView(model: model)
                .tabItem { Label("资产库", systemImage: "tray.full.fill") }
                .tag(AppTab.library)
            // Three tabs by default; the full lists and the test bench appear with the detail switch.
            if showDetails && !model.phoneOnly {
                KeysView(model: model)
                    .tabItem { Label("钥匙", systemImage: "key.fill") }
                    .tag(AppTab.keys)
                TestView(model: model)
                    .tabItem { Label("测速", systemImage: "paperplane.fill") }
                    .tag(AppTab.test)
            }
            if AppTab.remindersEnabled {
                AlertsView(model: model)
                    .tabItem { Label("提醒", systemImage: "bell.fill") }
                    .badge(model.alerts.filter { $0.severity != "info" }.count)
                    .tag(AppTab.alerts)
            }
            SettingsView(model: model)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .badge(model.update == nil ? 0 : 1)
                .tag(AppTab.settings)
        }
    }
}

/// Shown in place of content while the vault is unreachable, so every tab explains what to do next.
struct ConnectionGate<Content: View>: View {
    let model: AppModel
    @ViewBuilder var content: Content

    var body: some View {
        if model.loaded {
            content
        } else {
            ScrollView {
                VStack(spacing: 16) {
                    Spacer(minLength: 60)
                    switch model.connection {
                    case .checking, .demo, .connected, .local:
                        ProgressView().controlSize(.large)
                        Text("正在打开…").font(.headline)
                    case .unpaired:
                        gate("key", "后端还差令牌", "到「设置」里填后端令牌；不想用后端，在那里断开就行。",
                             button: "去设置") { model.tab = .settings }
                    case .expired:
                        gate("lock.trianglebadge.exclamationmark", "授权失效了",
                             model.problem ?? "后端不再认这个令牌。", button: "去设置") { model.tab = .settings }
                    case .offline:
                        gate("wifi.exclamationmark", "连不上后端", model.problem ?? "请确认网络通、后端开着。",
                             button: "再试一次") { Task { await model.reload() } }
                    case .unconfigured:
                        gate("exclamationmark.triangle", "打不开本机存储", "手机里的加密存储打不开，什么都没改。重启手机后再试。",
                             button: nil) {}
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
            }
            .background(Palette.canvas)
            .refreshable { await model.reload() }
        }
    }

    @ViewBuilder
    private func gate(_ symbol: String, _ title: String, _ detail: String, button: String?,
                      action: @escaping () -> Void) -> some View {
        Image(systemName: symbol).font(.system(size: 52, weight: .light)).foregroundStyle(Palette.accent)
        Text(title).font(.title2.weight(.bold))
        Text(detail).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if let button {
            Button(button, action: action)
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 8)
        }
    }
}
