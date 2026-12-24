import Foundation
import Photos
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Target asset category resolved from a natural-language cleanup query.
enum SmartQueryScope: String, Codable, Hashable, Sendable {
    case all
    case photos
    case screenshots
    case videos
    case livePhotos
    case receipts
    case blurry
    case duplicates
    case notInAnyAlbum

    var displayTitle: String {
        switch self {
        case .all: return "Media"
        case .photos: return "Photos"
        case .screenshots: return "Screenshots"
        case .videos: return "Videos"
        case .livePhotos: return "Live Photos"
        case .receipts: return "Receipts"
        case .blurry: return "Blurry Photos"
        case .duplicates: return "Duplicates"
        case .notInAnyAlbum: return "Not in Any Album"
        }
    }
}

/// Structured filter produced by our deterministic AZ / TR / RU / EN intent parser
/// and enhanced by on-device Apple Intelligence (`FoundationModels`) for open-ended queries.
struct SmartFilterIntent: Equatable, Hashable, Sendable {
    var scope: SmartQueryScope
    var minSizeMB: Double?
    var olderThanDays: Int?
    var year: Int?
    var merchantKeyword: String?
    var usedAppleIntelligence: Bool
    var summaryLabel: String

    init(
        scope: SmartQueryScope,
        minSizeMB: Double? = nil,
        olderThanDays: Int? = nil,
        year: Int? = nil,
        merchantKeyword: String? = nil,
        usedAppleIntelligence: Bool = false,
        summaryLabel: String = ""
    ) {
        self.scope = scope
        self.minSizeMB = minSizeMB
        self.olderThanDays = olderThanDays
        self.year = year
        self.merchantKeyword = merchantKeyword
        self.usedAppleIntelligence = usedAppleIntelligence
        self.summaryLabel = summaryLabel.isEmpty
            ? Self.buildSummaryLabel(
                scope: scope,
                minSizeMB: minSizeMB,
                olderThanDays: olderThanDays,
                year: year,
                merchantKeyword: merchantKeyword
            )
            : summaryLabel
    }

