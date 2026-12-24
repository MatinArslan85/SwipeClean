import Foundation

/// Structured merchant and expense metadata extracted on-device from receipt & bank-slip OCR text.
struct ReceiptMetadata: Codable, Equatable, Hashable, Sendable {
    var merchant: String?
    var amount: Double?
    var currency: String?

    init(merchant: String? = nil, amount: Double? = nil, currency: String? = nil) {
        self.merchant = merchant
        self.amount = amount
        self.currency = currency
    }

    var formattedAmount: String? {
        guard let amount, amount > 0 else { return nil }
        let numberText = String(format: "%.2f", amount)
        if let currency, !currency.isEmpty {
            return "\(numberText) \(currency)"
        }
        return numberText
    }

    /// Compact single-line badge displayed on receipt thumbnails (e.g., "Birbank · 45.50 AZN").
    var compactBadge: String? {
        switch (merchant, formattedAmount) {
        case let (m?, a?): return "\(m) · \(a)"
        case let (nil, a?): return a
        case let (m?, nil): return m
        case (nil, nil): return nil
        }
    }
}

/// Deterministic, zero-cloud AZ / TR / RU / EN receipt parser extracting merchant, total amount, and currency.
enum ReceiptMetadataParser {
    private static let knownMerchants: [(pattern: String, display: String)] = [
        ("birbank", "Birbank"),
        ("kapital bank", "Kapital Bank"),
        ("kapitalbank", "Kapital Bank"),
        ("pasha bank", "Pasha Bank"),
        ("pashabank", "Pasha Bank"),
        ("leobank", "Leobank"),
        ("abb mobile", "ABB"),
        ("unibank", "Unibank"),
        ("ubank", "Unibank"),
        ("rabitabank", "Rabitabank"),
        ("yelo", "Yelo Bank"),
        ("expressbank", "Expressbank"),
        ("emanat", "eManat"),
        ("million", "MilliÖn"),
        ("m10", "m10"),
        ("epul", "ePul"),
        ("hesab.az", "Hesab.az"),
        ("asan odenis", "ASAN Ödəniş"),
        ("wolt", "Wolt"),
        ("bolt food", "Bolt Food"),
        ("bolt", "Bolt"),
        ("bravo", "Bravo"),
        ("araz", "Araz"),
        ("neptun", "Neptun"),
        ("bazarstore", "Bazarstore"),
        ("oba", "OBA"),
        ("trendyol", "Trendyol"),
        ("migros", "Migros"),
        ("yemeksepeti", "Yemeksepeti"),
        ("getir", "Getir"),
        ("uber", "Uber"),
        ("starbucks", "Starbucks"),
        ("amazon", "Amazon"),
        ("apple pay", "Apple Pay"),
        ("app store", "App Store"),
        ("netflix", "Netflix"),
        ("spotify", "Spotify")
    ]

    private static let totalLineKeywords: [String] = [
        "cemi", "yekun", "mebleg", "odenis", "toplam", "tutar",
        "total", "amount charged", "amount", "subtotal", "paid",
        "итого", "сумма", "к оплате", "оплата"
    ]

    private static let currencyPrefixRegex = try? NSRegularExpression(
        pattern: #"([\$€₼₺₽])\s*(\d{1,6}(?:[.,]\d{2}))"#
    )

    private static let currencySuffixRegex = try? NSRegularExpression(
        pattern: #"(\d{1,6}(?:[.,]\d{2}))\s*(azn|manat|usd|eur|try|tl|rub|[\$€₼₺₽])"#,
        options: [.caseInsensitive]
    )

    private static let bareDecimalRegex = try? NSRegularExpression(
        pattern: #"(?<!\d)(\d{1,6}[.,]\d{2})(?!\d)"#
    )

    /// Parses merchant, total amount, and currency from OCR text lines.
    nonisolated static func parse(lines: [String]) -> ReceiptMetadata? {
        guard !lines.isEmpty else { return nil }
        let joinedNormalized = GalleryScannerService.normalizeOCRText(lines.joined(separator: "\n"))

        // 1. Merchant detection (known regional/global brands first, clean header fallback second).
        var merchant: String?
        for entry in knownMerchants where joinedNormalized.contains(entry.pattern) {
            merchant = entry.display
            break
        }
        if merchant == nil {
            merchant = extractFallbackMerchant(from: lines)
        }

        // 2. Amount & currency extraction prioritizing total/amount lines.
        var bestTotalCandidate: (amount: Double, currency: String?, priority: Int)?

        for line in lines {
            let norm = GalleryScannerService.normalizeOCRText(line)
            let isTotalLine = totalLineKeywords.contains { norm.contains($0) }
            let basePriority = isTotalLine ? 20 : 5

            for match in extractAmounts(from: line) {
                let currencyBonus = (match.currency != nil) ? 5 : 0
                let priority = basePriority + currencyBonus
                if let current = bestTotalCandidate {
                    if priority > current.priority || (priority == current.priority && match.amount > current.amount) {
                        bestTotalCandidate = (match.amount, match.currency, priority)
                    }
                } else {
                    bestTotalCandidate = (match.amount, match.currency, priority)
                }
            }
        }

        // Infer default currency from document text if the winning amount lacked an inline symbol.
        var resolvedCurrency = bestTotalCandidate?.currency
        if resolvedCurrency == nil && bestTotalCandidate != nil {
            resolvedCurrency = inferDocumentCurrency(normalizedText: joinedNormalized)
        }

        guard merchant != nil || bestTotalCandidate != nil else { return nil }
        return ReceiptMetadata(
            merchant: merchant,
            amount: bestTotalCandidate?.amount,
            currency: resolvedCurrency
        )
    }

