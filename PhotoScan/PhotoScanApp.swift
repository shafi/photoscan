import SwiftUI

@main
struct PhotoScanApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var pipeline = ScanPipeline()
    @StateObject private var usage = UsageStore.shared
    @StateObject private var people = PeopleStore.shared
    @StateObject private var history = ScanHistory.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(pipeline)
                .environmentObject(usage)
                .environmentObject(people)
                .environmentObject(history)
        }
        .onChange(of: scenePhase) { _, phase in
            // Keep the unfinished scan if iOS closes the app while it's in the background.
            if phase == .background { pipeline.flushDraft() }
        }
    }
}
