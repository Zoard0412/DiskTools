import SwiftUI

/// A beállítások ablaka (⌘,).
struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Picker(selection: $model.language) {
                    Text(L("A rendszer nyelve")).tag("")
                    Divider()
                    ForEach(Language.all, id: \.code) { Text(verbatim: $0.name).tag($0.code) }
                } label: {
                    Text(L("Nyelv"))
                    Text(L("A program azonnal vált. A menüsor és a rendszer ablakai a következő indításkor követik."))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
