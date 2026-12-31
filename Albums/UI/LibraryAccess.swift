import SwiftUI

/// The permission scope is an iOS setting, never a second library or import mode.
struct LibraryAccessButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            Label(L("Limited access", "Частичный доступ"), systemImage: "lock.circle")
        }
        .accessibilityHint(L("Change Photos access in Settings", "Изменить доступ к «Фото» в настройках"))
        .accessibilityIdentifier("library.access")
    }
}
