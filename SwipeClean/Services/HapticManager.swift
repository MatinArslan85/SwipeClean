import Observation
import UIKit

/// Abstraction for tactile feedback so ViewModels remain easily testable.
@MainActor
protocol HapticFeedbackProviding: AnyObject {
    func prepareForSwipe()
    func thresholdCrossed(for decision: SwipeDecision)
    func swipeCommitted(decision: SwipeDecision)
    func undo()
    func restoreItem()
    func batchDeleteSuccess()
    func error()
    func selectionChanged()
}

/// Manages pre-warmed UIKit haptic generators for crisp, low-latency feedback.
@Observable
@MainActor
final class HapticManager: HapticFeedbackProviding {
    @ObservationIgnored private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    @ObservationIgnored private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    @ObservationIgnored private let notification = UINotificationFeedbackGenerator()
    @ObservationIgnored private let selection = UISelectionFeedbackGenerator()

    init() {
        prepareForSwipe()
    }

    func prepareForSwipe() {
        lightImpact.prepare()
        mediumImpact.prepare()
        softImpact.prepare()
        selection.prepare()
    }

    func thresholdCrossed(for decision: SwipeDecision) {
        switch decision {
        case .delete:
            mediumImpact.impactOccurred(intensity: 0.7)
            mediumImpact.prepare()
        case .keep:
            lightImpact.impactOccurred(intensity: 0.65)
            lightImpact.prepare()
        case .bookmark:
            softImpact.impactOccurred(intensity: 0.75)
            softImpact.prepare()
        }
    }

    func swipeCommitted(decision: SwipeDecision) {
        switch decision {
        case .delete:
            mediumImpact.impactOccurred(intensity: 1.0)
            mediumImpact.prepare()
        case .keep:
            lightImpact.impactOccurred(intensity: 0.9)
            lightImpact.prepare()
        case .bookmark:
            softImpact.impactOccurred(intensity: 0.9)
            softImpact.prepare()
        }
    }

    func undo() {
        softImpact.impactOccurred(intensity: 0.85)
        softImpact.prepare()
    }

    func restoreItem() {
        lightImpact.impactOccurred(intensity: 0.6)
        lightImpact.prepare()
    }

    func batchDeleteSuccess() {
        notification.notificationOccurred(.success)
        notification.prepare()
    }

    func error() {
        notification.notificationOccurred(.error)
        notification.prepare()
    }

    func selectionChanged() {
        selection.selectionChanged()
        selection.prepare()
    }
}
