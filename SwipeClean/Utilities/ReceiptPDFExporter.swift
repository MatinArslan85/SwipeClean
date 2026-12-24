import Foundation
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// SwiftUI `FileDocument` wrapper for exporting compiled receipt PDFs directly to the Files app.
struct ReceiptPDFDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Itemized ledger row rendered on Page 1 of an exported receipt PDF archive.
struct ReceiptPDFLedgerRow: Sendable {
    let date: Date?
    let merchant: String
    let amountText: String
}

/// Utilities for filtering aged receipts and compiling selected receipt photos into a single multi-page PDF.
enum ReceiptPDFExporter {
    /// Default age threshold (90 days) for quick receipt cleanup filtering.
    static let defaultOlderThanDays = 90

    /// Returns true if the given date is strictly older than `days` relative to `referenceDate`.
    nonisolated static func isOlderThan(
        days: Int,
        date: Date?,
        referenceDate: Date = Date()
    ) -> Bool {
        guard let date else { return false }
        let cutoff = Calendar.current.date(byAdding: .day, value: -max(0, days), to: referenceDate) ?? referenceDate
        return date < cutoff
    }

    /// Compiles an ordered list of images into a print-ready A4 PDF document, optionally prepending
    /// a structured Expense Summary Ledger page when receipt metadata is available.
    nonisolated static func makePDFData(
        from images: [UIImage],
        ledgerRows: [ReceiptPDFLedgerRow] = [],
        currencyTotals: [(currency: String, total: Double, count: Int)] = []
    ) -> Data? {
        guard !images.isEmpty else { return nil }

        let pageBounds = CGRect(x: 0, y: 0, width: 595.2, height: 841.8) // A4 @ 72 DPI
        let margin: CGFloat = 28
        let contentBounds = pageBounds.insetBy(dx: margin, dy: margin)

        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextCreator as String: "SwipeClean",
            kCGPDFContextTitle as String: "Receipts Export"
        ]

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds, format: format)
        return renderer.pdfData { context in
            if !ledgerRows.isEmpty || !currencyTotals.isEmpty {
                autoreleasepool {
                    drawSummaryLedgerPage(
                        context: context,
                        contentBounds: contentBounds,
                        rows: ledgerRows,
                        currencyTotals: currencyTotals
                    )
                }
            }

            for image in images {
                autoreleasepool {
                    context.beginPage()

                    let imageSize = image.size
                    guard imageSize.width > 0, imageSize.height > 0 else { return }

                    let widthRatio = contentBounds.width / imageSize.width
                    let heightRatio = contentBounds.height / imageSize.height
                    let scale = min(widthRatio, heightRatio)

                    let drawWidth = imageSize.width * scale
                    let drawHeight = imageSize.height * scale
                    let originX = contentBounds.midX - (drawWidth / 2)
                    let originY = contentBounds.midY - (drawHeight / 2)

                    image.draw(in: CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight))
                }
            }
        }
    }

    private nonisolated static func drawSummaryLedgerPage(
        context: UIGraphicsPDFRendererContext,
        contentBounds: CGRect,
        rows: [ReceiptPDFLedgerRow],
        currencyTotals: [(currency: String, total: Double, count: Int)]
    ) {
        context.beginPage()
        var y = contentBounds.minY

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 22, weight: .bold),
            .foregroundColor: UIColor.label
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: UIColor.secondaryLabel
        ]
        let headerAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: UIColor.secondaryLabel
        ]
        let rowAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: UIColor.label
        ]
        let totalAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: UIColor.systemBlue
        ]

        "SwipeClean · Receipts Summary".draw(at: CGPoint(x: contentBounds.minX, y: y), withAttributes: titleAttrs)
        y += 28

        let exportedDateText = "Exported \(Date().formatted(date: .abbreviated, time: .shortened)) · \(rows.count) receipts"
        exportedDateText.draw(at: CGPoint(x: contentBounds.minX, y: y), withAttributes: subtitleAttrs)
        y += 24

        if !currencyTotals.isEmpty {
            let totalsLine = currencyTotals
                .map { "\($0.currency) \(String(format: "%.2f", $0.total)) (\($0.count))" }
                .joined(separator: "   ·   ")
            totalsLine.draw(at: CGPoint(x: contentBounds.minX, y: y), withAttributes: totalAttrs)
            y += 26
        }

        // Table Header
        let dateColX = contentBounds.minX
        let merchantColX = contentBounds.minX + 105
        let amountColX = contentBounds.maxX - 120

        "DATE".draw(at: CGPoint(x: dateColX, y: y), withAttributes: headerAttrs)
        "MERCHANT".draw(at: CGPoint(x: merchantColX, y: y), withAttributes: headerAttrs)
        "AMOUNT".draw(at: CGPoint(x: amountColX, y: y), withAttributes: headerAttrs)
        y += 18

        let dividerPath = UIBezierPath()
        dividerPath.move(to: CGPoint(x: contentBounds.minX, y: y))
        dividerPath.addLine(to: CGPoint(x: contentBounds.maxX, y: y))
        UIColor.separator.setStroke()
        dividerPath.lineWidth = 0.75
        dividerPath.stroke()
        y += 8

        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none

        for row in rows {
            if y > contentBounds.maxY - 24 {
                context.beginPage()
                y = contentBounds.minY
            }
            let dateStr = row.date.map { dateFormatter.string(from: $0) } ?? "—"
            dateStr.draw(at: CGPoint(x: dateColX, y: y), withAttributes: rowAttrs)
            row.merchant.draw(
                in: CGRect(x: merchantColX, y: y, width: amountColX - merchantColX - 10, height: 18),
                withAttributes: rowAttrs
            )
            row.amountText.draw(at: CGPoint(x: amountColX, y: y), withAttributes: rowAttrs)
            y += 20
        }
    }

    /// Loads high-legibility images for the selected `PHAsset`s off the main thread and compiles them into a single PDF
    /// with a Page 1 Expense Summary Ledger whenever receipt metadata was extracted.
    nonisolated static func exportPDFData(
        for assets: [PHAsset],
        metadataByID: [String: ReceiptMetadata] = [:]
    ) async -> Data? {
        guard !assets.isEmpty else { return nil }

        let ledgerRows: [ReceiptPDFLedgerRow] = assets.map { asset in
            let meta = metadataByID[asset.localIdentifier]
            return ReceiptPDFLedgerRow(
                date: asset.creationDate,
                merchant: meta?.merchant ?? "Receipt",
                amountText: meta?.formattedAmount ?? "—"
            )
        }
        let currencyTotals = ReceiptMetadataParser.summarizeTotals(
            assets.compactMap { metadataByID[$0.localIdentifier] }
        )

        return await Task.detached(priority: .userInitiated) {
            let maxPixelSize = CGSize(width: 1600, height: 2200)
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            options.isSynchronous = true

            var images: [UIImage] = []
            images.reserveCapacity(assets.count)

            let manager = PHImageManager.default()
            for asset in assets {
                if Task.isCancelled { return nil }
                autoreleasepool {
                    var fetched: UIImage?
                    manager.requestImage(
                        for: asset,
                        targetSize: maxPixelSize,
                        contentMode: .aspectFit,
                        options: options
                    ) { image, _ in
                        fetched = image
                    }
                    if let fetched {
                        images.append(fetched)
                    }
                }
            }

            return makePDFData(
                from: images,
                ledgerRows: metadataByID.isEmpty ? [] : ledgerRows,
                currencyTotals: currencyTotals
            )
        }.value
    }

    static func defaultFilename(referenceDate: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "SwipeClean-Receipts-\(formatter.string(from: referenceDate))"
    }
}
