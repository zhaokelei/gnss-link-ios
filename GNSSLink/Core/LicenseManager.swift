import Combine
import Foundation

/// 激活码校验。
///
/// 规则：
///  - 云端 `ios.txt` 是激活码白名单，一行一个；
///  - 首次启动必须输入激活码，命中白名单才写入本地；
///  - 以后每次启动重新拉取云端，本地码若已不在白名单（作者换码）就锁定，提示重新获取。
///
/// 网络不通时不会把已激活的用户锁死，只降级为「本次跳过在线校验」，避免断网就用不了。
///
/// 注意：所有方法都必须在主线程调用（SwiftUI 的 `.task` / 按钮回调都满足）。
final class LicenseManager: ObservableObject {

    enum Phase: Equatable {
        case checking
        case asking(message: String?)
        case ready
        case revoked
    }

    @Published private(set) var phase: Phase = .checking
    /// 离线时的提示，不影响使用
    @Published private(set) var notice: String?

    private let remoteURL = URL(string: "https://www.0-66.com/ios.txt")!
    private let storageKey = "gnsslink.license.code"
    private let defaults = UserDefaults.standard

    var storedCode: String? {
        defaults.string(forKey: storageKey)
    }

    /// App 启动时调用
    func bootstrap() async {
        #if DEBUG
        // 仅用于 CI 自动截图，正常构建不存在这条路径
        if ProcessInfo.processInfo.environment["GNSSLINK_BYPASS_LICENSE"] == "1" {
            phase = .ready
            return
        }
        #endif

        guard let local = storedCode, !local.isEmpty else {
            phase = .asking(message: nil)
            return
        }

        phase = .checking
        do {
            let codes = try await fetchCodes()
            phase = codes.contains(local.lowercased()) ? .ready : .revoked
        } catch {
            notice = "网络不可用，本次跳过在线校验"
            phase = .ready
        }
    }

    /// 用户提交激活码
    func activate(_ input: String) async {
        let code = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !code.isEmpty else {
            phase = .asking(message: "请输入激活码")
            return
        }

        phase = .checking
        do {
            let codes = try await fetchCodes()
            guard codes.contains(code) else {
                phase = .asking(message: "激活码不正确，请向作者获取最新激活码")
                return
            }
            defaults.set(code, forKey: storageKey)
            notice = nil
            phase = .ready
        } catch {
            phase = .asking(message: "无法连接激活服务器，请检查网络后重试")
        }
    }

    /// 重新输入（失效页用）
    func reenter() {
        phase = .asking(message: nil)
    }

    // MARK: - 网络

    private func fetchCodes() async throws -> Set<String> {
        // 加时间戳绕开 CDN 缓存，否则作者换码后客户端可能还读到旧列表
        var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))
        ]
        guard let url = components?.url else { throw LicenseError.badResponse }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LicenseError.badResponse
        }

        let text = String(decoding: data, as: UTF8.self)
        let codes = text
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.lowercased() }

        guard !codes.isEmpty else { throw LicenseError.emptyList }
        return Set(codes)
    }
}

enum LicenseError: LocalizedError {
    case badResponse
    case emptyList

    var errorDescription: String? {
        switch self {
        case .badResponse: return "激活服务器返回异常"
        case .emptyList: return "激活码列表为空"
        }
    }
}