    static func buildSummaryLabel(
        scope: SmartQueryScope,
        minSizeMB: Double?,
        olderThanDays: Int?,
        year: Int?,
        merchantKeyword: String?
    ) -> String {
        var parts: [String] = []
        if let merchantKeyword, !merchantKeyword.isEmpty {
            parts.append(merchantKeyword)
        }
        parts.append(scope.displayTitle)
        if let minSizeMB, minSizeMB > 0 {
            if minSizeMB >= 1024 {
                parts.append(String(format: "≥ %.1f GB", minSizeMB / 1024.0))
            } else {
                parts.append("≥ \(Int(minSizeMB.rounded())) MB")
            }
        }
        if let olderThanDays, olderThanDays > 0 {
            parts.append("\(olderThanDays)d+ old")
        }
        if let year {
            parts.append("\(year)")
        }
        return parts.joined(separator: " · ")
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable(description: "Structured photo library cleanup filter extracted from a user search query.")
private struct GeneratedSmartFilter {
    @Guide(description: "Category: one of all, photos, screenshots, videos, livePhotos, receipts, blurry, duplicates, notInAnyAlbum")
    var scope: String

    @Guide(description: "Minimum file size in megabytes if mentioned, otherwise 0")
    var minSizeMB: Int

    @Guide(description: "Minimum age in days if mentioned (e.g. 90 for 3 months), otherwise 0")
    var olderThanDays: Int

    @Guide(description: "4-digit calendar year if mentioned (e.g. 2025), otherwise 0")
    var year: Int

    @Guide(description: "Bank or merchant name if mentioned (e.g. Birbank, Wolt, Bravo, Total), otherwise empty string")
    var merchantKeyword: String
}
#endif

/// 100% on-device Natural-Language Smart Search engine:
/// - Deterministic-first AZ / TR / RU / EN intent parser (never downgraded by LLM misunderstandings).
/// - Uses iOS 26 Apple Intelligence (`FoundationModels`) only when deterministic parsing cannot resolve
///   an open-ended query, ensuring Azerbaijani queries like "qəbzlər" or "Birbank qəbzləri" stay exact.
enum SmartQueryEngine {
    private static let knownMerchants: [(needle: String, display: String)] = [
        ("birbank", "Birbank"),
        ("kapital", "Kapital Bank"),
        ("pasha", "Pasha Bank"),
        ("leobank", "Leobank"),
        ("abb", "ABB"),
        ("unibank", "Unibank"),
        ("rabitabank", "Rabitabank"),
        ("yelo", "Yelo Bank"),
        ("expressbank", "Expressbank"),
        ("emanat", "eManat"),
        ("million", "MilliÖn"),
        ("m10", "m10"),
        ("epul", "ePul"),
        ("wolt", "Wolt"),
        ("bolt", "Bolt"),
        ("bravo", "Bravo"),
        ("araz", "Araz"),
        ("neptun", "Neptun"),
        ("bazarstore", "Bazarstore"),
        ("oba", "OBA"),
        ("total", "Total"),
        ("socar", "SOCAR"),
        ("azpetrol", "Azpetrol"),
        ("lukoil", "Lukoil"),
        ("azercell", "Azercell"),
        ("bakcell", "Bakcell"),
        ("kontakt", "Kontakt"),
        ("irshad", "Irshad"),
        ("soliton", "Soliton"),
        ("umico", "Umico"),
        ("trendyol", "Trendyol"),
        ("migros", "Migros"),
        ("uber", "Uber"),
        ("starbucks", "Starbucks"),
        ("mcdonald", "McDonald's"),
        ("kfc", "KFC"),
        ("zara", "Zara"),
        ("amazon", "Amazon"),
        ("netflix", "Netflix"),
        ("spotify", "Spotify"),
        ("apple", "Apple")
    ]

    /// Scope, modifier, and filler tokens stripped when extracting an arbitrary user brand/keyword.
    private static let nonKeywordStopWords: Set<String> = [
        // Receipts & banking generics
        "qebz", "qebzler", "qebzleri", "qebzlerin", "qebzi", "qabz", "qabzler",
        "cek", "cekler", "cekleri", "ceklerin", "ceki",
        "receipt", "receipts", "check", "checks", "invoice", "invoices",
        "fatura", "faturalar", "dekont", "dekontlar", "fis", "fisler",
        "bank", "banka", "odenis", "odenisler", "payment", "payments",
        "чек", "чеки", "квитанция", "квитанции", "оплата",
        // Media scopes
        "video", "videolar", "videolari", "videos", "klip", "clip", "видео",
        "foto", "fotolar", "fotolari", "photo", "photos", "sekil", "sekiller", "sekilleri",
        "image", "images", "picture", "pictures", "фото", "фотки", "картинки",
        "screenshot", "screenshots", "ekran", "goruntu", "goruntuleri", "goruntusu", "ss",
        "скриншот", "скриншоты", "скрин", "скрины",
        "live", "canli", "живые",
        "bulaniq", "bulanik", "blur", "blurry", "размытые", "размытое", "мутные",
        "dublikat", "dublikatlar", "duplikat", "duplicate", "duplicates", "kopya", "oxsar", "дубликаты",
        "albom", "albomda", "album", "albums", "olmayan", "unorganized", "альбом",
        // Size, time, grammar fillers (AZ/TR/RU/EN)
        "boyuk", "buyuk", "large", "heavy", "big", "yuxari", "yuksek", "cox", "over", "above", "more", "than", "bigger", "больше", "крупные",
        "kohne", "eski", "old", "older", "старые", "старше",
        "kecen", "gecen", "last", "previous", "прошлый", "прошлого", "прошлом",
        "bu", "this", "il", "ilin", "ilde", "yil", "yilin", "year", "год", "года", "году",
        "ay", "aydan", "month", "months", "месяц", "месяцев",
        "gun", "gunden", "day", "days", "день", "дней", "дня",
        "mb", "gb", "мб", "гб", "dan", "den", "tan", "ten", "ile", "ucun", "icin", "from", "with", "for", "and", "the", "all", "hamisi", "butun", "menim", "olan", "goster", "tap", "show", "find", "me", "my"
    ]

    private static let sizeRegex = try? NSRegularExpression(
        pattern: #"(\d+(?:[.,]\d+)?)\s*(gb|mb|гб|мб)"#,
        options: [.caseInsensitive]
    )

    private static let daysRegex = try? NSRegularExpression(
        pattern: #"(\d{1,4})\s*(gun|gün|day|days|d\b|дн|день|дней)"#,
        options: [.caseInsensitive]
    )

    private static let monthsRegex = try? NSRegularExpression(
        pattern: #"(\d{1,2})\s*(ay|month|months|месяц|мес)"#,
        options: [.caseInsensitive]
    )

    private static let yearRegex = try? NSRegularExpression(
        pattern: #"\b(20[1-3]\d)\b"#
    )

    /// Whether on-device Apple Intelligence (`FoundationModels`) is active on this device right now.
    nonisolated static var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    /// Parses a natural-language cleanup query (AZ / TR / RU / EN) on-device.
    /// Deterministic rules take priority so Azerbaijani/Turkish/Russian queries are never downgraded;
    /// iOS 26 `FoundationModels` runs only for open-ended queries that deterministic rules did not classify.
    static func parse(query: String, referenceDate: Date = Date()) async -> SmartFilterIntent {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let deterministic = parseDeterministic(query: trimmed, referenceDate: referenceDate)
        guard !trimmed.isEmpty else { return deterministic }

        // If our multilingual deterministic parser already identified a specific scope or filter,
        // trust it directly so on-device LLM cannot misinterpret Azerbaijani terms and downgrade to `.all`.
        let deterministicResolved = deterministic.scope != .all
            || deterministic.minSizeMB != nil
            || deterministic.olderThanDays != nil
            || deterministic.year != nil
            || deterministic.merchantKeyword != nil
        if deterministicResolved {
            return deterministic
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), SystemLanguageModel.default.availability == .available {
            if let aiIntent = await parseWithFoundationModels(
                query: trimmed,
                fallback: deterministic,
                referenceDate: referenceDate
            ) {
                return aiIntent
            }
        }
        #endif

        return deterministic
    }

    /// Zero-latency, 100% offline deterministic parser supporting Azerbaijani, Turkish, Russian, and English.
    nonisolated static func parseDeterministic(
        query: String,
        referenceDate: Date = Date()
    ) -> SmartFilterIntent {
        let normalized = GalleryScannerService.normalizeOCRText(query)
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: referenceDate)
        let words = tokenizeWords(normalized)

        // 1. Scope detection (specific categories first; "cek" uses word-prefix check to avoid future-tense verbs)
        var scope: SmartQueryScope = .all
        if matchesAny(normalized, ["qebz", "qabz", "receipt", "fatura", "dekont", "invoice", "чек", "квитанц", "bank"])
            || words.contains(where: { $0 == "cek" || $0.hasPrefix("cekler") || $0 == "ceki" || $0 == "fis" || $0.hasPrefix("fisler") }) {
            scope = .receipts
        } else if matchesAny(normalized, ["bulaniq", "bulanik", "blur", "razmit", "размыт", "мутн"]) {
            scope = .blurry
        } else if matchesAny(normalized, ["video", "видео", "klip", "clip"]) {
            scope = .videos
        } else if matchesAny(normalized, ["screenshot", "ekran", "скриншот", "скрин"]) || words.contains("ss") {
            scope = .screenshots
        } else if matchesAny(normalized, ["live", "canli", "жив"]) {
            scope = .livePhotos
        } else if matchesAny(normalized, ["dublikat", "duplikat", "duplicate", "kopya", "oxsar", "дубликат", "похож"]) {
            scope = .duplicates
        } else if matchesAny(normalized, ["albom", "album", "альбом", "unorganized"]) {
            scope = .notInAnyAlbum
        } else if matchesAny(normalized, ["sekil", "foto", "photo", "image", "picture", "фото", "фотк"]) {
            scope = .photos
        }

        // 2. Known merchant keyword detection
        var merchantKeyword: String?
        for entry in knownMerchants {
            if entry.needle.count <= 4 {
                if words.contains(entry.needle) {
                    merchantKeyword = entry.display
                    break
                }
            } else if normalized.contains(entry.needle) {
                merchantKeyword = entry.display
                break
            }
        }

        // 3. Minimum size extraction (MB / GB)
        var minSizeMB: Double?
        let fullRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        if let regex = sizeRegex, let match = regex.firstMatch(in: normalized, range: fullRange),
           let numRange = Range(match.range(at: 1), in: normalized),
           let unitRange = Range(match.range(at: 2), in: normalized),
           let val = Double(normalized[numRange].replacingOccurrences(of: ",", with: ".")) {
            let unit = normalized[unitRange].lowercased()
            minSizeMB = (unit == "gb" || unit == "гб") ? val * 1024.0 : val
        } else if matchesAny(normalized, ["boyuk", "buyuk", "large", "heavy", "big", "крупн", "больш"]) {
            minSizeMB = (scope == .videos) ? 50.0 : 10.0
        }

        // 4. Age / Older-than-days extraction
        var olderThanDays: Int?
        if let regex = daysRegex, let match = regex.firstMatch(in: normalized, range: fullRange),
           let numRange = Range(match.range(at: 1), in: normalized),
           let days = Int(normalized[numRange]), days > 0 {
            olderThanDays = days
        } else if let regex = monthsRegex, let match = regex.firstMatch(in: normalized, range: fullRange),
                  let numRange = Range(match.range(at: 1), in: normalized),
                  let months = Int(normalized[numRange]), months > 0 {
            olderThanDays = months * 30
        } else if matchesAny(normalized, ["kohne", "eski", "old", "стар"]) {
            olderThanDays = 90
        }

        // 5. Explicit year or relative year ("last year" / "keçən il")
        var year: Int?
        if let regex = yearRegex, let match = regex.firstMatch(in: normalized, range: fullRange),
           let yearRange = Range(match.range(at: 1), in: normalized),
           let parsedYear = Int(normalized[yearRange]) {
            year = parsedYear
        } else if matchesAny(normalized, ["kecen il", "gecen yil", "last year", "прошл"]) {
            year = currentYear - 1
        } else if matchesAny(normalized, ["bu il", "this year", "в этом году"]) {
            year = currentYear
        }

        // 6. Dynamic brand / custom keyword extraction for queries like "socar qəbzləri" or "azpetrol çek"
        if merchantKeyword == nil && (scope == .receipts || scope == .screenshots) {
            let residual = extractResidualKeyword(from: words)
            if let residual {
                merchantKeyword = residual.capitalized
            }
        }

        if merchantKeyword != nil && (scope == .all || scope == .photos) {
            scope = .receipts
        }

        return SmartFilterIntent(
            scope: scope,
            minSizeMB: minSizeMB,
            olderThanDays: olderThanDays,
            year: year,
            merchantKeyword: merchantKeyword,
            usedAppleIntelligence: false
        )
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func parseWithFoundationModels(
        query: String,
        fallback: SmartFilterIntent,
        referenceDate: Date
    ) async -> SmartFilterIntent? {
        let currentYear = Calendar.current.component(.year, from: referenceDate)
        let instructions = """
        Convert a user's photo library search query (in Azerbaijani, Turkish, Russian, or English) into a structured filter.
        Current calendar year is \(currentYear).
        Valid scope values: all, photos, screenshots, videos, livePhotos, receipts, blurry, duplicates, notInAnyAlbum.
        Azerbaijani/Turkish/Russian hints: qəbzlər/çeklər/fatura/dekont/чеки = receipts; bulanıq/размытые = blurry; videolar = videos; şəkillər = photos; ekran görüntüsü/skrinşot = screenshots.
        If a bank or store name is mentioned, set scope to receipts and put the name in merchantKeyword.
        Use 0 or empty string when a field is not specified.
        """

        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: query,
                generating: GeneratedSmartFilter.self
            )
            let raw = response.content
            let aiScope = SmartQueryScope(rawValue: raw.scope.trimmingCharacters(in: .whitespacesAndNewlines))
            let resolvedScope: SmartQueryScope
            if fallback.scope != .all {
                resolvedScope = fallback.scope
            } else if let aiScope, aiScope != .all {
                resolvedScope = aiScope
            } else {
                resolvedScope = fallback.scope
            }

            let resolvedSize: Double? = raw.minSizeMB > 0 ? Double(raw.minSizeMB) : fallback.minSizeMB
            let resolvedDays: Int? = raw.olderThanDays > 0 ? raw.olderThanDays : fallback.olderThanDays
            let resolvedYear: Int? = (raw.year >= 2005 && raw.year <= currentYear + 1) ? raw.year : fallback.year
            let trimmedMerchant = raw.merchantKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedMerchant: String? = !trimmedMerchant.isEmpty ? trimmedMerchant : fallback.merchantKeyword

            return SmartFilterIntent(
                scope: resolvedMerchant != nil && resolvedScope == .all ? .receipts : resolvedScope,
                minSizeMB: resolvedSize,
                olderThanDays: resolvedDays,
                year: resolvedYear,
                merchantKeyword: resolvedMerchant,
                usedAppleIntelligence: true
            )
        } catch {
            return nil
        }
    }
    #endif

