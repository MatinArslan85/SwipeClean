# SwipeClean — App Store Submission & Launch Readiness Checklist

## 1. Draft App Review Notes (Proactively Addressing Guideline 4.3 — Spam & Guideline 3.1.2)

Paste the text below into **App Store Connect → App Review Information → Notes**:

> **SwipeClean — Native Privacy-First Photo & Video Storage Rescue**
>
> - **100% Original Native Architecture:** Built from scratch in Swift 5.9+, SwiftUI, PhotoKit, Apple Vision, AVFoundation, SQLite3 (WAL), WidgetKit, and StoreKit 2. No third-party ad SDKs, no analytics SDKs, no WebViews, and no boilerplate template code.
> - **Distinctive, Non-Generic Capabilities (Guideline 4.3 Differentiation):**
>   1. **Multilingual Receipt & Bank Slip OCR (AZ / TR / RU / EN) + PDF Archive Export:** On-device `VNRecognizeTextRequest` with dynamic language detection and custom regional banking dictionaries identifies receipts, lets users filter receipts older than 90 days, and exports them into a single A4 PDF via the Files app before staging originals for cleanup.
>   2. **HEVC Video Compression with Real 5–8s Side-by-Side Quality Preview:** Encodes a live sample clip before full transcoding so users visually compare Original vs. HEVC side-by-side. Preserves `creationDate`, GPS, HDR metadata, audio tracks, and user album memberships, automatically skips files if output is not smaller, and supports iOS 26 `BGContinuedProcessingTask` with persisted pause/resume state.
>   3. **Lossless Batch Live Photo → Still Converter:** Extracts original HDR/HEIC still resources via `PHAssetResourceManager`, preserves dates/GPS/favorites/albums, and never auto-deletes per item — originals are only moved to Recently Deleted after one explicit native confirmation.
>   4. **Bokeh-Aware Blur Detection & Aesthetics Best-Shot Ranking:** Evaluates Portrait (`.photoDepthEffect`) sharpness strictly inside the subject face or Vision saliency ROI on a fixed 640px scale so portrait bokeh is never misclassified as blurry; ranks duplicate bursts using iOS 18+ `CalculateImageAestheticsScoresRequest`.
>   5. **4-Direction Triage Ergonomics & Safety:** Left = stage to Trash Queue (never immediate deletion), Right = Keep, Up = Decide Later, Down = Save/Create Folder (App List or Photos Album), Double-Tap = Favorite, plus a local Sensitive/Protect shield and iCloud Shared Album warnings.
> - **Zero Tracking & Honest Storage Copy:** `NSPrivacyTracking = false`. No login or account creation required. All storage figures are labeled as estimates, and post-delete confirmation explicitly informs users that items move to Photos → Recently Deleted (recoverable for 30 days).
> - **Transparent Hybrid Monetization (Guideline 3.1.2):** Basic swipe cleanup is unlimited and ad-free. No weekly subscriptions. Pro Annual ($24.99/year with 7-day free trial) and Pro Lifetime ($34.99 one-time) display exact localized prices, renewal terms above the fold next to the CTA, a visible Close (X) button, Restore Purchases, Privacy Policy, and Apple Standard EULA.

---

## 2. Instruments Profiling Protocol (3–4 GB RAM Physical Device — iPhone SE 2 / XR / 11)

Before submitting to App Store Connect, profile a **Release** build on a physical 3–4 GB RAM device (where foreground Jetsam limits are ~1.0–1.5 GB) with a 10,000+ photo library:

1. **Build Configuration:** Select `Product → Profile` (`Cmd + I`) using the `Release` build configuration.
2. **Memory / Jetsam Ceiling (Allocations + VM Tracker):**
   - Launch **Allocations** and **VM Tracker** instruments.
   - Trigger **Scan Library** on Clean Hub and scroll through **Duplicates** + **Swipe Deck** rapidly for 3 minutes.
   - **Pass criteria:**
     - Dirty Memory footprint (`phys_footprint`) stays strictly **< 450 MB** during scanning and **< 250 MB** during deck swiping (well under the ~1.0–1.5 GB Jetsam kill threshold).
     - Per-asset `autoreleasepool` + `320px / 640px / 960px` targeted decodes prevent sawtooth/unbounded `CMPhoto` / `IOSurface` growth.
     - Verify `ScanIndexDatabase` WAL memory cache remains ~2 MB (`PRAGMA cache_size = -2000`).
     - Simulate memory pressure in Xcode (`Debug → Simulate Memory Warning`): verify `PHCachingImageManager` stops caching immediately and scanner drops to 1 worker without crashing.
