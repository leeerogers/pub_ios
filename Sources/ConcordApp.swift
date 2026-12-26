import SwiftUI

@main
struct ConcordApp: App {
    @StateObject private var store = ConcordStore()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
        }
    }
}
