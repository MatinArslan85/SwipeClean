import SwiftUI
import WidgetKit

/// Minimal stats mirror matching `SharedWidgetStatsBridge` inside the main app.
private struct WidgetMirrorStats: Codable {
    var onThisDayCount: Int
    var currentStreakDays: Int
    var totalBytesFreed: Int64
    var updatedAt: Date

    static let appGroupID = "group.com.matinarslan.swipeclean"
    static let storageKey = "com.swipeclean.widget.summary.v1"
    static let deepLinkURL = URL(string: "swipeclean://on-this-day")!

    static func load() -> WidgetMirrorStats {
        let defaults: UserDefaults
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let shared = UserDefaults(suiteName: appGroupID) {
            defaults = shared
        } else {
            defaults = .standard
        }

        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(WidgetMirrorStats.self, from: data) {
            return decoded
        }
        return WidgetMirrorStats(
            onThisDayCount: 0,
            currentStreakDays: 0,
            totalBytesFreed: 0,
            updatedAt: Date()
        )
    }
}

struct OnThisDayEntry: TimelineEntry {
    let date: Date
    let onThisDayCount: Int
    let streakDays: Int
    let formattedDateLabel: String
}

struct OnThisDayProvider: TimelineProvider {
    func placeholder(in context: Context) -> OnThisDayEntry {
        makeEntry(date: Date(), count: 14, streak: 5)
    }

    func getSnapshot(in context: Context, completion: @escaping (OnThisDayEntry) -> Void) {
        let stats = WidgetMirrorStats.load()
        completion(makeEntry(date: Date(), count: stats.onThisDayCount, streak: stats.currentStreakDays))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OnThisDayEntry>) -> Void) {
        let now = Date()
        let stats = WidgetMirrorStats.load()
        let entry = makeEntry(date: now, count: stats.onThisDayCount, streak: stats.currentStreakDays)

        let calendar = Calendar.current
        let nextMidnight = calendar.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 5),
            matchingPolicy: .nextTime
        ) ?? calendar.date(byAdding: .hour, value: 4, to: now) ?? now.addingTimeInterval(14_400)

        completion(Timeline(entries: [entry], policy: .after(nextMidnight)))
    }

    private func makeEntry(date: Date, count: Int, streak: Int) -> OnThisDayEntry {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return OnThisDayEntry(
            date: date,
            onThisDayCount: count,
            streakDays: streak,
            formattedDateLabel: formatter.string(from: date)
        )
    }
}

struct OnThisDayWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: OnThisDayEntry

    private let royalBlue = Color(red: 0.039, green: 0.518, blue: 1.0)

    var body: some View {
        Group {
            switch family {
            case .systemMedium:
                mediumLayout
            default:
                smallLayout
            }
        }
        .widgetURL(WidgetMirrorStats.deepLinkURL)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.09, blue: 0.12),
                    Color(red: 0.05, green: 0.06, blue: 0.09)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var smallLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(entry.formattedDateLabel, systemImage: "clock.arrow.circlepath")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(royalBlue)
                Spacer()
            }

            Spacer(minLength: 2)

            Text(entry.onThisDayCount > 0 ? "\(entry.onThisDayCount)" : "Clean")
                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Text(entry.onThisDayCount == 1 ? "photo from this day" : (entry.onThisDayCount > 0 ? "photos from this day" : "Swipe today's roll"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(2)

            if entry.streakDays > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "flame.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("\(entry.streakDays)d streak")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var mediumLayout: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(royalBlue)
                    Text("ON THIS DAY · \(entry.formattedDateLabel.uppercased())")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(royalBlue)
                        .tracking(0.4)
                }

                Spacer(minLength: 2)

                Text(entry.onThisDayCount > 0
                     ? "\(entry.onThisDayCount) \(entry.onThisDayCount == 1 ? "memory" : "memories") ready"
                     : "Review past memories")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                Text("Tap to open your focused On This Day swipe session.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(2)
            }

            Spacer(minLength: 0)

            VStack(spacing: 8) {
                VStack(spacing: 2) {
                    Image(systemName: "flame.fill")
                        .font(.title3)
                        .foregroundStyle(entry.streakDays > 0 ? .orange : .white.opacity(0.35))

                    Text("\(entry.streakDays)d")
                        .font(.headline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)

                    Text("Streak")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(width: 74, height: 74)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text("Swipe →")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(royalBlue, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct SwipeCleanOnThisDayWidget: Widget {
    let kind: String = "SwipeCleanOnThisDayWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: OnThisDayProvider()) { entry in
            OnThisDayWidgetView(entry: entry)
        }
        .configurationDisplayName("On This Day")
        .description("Daily habit card showing photos taken on today's date in past years and your cleanup streak.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct SwipeCleanWidgetBundle: WidgetBundle {
    var body: some Widget {
        SwipeCleanOnThisDayWidget()
    }
}