3. **Leaks Instrument:**
   - Run **Leaks** while swiping 50+ mixed photos/videos (`AVPlayer` lifecycle), opening/closing `ZoomablePhotoViewer`, and running a scan pause/resume cycle.
   - **Pass criteria:** 0 persistent `UIImage`, `CGImage`, `AVPlayerItem`, or `VNFeaturePrintObservation` retain cycles.
4. **Energy Log & Thermal State:**
   - Run **Energy Log** during a full scan and during a 3-video HEVC compression batch.
   - Verify backgrounding the app mid-scan transitions cleanly to `"Paused in background — resumes automatically"` with zero Metal/Vision GPU crash, and returning to foreground resumes from the SQLite checkpoint.

---

## 3. Pre-Submission App Store Connect Checklist (When Switching to Paid Apple Developer Account)

- [ ] **Bundle IDs & Signing:** Switch `DEVELOPMENT_TEAM` from Free Personal Team (`9HLT3U8SR7`) to Paid Apple Developer Team in `SwipeClean`, `SwipeCleanTests`, and `SwipeCleanWidget`.
- [ ] **Enable Widget Embedding & App Group:**
  - Add **App Groups** capability (`group.com.matinarslan.swipeclean`) to both `SwipeClean` and `SwipeCleanWidget`.
  - Add `SwipeCleanWidget.appex` to `SwipeClean` target → **General → Frameworks, Libraries, and Embedded Content** (`Embed Foundation Extensions`).
  - Verify `SharedWidgetStatsBridge` automatically switches from `.standard` fallback to the shared App Group container.
- [ ] **In-App Purchases (StoreKit 2):**
  - Create Subscription Group **SwipeClean Pro** in App Store Connect with `com.matinarslan.swipeclean.pro.annual` ($24.99/year + 7-day free trial introductory offer).
  - Create Non-Consumable `com.matinarslan.swipeclean.pro.lifetime` ($34.99 one-time).
  - Configure regional pricing tiers for Azerbaijan, Turkey, and CIS markets (~40–50% localized pricing).
  - Remove `StoreKitConfigurationFileReference` only if testing real Sandbox/TestFlight purchases (Xcode automatically ignores `.storekit` in Release/Archive builds).
- [ ] **Privacy Manifests & Metadata Hygiene:**
  - Verify `SwipeClean.app/PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`, `UserDefaults` (`CA92.1`, `1C8F.1`), `DiskSpace` (`85F4.1`, `E174.1`), and `FileTimestamp` (`C617.1`, `DDA9.1`).
  - Verify `SwipeCleanWidget.appex/PrivacyInfo.xcprivacy` declares `UserDefaults` (`1C8F.1`).
  - Verify `Info.plist` contains `ITSAppUsesNonExemptEncryption = false`.
  - Host a real Privacy Policy page at `https://swipeclean.app/privacy` (or update `PaywallView.privacyPolicyURL` to your live URL before submission).
- [ ] **Localization (`Localizable.xcstrings`):**
  - Test UI in English (`en`), Azerbaijani (`az`), Turkish (`tr`), and Russian (`ru`) via Scheme → Options → App Language.
- [ ] **Screenshots & Metadata:**
  - Capture 6.9" and 6.5" App Store screenshots in both Light and Dark Mode showcasing Clean Hub, 4-direction Swipe Deck, Receipts 90-day PDF export, Side-by-Side HEVC Video Preview, and Safe Trash Queue.
  - Ensure App Store description never references competitor trademarks ("Tinder", "SwipeWipe", etc.) and states storage savings are estimates.
