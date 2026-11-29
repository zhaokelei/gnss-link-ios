import SwiftUI

/// 激活门禁页：未激活、校验中、激活码失效三种状态共用一套版式。
struct LicenseGateView: View {

    @ObservedObject var license: LicenseManager
    @State private var input = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            BackgroundGlow()

            VStack(spacing: 0) {
                Spacer(minLength: 28)
                header
                card
                Spacer(minLength: 20)
                DouyinGroupButton()
                    .padding(.horizontal, 44)
                Spacer(minLength: 14)
                AuthorFooter()
                    .padding(.bottom, 14)
            }
            .padding(.horizontal, 22)
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image("Logo")
                .resizable()
                .interpolation(.high)
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                )

            Text("GNSS Link")
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .padding(.bottom, 24)
    }

    private var card: some View {
        GlassCard {
            VStack(spacing: 16) {
                switch license.phase {
                case .checking:
                    checking
                case .asking(let message):
                    form(message: message)
                case .revoked:
                    revoked
                case .ready:
                    EmptyView()
                }
            }
            .padding(20)
        }
    }

    // MARK: - 校验中

    private var checking: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(Theme.accent)
            Text("正在校验激活码…")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    // MARK: - 输入

    private func form(message: String?) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 5) {
                Text("输入激活码")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                Text("激活后长期有效，换设备需重新激活")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.42))
                    .multilineTextAlignment(.center)
            }

            TextField("激活码", text: $input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($focused)
                .onSubmit(submit)
                .font(.system(size: 16, design: .monospaced))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.vertical, 13)
                .background(Color.white.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                )

            if let message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.bad)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            PrimaryActionButton(
                title: "激活",
                systemImage: "checkmark.seal.fill",
                tint: Theme.accent,
                action: submit
            )
        }
    }

    // MARK: - 失效

    private var revoked: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundStyle(Theme.warn)

            Text("激活码已失效")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)

            Text("作者已更新激活码，当前版本无法继续使用。\n请联系作者获取新激活码，或加入抖音群获取。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                license.reenter()
            } label: {
                Text("重新输入激活码")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(.vertical, 6)
    }

    private func submit() {
        focused = false
        let value = input
        Task { await license.activate(value) }
    }
}
