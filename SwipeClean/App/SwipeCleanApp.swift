import SwiftUI

@main
struct SwipeCleanApp: App {
    @State private var photoLibraryManager = PhotoLibraryManager()
    @State private var statsStore = StatsStore()
    @State private var hapticManager = HapticManager()
    @State private var appearanceManager = AppearanceManager()
    @State private var trashQueueStore = TrashQueueStore()
    @State private var smartListsStore = SmartListsStore()
    @State private var galleryScanner = GalleryScannerService()
    @State private var livePhotoConverter = LivePhotoConverterService()
    @State private var videoCompressionService = VideoCompressionService()
    @State private var subscriptionManager = SubscriptionManager()
    @State private var pendingOnThisDayDeepLink = false

    init() {
        VideoCompressionService.registerBackgroundContinuationHandlerIfAvailable()
    }

    var body: some Scene {
        WindowGroup {
            RootView(pendingOnThisDayDeepLink: $pendingOnThisDayDeepLink)
                .environment(photoLibraryManager)
                .environment(statsStore)
                .environment(hapticManager)
                .environment(appearanceManager)
                .environment(trashQueueStore)
                .environment(smartListsStore)
                .environment(galleryScanner)
                .environment(livePhotoConverter)
                .environment(videoCompressionService)
                .environment(subscriptionManager)
                .tint(Theme.accent)
                .preferredColorScheme(appearanceManager.appearance.colorScheme)
                .onAppear {
                    photoLibraryManager.onRemovedAssetsObserved = { [smartListsStore] removedIDs in
                        smartListsStore.removeDeletedAssets(ids: Set(removedIDs))
                    }
                }
                .onOpenURL { url in
                    if SharedWidgetStatsBridge.isOnThisDayDeepLink(url) {
                        pendingOnThisDayDeepLink = true
                    }
                }
        }
    }
}
