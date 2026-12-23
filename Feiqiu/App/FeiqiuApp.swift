import SwiftUI

@main
struct FeiqiuApp: App {
    @StateObject private var store = ContactStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContactsView()
                .environmentObject(store)
                .onAppear { store.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { store.restartListening() }
                    if phase == .background { store.markBackgrounded() }
                }
        }
    }
}
