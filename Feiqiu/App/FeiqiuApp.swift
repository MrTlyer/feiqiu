import SwiftUI

@main
struct FeiqiuApp: App {
    @StateObject private var store = ContactStore()

    var body: some Scene {
        WindowGroup {
            ContactsView()
                .environmentObject(store)
                .onAppear { store.start() }
        }
    }
}
