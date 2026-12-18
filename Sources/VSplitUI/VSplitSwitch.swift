import SwiftUI

/// System toggle switch styled consistently with macOS Control Center.
public struct VSplitSwitch: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch)
    }
}