    /// Aggregates extracted receipt amounts grouped by currency code, sorted by total descending.
    nonisolated static func summarizeTotals(
        _ items: [ReceiptMetadata]
    ) -> [(currency: String, total: Double, count: Int)] {
        var totalsByCurrency: [String: (sum: Double, count: Int)] = [:]
        for meta in items {
            guard let amount = meta.amount, amount > 0 else { continue }
            let code = meta.currency ?? "—"
            let existing = totalsByCurrency[code] ?? (0, 0)
            totalsByCurrency[code] = (existing.sum + amount, existing.count + 1)
        }
        return totalsByCurrency
            .map { (currency: $0.key, total: $0.value.sum, count: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.total > rhs.total
            }
    }

    // MARK: - Private Helpers

    private nonisolated static func extractAmounts(from rawLine: String) -> [(amount: Double, currency: String?)] {
        var found: [(Double, String?)] = []
        let nsRange = NSRange(rawLine.startIndex..<rawLine.endIndex, in: rawLine)

        if let regex = currencyPrefixRegex {
            for match in regex.matches(in: rawLine, range: nsRange) {
                if let symRange = Range(match.range(at: 1), in: rawLine),
                   let numRange = Range(match.range(at: 2), in: rawLine),
                   let value = parseDecimal(String(rawLine[numRange])) {
                    found.append((value, normalizeCurrency(String(rawLine[symRange]))))
                }
            }
        }

        if let regex = currencySuffixRegex {
            for match in regex.matches(in: rawLine, range: nsRange) {
                if let numRange = Range(match.range(at: 1), in: rawLine),
                   let curRange = Range(match.range(at: 2), in: rawLine),
                   let value = parseDecimal(String(rawLine[numRange])) {
                    found.append((value, normalizeCurrency(String(rawLine[curRange]))))
                }
            }
        }

        if found.isEmpty, let regex = bareDecimalRegex {
            for match in regex.matches(in: rawLine, range: nsRange) {
                if let numRange = Range(match.range(at: 1), in: rawLine),
                   let value = parseDecimal(String(rawLine[numRange])),
                   value > 0 && value < 500_000 {
                    found.append((value, nil))
                }
            }
        }

        return found
    }

    private nonisolated static func parseDecimal(_ raw: String) -> Double? {
        let normalized = raw.replacingOccurrences(of: ",", with: ".")
        return Double(normalized)
    }

    private nonisolated static func normalizeCurrency(_ token: String) -> String {
        switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "₼", "azn", "manat": return "AZN"
        case "₺", "try", "tl": return "TRY"
        case "$", "usd": return "USD"
        case "€", "eur": return "EUR"
        case "₽", "rub": return "RUB"
        default: return token.uppercased()
        }
    }

    private nonisolated static func inferDocumentCurrency(normalizedText: String) -> String? {
        if normalizedText.contains("azn") || normalizedText.contains("manat") || normalizedText.contains("₼") || normalizedText.contains("voen") || normalizedText.contains("edv") {
            return "AZN"
        }
        if normalizedText.contains("try") || normalizedText.contains("₺") || normalizedText.contains("kdv") || normalizedText.contains("dekont") {
            return "TRY"
        }
        if normalizedText.contains("rub") || normalizedText.contains("₽") || normalizedText.contains("ндс") {
            return "RUB"
        }
        if normalizedText.contains("usd") || normalizedText.contains("$") {
            return "USD"
        }
        if normalizedText.contains("eur") || normalizedText.contains("€") {
            return "EUR"
        }
        return nil
    }

    private nonisolated static func extractFallbackMerchant(from lines: [String]) -> String? {
        for raw in lines.prefix(4) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3, trimmed.count <= 28 else { continue }
            let letterCount = trimmed.filter(\.isLetter).count
            let digitCount = trimmed.filter(\.isNumber).count
            guard letterCount >= 3 && digitCount <= 2 else { continue }
            let norm = GalleryScannerService.normalizeOCRText(trimmed)
            let isGenericHeader = ["qebz", "cek", "receipt", "invoice", "dekont", "fatura", "чек", "квитанция", "status"].contains(norm)
            if !isGenericHeader {
                return trimmed
            }
        }
        return nil
    }
}
