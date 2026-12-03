import AppKit
import PDFKit

final class DocumentSearch: NSObject, PDFDocumentDelegate {
    private static let limit = 10_000
    private var document: PDFDocument
    private var request = UUID()
    private var acceptingMatches = false
    private var hasCompletedSearch = false
    private var matchesByPage: [Int: [Int]] = [:]
    private var restoredMatch: Int?

    private(set) var query = ""
    private(set) var matches: [PDFSelection] = []
    private(set) var index = 0
    private(set) var searching = false
    private(set) var truncated = false
    var didUpdate: ((PDFSelection?) -> Void)?

    init(document: PDFDocument) {
        self.document = document
        super.init()
        document.delegate = self
    }

    var status: String {
        if searching { return "Searching…" }
        if !hasCompletedSearch { return "" }
        if matches.isEmpty { return "No matches" }
        return "\(index + 1) / \(matches.count)\(truncated ? "+" : "") matches"
    }

    func replaceDocument(_ replacement: PDFDocument) {
        let resume = searching || hasCompletedSearch
        let previousIndex = index
        let previousQuery = query
        cancel()
        document.delegate = nil
        document = replacement
        replacement.delegate = self
        if resume {
            submit(previousQuery)
            restoredMatch = previousIndex
        }
    }

    func submit(_ text: String, restarting: Bool = false) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !restarting, query == self.query, searching || hasCompletedSearch {
            step(1)
            return
        }
        cancel()
        self.query = query
        searching = !query.isEmpty
        didUpdate?(nil)
        guard searching else { return }
        let request = self.request
        // PDFKit delivers find callbacks on the main run loop. Allow any
        // callbacks from the cancelled request to finish before starting again.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.request == request else { return }
            self.acceptingMatches = true
            self.document.beginFindString(query, withOptions: .caseInsensitive)
        }
    }

    func cancel() {
        request = UUID()
        acceptingMatches = false
        searching = false
        hasCompletedSearch = false
        matches.removeAll()
        matchesByPage.removeAll()
        index = 0
        truncated = false
        restoredMatch = nil
        if document.isFinding { document.cancelFindString() }
    }

    func cancelPendingSearch() {
        guard searching else { return }
        cancel()
        didUpdate?(nil)
    }

    func step(_ direction: Int) {
        guard !searching, !matches.isEmpty else { return }
        index = (index + direction + matches.count) % matches.count
        didUpdate?(matches[index])
    }

    func matchIndices(on pages: [PDFPage]) -> [Int] {
        Set(pages.flatMap { matchesByPage[document.index(for: $0)] ?? [] }).sorted()
    }

    func didMatchString(_ instance: PDFSelection) {
        guard acceptingMatches else { return }
        if matches.count < Self.limit {
            let index = matches.count
            for page in instance.pages {
                matchesByPage[document.index(for: page), default: []].append(index)
            }
            matches.append(instance)
        } else {
            truncated = true
            // Stop accepting callbacks before asking PDFKit to cancel.
            let request = self.request
            finish()
            if self.request == request, document.isFinding { document.cancelFindString() }
        }
    }

    func documentDidEndDocumentFind(_ notification: Notification) {
        guard acceptingMatches else { return }
        finish()
    }

    private func finish() {
        acceptingMatches = false
        searching = false
        hasCompletedSearch = true
        if let restoredMatch {
            index = min(restoredMatch, max(0, matches.count - 1))
            self.restoredMatch = nil
            didUpdate?(nil)
        } else {
            didUpdate?(matches.first)
        }
    }
}