    // MARK: - Query Execution Against PhotoKit & Local SQLite Index

    @MainActor
    static func execute(
        intent: SmartFilterIntent,
        using photoLibraryManager: PhotoLibraryManager,
        smartListsStore: SmartListsStore,
        galleryScanner: GalleryScannerService? = nil
    ) async -> [PhotoAssetItem] {
        // Revalidate stale loose receipts & enrich metadata/OCR tokens before searching receipts
        // so non-receipt screenshots are pruned and brand keywords ("Birbank", "Total") match reliably.
        if intent.scope == .receipts, let galleryScanner {
            await galleryScanner.revalidateAndEnrichReceipts(into: smartListsStore)
        }

        var candidates: [PhotoAssetItem]
        switch intent.scope {
        case .screenshots:
            candidates = await photoLibraryManager.fetchAssets(for: .screenshots)
        case .videos:
            candidates = await photoLibraryManager.fetchAssets(for: .largeFiles).filter(\.isVideo)
        case .photos:
            let all = await photoLibraryManager.fetchAssets(for: .allPhotos)
            candidates = all.filter { !$0.isVideo }
        case .livePhotos:
            candidates = await photoLibraryManager.fetchLivePhotoAssets()
        case .receipts:
            candidates = await photoLibraryManager.fetchAssets(withIDs: smartListsStore.scanSnapshot.receiptsAssetIDs)
        case .blurry:
            candidates = await photoLibraryManager.fetchAssets(withIDs: smartListsStore.scanSnapshot.blurryAssetIDs)
        case .duplicates:
            let ids = smartListsStore.scanSnapshot.duplicateGroups.flatMap(\.duplicateAssetIDs)
            candidates = await photoLibraryManager.fetchAssets(withIDs: ids)
        case .notInAnyAlbum:
            candidates = await photoLibraryManager.fetchNotInAnyAlbumAssets()
        case .all:
            if intent.minSizeMB != nil {
                candidates = await photoLibraryManager.fetchAssets(for: .largeFiles)
            } else {
                let all = await photoLibraryManager.fetchAssets(for: .allPhotos)
                candidates = Array(all.prefix(800))
            }
        }

        let calendar = Calendar.current
        let now = Date()

        // Filter by calendar year
        if let targetYear = intent.year {
            candidates = candidates.filter { item in
                guard let date = item.creationDate else { return false }
                return calendar.component(.year, from: date) == targetYear
            }
        }

        // Filter by age ("older than N days")
        if let days = intent.olderThanDays, days > 0 {
            let cutoff = calendar.date(byAdding: .day, value: -days, to: now) ?? now
            candidates = candidates.filter { item in
                guard let date = item.creationDate else { return false }
                return date < cutoff
            }
        }

        // Filter by merchant / keyword using extracted ReceiptMetadata + indexed OCR tokens
        if let keyword = intent.merchantKeyword, !keyword.isEmpty {
            let needle = GalleryScannerService.normalizeOCRText(keyword)
            let needleParts = tokenizeWords(needle).filter { $0.count >= 2 }
            let metadataByID = smartListsStore.scanSnapshot.receiptMetadataByID ?? [:]
            let db = smartListsStore.scanDatabase
            let candidateIDs = candidates.map(\.id)
            let tokenLookup: [String: [String]] = await Task.detached(priority: .utility) {
                guard let db else { return [:] }
                let recs = db.fetchRecords(forIDs: candidateIDs)
                return Dictionary(uniqueKeysWithValues: recs.map { ($0.localIdentifier, $0.ocrTokens) })
            }.value

            candidates = candidates.filter { item in
                if let merchant = metadataByID[item.id]?.merchant {
                    let normMerchant = GalleryScannerService.normalizeOCRText(merchant)
                    if normMerchant.contains(needle) || needleParts.allSatisfy({ normMerchant.contains($0) }) {
                        return true
                    }
                }
                if let tokens = tokenLookup[item.id], !tokens.isEmpty {
                    let joined = tokens.joined(separator: " ")
                    if joined.contains(needle) {
                        return true
                    }
                    if !needleParts.isEmpty && needleParts.allSatisfy({ part in
                        tokens.contains(where: { $0.contains(part) })
                    }) {
                        return true
                    }
                }
                return false
            }
        }

        // Filter by minimum file size in MB
        if let minMB = intent.minSizeMB, minMB > 0 {
            let minBytes = Int64((minMB * 1_048_576.0).rounded())
            let unresolved = candidates.filter { $0.fileSizeBytes == nil }
            let resolvedSizes: [String: Int64]
            if !unresolved.isEmpty {
                resolvedSizes = await photoLibraryManager.resolveFileSizes(for: Array(unresolved.prefix(500)))
            } else {
                resolvedSizes = [:]
            }

            candidates = candidates.compactMap { item in
                let size = item.fileSizeBytes ?? resolvedSizes[item.id] ?? 0
                guard size >= minBytes else { return nil }
                var copy = item
                copy.fileSizeBytes = size
                return copy
            }
            .sorted { ($0.fileSizeBytes ?? 0) > ($1.fileSizeBytes ?? 0) }
        }

        return candidates
    }

    // MARK: - Private Helpers

    private nonisolated static func matchesAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private nonisolated static func tokenizeWords(_ normalized: String) -> [String] {
        normalized
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    private nonisolated static func extractResidualKeyword(from words: [String]) -> String? {
        let filtered = words.filter { word in
            guard word.count >= 3 else { return false }
            guard word.contains(where: \.isLetter) else { return false }
            guard !nonKeywordStopWords.contains(word) else { return false }
            // Ignore Azerbaijani/Turkish case suffixes attached to numbers (e.g. "50mb", "90gun")
            if word.first?.isNumber == true { return false }
            return true
        }
        guard !filtered.isEmpty, filtered.count <= 2 else { return nil }
        return filtered.joined(separator: " ")
    }
}
