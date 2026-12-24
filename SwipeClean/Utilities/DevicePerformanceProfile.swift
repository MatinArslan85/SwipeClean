import CoreGraphics
import Darwin
import Foundation
import os

/// Hardware- and thermal-aware performance tier used to size Vision, PhotoKit, and UI budgets.
enum PerformanceTier: String, Sendable, Equatable {
    case constrained // < 4.5 GB physical RAM (iPhone X/XS/XR/11/SE), <= 4 active cores, Low Power Mode, or .serious/.critical thermal state
    case balanced    // 4.5 GB ..< 5.8 GB RAM (iPhone 12/13/14)
    case high        // >= 5.8 GB RAM (iPhone 14 Pro / 15 / 16 / 17 Pro)
}

/// Centralized adaptive hardware profile protecting older iPhones (e.g., 3 GB iPhone X) from Jetsam
/// kills and frame drops while allowing flagship devices to run at full throughput.
enum DevicePerformanceProfile {
    nonisolated static func resolveTier(
        physicalMemory: UInt64,
        activeCores: Int,
        isLowPowerMode: Bool,
        thermalState: ProcessInfo.ThermalState
    ) -> PerformanceTier {
        if isLowPowerMode
            || thermalState == .serious
            || thermalState == .critical
            || activeCores <= 4
            || physicalMemory < 4_500_000_000 {
            return .constrained
        }
        if physicalMemory < 5_800_000_000 {
            return .balanced
        }
        return .high
    }

    nonisolated static var currentTier: PerformanceTier {
        let info = ProcessInfo.processInfo
        return resolveTier(
            physicalMemory: info.physicalMemory,
            activeCores: info.activeProcessorCount,
            isLowPowerMode: info.isLowPowerModeEnabled,
            thermalState: info.thermalState
        )
    }

    nonisolated static var isConstrained: Bool {
        currentTier == .constrained
    }

    nonisolated static let memoryThrottleThresholdBytes: UInt64 = 250_000_000
    nonisolated static let memoryCriticalPauseThresholdBytes: UInt64 = 120_000_000

    nonisolated static var availableMemoryBytes: UInt64 {
        UInt64(os_proc_available_memory())
    }

    nonisolated static var isMemoryUnderPressure: Bool {
        let available = availableMemoryBytes
        return available > 0 && available < memoryThrottleThresholdBytes
    }

    nonisolated static var isMemoryCriticallyLow: Bool {
        let available = availableMemoryBytes
        return available > 0 && available < memoryCriticalPauseThresholdBytes
    }

    /// Adaptive worker cap: 1–2 workers on <= 4 GB RAM devices, up to 3 on >= 6 GB RAM devices,
    /// immediately throttled to 1 under memory pressure (< 250 MB), memory warning, or `.serious` thermals.
    nonisolated static func adaptiveScannerConcurrency(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        availableMemoryBytes: UInt64 = DevicePerformanceProfile.availableMemoryBytes,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        memoryWarningActive: Bool = false
    ) -> Int {
        if memoryWarningActive
            || isLowPowerMode
            || thermalState == .serious
            || thermalState == .critical
            || (availableMemoryBytes > 0 && availableMemoryBytes < memoryThrottleThresholdBytes) {
            return 1
        }
        if physicalMemory <= 3_500_000_000 {
            return 1
        }
        if physicalMemory <= 4_500_000_000 {
            return 2
        }
        if physicalMemory < 5_800_000_000 {
            return 2
        }
        return 3
    }

    // MARK: - Scanner Hardware-Adaptive Budgets

    nonisolated static var scannerConcurrency: Int {
        adaptiveScannerConcurrency()
    }

    nonisolated static var scannerCheckpointInterval: Int {
        60
    }

    nonisolated static var scannerBatchSize: Int {
        switch currentTier {
        case .constrained: return 12
        case .balanced: return 18
        case .high: return 24
        }
    }

    nonisolated static var scannerCameraTargetSize: CGSize {
        switch currentTier {
        case .constrained: return CGSize(width: 512, height: 512)
        case .balanced: return CGSize(width: 576, height: 576)
        case .high: return CGSize(width: 640, height: 640)
        }
    }

    nonisolated static var scannerScreenshotTargetSize: CGSize {
        switch currentTier {
        case .constrained: return CGSize(width: 576, height: 960)
        case .balanced: return CGSize(width: 640, height: 1024)
        case .high: return CGSize(width: 720, height: 1120)
        }
    }

    nonisolated static var scannerLiveEmitBatchInterval: Int {
        switch currentTier {
        case .constrained: return 14
        case .balanced: return 10
        case .high: return 8
        }
    }

    // MARK: - UI, GPU & PhotoKit Budgets

    nonisolated static var gridThumbnailPixelSize: CGSize {
        switch currentTier {
        case .constrained: return CGSize(width: 180, height: 180)
        case .balanced: return CGSize(width: 240, height: 240)
        case .high: return CGSize(width: 280, height: 280)
        }
    }

    nonisolated static var deckMaxPixelEdge: CGFloat {
        switch currentTier {
        case .constrained: return 900
        case .balanced: return 1080
        case .high: return 1200
        }
    }

    nonisolated static var deckCacheLookahead: Int {
        switch currentTier {
        case .constrained: return 3
        case .balanced: return 4
        case .high: return 5
        }
    }

    nonisolated static var zoomViewerMaxPixelSize: CGSize {
        switch currentTier {
        case .constrained: return CGSize(width: 2048, height: 2048)
        case .balanced: return CGSize(width: 3072, height: 3072)
        case .high: return CGSize(width: 4096, height: 4096)
        }
    }
}
