import SwiftUI

@main
struct GNSSLinkApp: App {

    @StateObject private var model = AppModel()
    @StateObject private var license = LicenseManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                switch license.phase {
                case .ready:
                    RootView(model: model)
                case .checking, .asking, .revoked:
                    LicenseGateView(license: license)
                }
            }
            .task {
                await license.bootstrap()
            }
            .onChange(of: license.phase) { _, phase in
                if phase == .ready, let notice = license.notice {
                    model.note(notice)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // 只做记录：切到后台不影响采集，iOS 会用蓝色胶囊提示正在使用定位
                switch phase {
                case .background: model.note("已进入后台，继续采集")
                case .active: model.note("回到前台")
                default: break
                }
            }
        }
    }
}
