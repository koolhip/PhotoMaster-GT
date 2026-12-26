import SwiftUI

struct ContentView: View {
    @ObservedObject var model: PhotoMasterModel
    var body: some View { PhotoOrganizationView(model: model) }
}
