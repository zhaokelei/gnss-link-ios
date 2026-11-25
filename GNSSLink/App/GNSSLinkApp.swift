import SwiftUI

@main
struct GNSSLinkApp: App {

    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .onChange(of: scenePhase) { _, phase in
                    // 只做记录：混进后台不影响采集，iOS 会用蓝色胶囊提示正在使用定位
                    switch phase {
                    case .background: model.note("已进入后台，继续采集")
                    case .active: model.note("回到前台")
                    default: break
                    }
                }
        }
    }
}
