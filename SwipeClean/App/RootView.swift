import SwiftUI

/// Routes cleanly between onboarding/permission states and the main 4-tab interface.
struct RootView: View {
    @Environment(PhotoLibraryManager.self) private var photoLibraryManager
    @Environment(\.scenePhase) private var scenePhase

    @Binding var pendingOnThisDayDeepLink: Bool

    var body: some View {
        Group {
            if photoLibraryManager.isAuthorized {
                MainTabView(pendingOnThisDayDeepLink: $pendingOnThisDayDeepLink)
                    .transition(.opacity)
            } else {
                PermissionView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: photoLibraryManager.isAuthorized)
        .onAppear {
            photoLibraryManager.refreshAuthorizationStatus()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                photoLibraryManager.refreshAuthorizationStatus()
            }
        }
    }
}
