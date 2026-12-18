import SwiftUI

private struct StillRenderKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    /// Set by the offline screenshot harness so offscreen switches draw with active accent color.
    var vsplitStillRender: Bool {
        get { self[StillRenderKey.self] }
        set { self[StillRenderKey.self] = newValue }
    }
}

/// System toggle switch styled consistently with macOS Control Center; draws an active-accent copy during offline renders.
public struct VSplitSwitch: ToggleStyle {
    @Environment(\.vsplitStillRender) private var still
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled

    public init() {}

    public func makeBody(configuration c: Configuration) -> some View {
        if still {
            let h: CGFloat = size == .mini ? 16 : size == .small ? 18 : 22
            HStack(spacing: size == .mini ? 0 : 12) {
                if size != .mini {
                    VStack(alignment: .leading, spacing: 2) {
                        c.label
                    }
                    if size != .small {
                        Spacer(minLength: 8)
                    }
                }
                Capsule()
                    .fill(c.isOn ? Color.accentColor : Color.primary.opacity(0.12))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(c.isOn ? 0 : 0.08)))
                    .frame(width: h * 1.75, height: h)
                    .overlay(alignment: c.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(.white)
                            .shadow(color: .black.opacity(0.25), radius: 0.5, y: 0.5)
                            .padding(1.5)
                    }
                    .opacity(enabled ? 1 : 0.5)
            }
        } else {
            Toggle(c).toggleStyle(.switch)
        }
    }
}
