import SwiftUI

/// Primary 4-tab navigation structure following native Apple Photos HIG patterns.
enum AppTab: Hashable {
    case clean
    case lists
    case swipe
    case trash
}

struct MainTabView: View {
    @Environment(TrashQueueStore.self) private var trashQueueStore

    @Binding var pendingOnThisDayDeepLink: Bool
    @State private var selectedTab: AppTab = .clean

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeHubView(
                selectedTab: $selectedTab,
                pendingOnThisDayDeepLink: $pendingOnThisDayDeepLink
            )
            .tabItem {
                Label("Clean", systemImage: "sparkles.rectangle.stack")
            }
            .tag(AppTab.clean)

            SmartListsView(selectedTab: $selectedTab)
                .tabItem {
                    Label("Lists", systemImage: "rectangle.stack.person.crop")
                }
                .tag(AppTab.lists)

            SwipeDeckView(
                category: .screenshots,
                isEmbeddedTab: true,
                selectedTab: $selectedTab
            )
            .tabItem {
                Label("Swipe", systemImage: "hand.draw")
            }
            .tag(AppTab.swipe)

            TrashReviewView(selectedTab: $selectedTab)
                .tabItem {
                    Label("Trash", systemImage: "trash")
                }
                .badge(trashQueueStore.count)
                .tag(AppTab.trash)
        }
        .tint(Theme.accent)
        .onChange(of: pendingOnThisDayDeepLink) { _, shouldOpen in
            if shouldOpen {
                selectedTab = .clean
            }
        }
    }
}
