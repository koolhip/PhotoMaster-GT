import PhotoMasterLocalization
import SwiftUI

@main
@MainActor
enum PhotoMasterLaunch {
    static func main() {
        AppL10n.configureApplicationLanguage()
        PhotoMasterApp.main()
    }
}

struct PhotoMasterApp: App {
    @StateObject private var model: PhotoMasterModel
    @StateObject private var account = AccountModel()

    init() {
        #if DEBUG
        if let path=Bundle.main.infoDictionary?["PhotoMasterDevelopmentSupportDirectory"] as? String {
            var domain=UserDefaults.standard.volatileDomain(forName:UserDefaults.argumentDomain)
            for (field,slot) in [("PhotoMasterDevelopmentOrigin",0),("PhotoMasterDevelopmentTarget",1)] {
                if let value=Bundle.main.infoDictionary?[field] as? String,
                   let data=try? URL(fileURLWithPath:value,isDirectory:true).bookmarkData() {
                    domain["PhotoMaster.comparison.\(slot).bookmark"]=data
                }
            }
            UserDefaults.standard.setVolatileDomain(domain,forName:UserDefaults.argumentDomain)
            _model=StateObject(wrappedValue:PhotoMasterModel(supportDirectoryProvider:{URL(fileURLWithPath:path,isDirectory:true)}))
            return
        }
        #endif
        _model=StateObject(wrappedValue:PhotoMasterModel())
    }

    var body: some Scene {
        WindowGroup("PhotoMaster GT", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 580)
        }
        .defaultSize(width: 1040, height: 720)
        .environment(\.locale, AppL10n.locale)
        Settings {
            AccountView(account: account)
                .environment(\.locale, AppL10n.locale)
        }
        MenuBarExtra("PhotoMaster GT", systemImage: "photo.stack") {
            MenuBarStatusView(model: model)
        }
        .menuBarExtraStyle(.window)
        .environment(\.locale, AppL10n.locale)
    }
}

private struct MenuBarStatusView: View {
    @ObservedObject var model: PhotoMasterModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(model.working ? AppL10n.text("p038502b654e1", source: "작업 중") : AppL10n.text("p9ce364fc9c6f", source: "준비"), systemImage: model.working ? "arrow.triangle.2.circlepath" : "checkmark.circle")
                .font(.headline)
            Text(AppL10n.storedMessage(model.organizationMessage))
                .font(.callout)
                .lineLimit(3)
            if let progress=model.organizationScanProgress {
                Text(progress.update.title).font(.caption)
            }
            HStack {
                Button(AppL10n.text("p23ff548583ce", source: "앱 열기")) { openWindow(id: "main") }
                if model.working {
                    Button(AppL10n.text("pf14d9681be15", source: "중단")) { model.cancel() }
                }
            }
            SettingsLink {
                Label(AppL10n.message("account.title"), systemImage: "person.crop.circle")
            }
            .buttonStyle(.link)
        }
        .padding(14)
        .frame(minWidth: 270)
    }
}
