import SwiftUI
import UIKit

/// 外部链接集中管理
enum AppLinks {
    static let author = URL(string: "https://www.iqiq.cn")!
    static let douyinGroup = URL(string: "https://v.douyin.com/group/252020687002")!
}

/// 视觉基调：深色底 + 单一强调色，与 Android 端的 Lens 风格保持一致。
enum Theme {
    static let accent = Color(red: 0.38, green: 0.64, blue: 1.00)
    static let ok = Color(red: 0.32, green: 0.86, blue: 0.62)
    static let warn = Color(red: 1.00, green: 0.74, blue: 0.34)
    static let bad = Color(red: 1.00, green: 0.44, blue: 0.44)

    static let bgTop = Color(red: 0.05, green: 0.06, blue: 0.10)
    static let bgBottom = Color(red: 0.02, green: 0.03, blue: 0.05)
}

/// 背景光斑。
///
/// 液态玻璃靠折射背后内容才显得「有厚度」，纯色底上几乎看不出效果，
/// 所以这里保留两团高斯模糊色斑作为被折射的素材。
struct BackgroundGlow: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.bgTop, Theme.bgBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)

            Circle()
                .fill(Theme.accent.opacity(0.34))
                .frame(width: 360, height: 360)
                .blur(radius: 130)
                .offset(x: -120, y: -250)

            Circle()
                .fill(Color(red: 0.25, green: 0.85, blue: 0.78).opacity(0.20))
                .frame(width: 300, height: 300)
                .blur(radius: 130)
                .offset(x: 150, y: 260)
        }
        .ignoresSafeArea()
    }
}

/// 液态玻璃卡片。
///
/// iOS 26 起用原生 `.glassEffect()`；更低版本退回 `.ultraThinMaterial`，
/// 并尊重「减弱透明度」辅助功能开关。
struct GlassCard<Content: View>: View {

    var cornerRadius: CGFloat
    var tint: Color?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let content: Content

    init(cornerRadius: CGFloat = 26, tint: Color? = nil, @ViewBuilder content: () -> Content) {
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.content = content()
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content
                .glassEffect(glassStyle, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }

    @available(iOS 26.0, *)
    private var glassStyle: Glass {
        if let tint {
            return .regular.tint(tint)
        }
        return .regular
    }
}

/// 状态胶囊：比卡片更薄的一层玻璃。
struct GlassPill<Content: View>: View {

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content
                .glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}

/// 主操作按钮：iOS 26+ 用原生玻璃 + 触摸反馈，低版本用系统强调色胶囊。
struct PrimaryActionButton: View {

    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(tint.opacity(0.88)).interactive(), in: Capsule())
        } else {
            Button(action: action) { label }
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .clipShape(Capsule())
        }
    }

    private var label: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
            Text(title)
                .font(.system(size: 17, weight: .semibold))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .contentShape(Capsule())
    }
}

/// 数值输入框
struct IntField: View {

    let placeholder: String
    @Binding var value: Int

    var body: some View {
        // 端口不能带千分位分隔符，否则会显示成 7,007
        TextField(placeholder, value: $value, format: .number.grouping(.never))
            .keyboardType(.numberPad)
            .multilineTextAlignment(.trailing)
            .font(.system(size: 16, design: .rounded))
            .monospacedDigit()
    }
}

/// 作者署名：可点击跳转主页
struct AuthorFooter: View {

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 5) {
            Text("作者")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.32))

            Button {
                openURL(AppLinks.author)
            } label: {
                Text("xiaolei")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.accent.opacity(0.92))
            }
            .buttonStyle(.plain)

            Text("·")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.22))

            Button {
                openURL(AppLinks.author)
            } label: {
                Text("iqiq.cn")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.42))
            }
            .buttonStyle(.plain)
        }
    }
}

/// 抖音群入口：激活码失效时引导用户去群里取最新的
struct DouyinGroupButton: View {

    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            openURL(AppLinks.douyinGroup)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text("加入抖音群获取最新激活码")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .glassEffectContainerCompat(cornerRadius: 18)
    }
}

extension View {
    /// 一块圆角玻璃底，低版本退回毛玻璃
    @ViewBuilder
    func glassEffectContainerCompat(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(Theme.accent.opacity(0.35)).interactive(), in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}
