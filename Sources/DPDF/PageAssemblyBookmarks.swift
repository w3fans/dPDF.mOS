import CoreFoundation
import Foundation
import PDFKit

extension PageAssembly {
    fileprivate struct BookmarkTarget {
        let route: [Int]
        let title: String
        var destination: [Any]
    }

    fileprivate struct LinkTarget {
        let page: Int
        let annotation: Int
        let rectangle: NSArray
        let destination: [Any]
    }

    fileprivate struct NamedTarget: Hashable {
        let name: String
        let legacy: Bool
    }

    struct DocumentMetadata {
        let pages: [[String: Any]]
        private let outlines: [[String: Any]]
        let header: [String: Any]
        let objects: [String: Any]

        init(from input: URL, into output: URL, tool: URL, includeStreams: Bool = false,
             execution: PrintExecution? = nil) throws {
            guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw PageEditError.assemblyFailed }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let streams = includeStreams ? ["--json-stream-data=inline", "--decode-level=none"] : ["--json-stream-data=none"]
            try PageAssembly.run(tool, arguments: ["--json"] + streams + [input.path], stdout: handle,
                                 execution: execution)
            let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let maximumSize = (includeStreams ? 192 : 64) * 1024 * 1024
            guard (1...maximumSize).contains(size),
                  let json = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any],
                  let pages = json["pages"] as? [[String: Any]],
                  let outlines = json["outlines"] as? [[String: Any]],
                  let qpdf = json["qpdf"] as? [[String: Any]], qpdf.count == 2 else {
                throw PageEditError.assemblyFailed
            }
            self.pages = pages
            self.outlines = outlines
            header = qpdf[0]
            objects = qpdf[1]
        }

        func object(_ reference: String) throws -> Any {
            guard let record = objects["obj:" + reference] as? [String: Any], let value = record["value"] else {
                throw PageEditError.assemblyFailed
            }
            return value
        }

        func resolveReferences(_ value: Any) throws -> Any {
            var resolved = value
            for _ in 0..<16 {
                guard let reference = resolved as? String, reference.hasSuffix(" R") else { return resolved }
                resolved = try object(reference)
            }
            throw PageEditError.assemblyFailed
        }

        func outline(at route: [Int]) throws -> [String: Any] {
            var candidates = outlines
            var result: [String: Any] = [:]
            for index in route {
                guard candidates.indices.contains(index) else { throw PageEditError.assemblyFailed }
                result = candidates[index]
                candidates = result["kids"] as? [[String: Any]] ?? []
            }
            return result
        }

        func annotationEntries(on page: Int) throws -> [Any] {
            guard pages.indices.contains(page), let reference = pages[page]["object"] as? String,
                  let dictionary = try object(reference) as? [String: Any] else { throw PageEditError.assemblyFailed }
            guard let entries = dictionary["/Annots"] else { return [] }
            let resolved = try resolveReferences(entries)
            if resolved is NSNull { return [] }
            guard let annotations = resolved as? [Any] else { throw PageEditError.assemblyFailed }
            return annotations
        }

        func link(_ entry: Any) throws -> [String: Any]? {
            guard let dictionary = try resolveReferences(entry) as? [String: Any],
                  dictionary["/Subtype"] as? String == "/Link" else { return nil }
            return dictionary
        }

        func destination(in dictionary: [String: Any]) throws -> [Any]? {
            if let action = dictionary["/A"],
               let resolved = try resolveReferences(action) as? [String: Any], resolved["/S"] as? String == "/GoTo",
               let destination = resolved["/D"] {
                return try resolveReferences(destination) as? [Any]
            }
            guard let destination = dictionary["/Dest"] else { return nil }
            return try resolveReferences(destination) as? [Any]
        }

        fileprivate func linkTargets(for replacement: Int) throws -> [LinkTarget] {
            guard pages.indices.contains(replacement), let pageReference = pages[replacement]["object"] as? String else {
                throw PageEditError.assemblyFailed
            }
            var targets: [LinkTarget] = []
            for page in pages.indices where page != replacement {
                for (index, entry) in try annotationEntries(on: page).enumerated() {
                    guard let link = try link(entry), let destination = try destination(in: link),
                          destination.first as? String == pageReference else { continue }
                    guard let rectangle = link["/Rect"] as? NSArray else { throw PageEditError.assemblyFailed }
                    targets.append(LinkTarget(page: page, annotation: index, rectangle: rectangle,
                                              destination: try normalized(destination)))
                }
            }
            return targets
        }

        func normalized(_ dest: [Any]) throws -> [Any] {
            guard (2...6).contains(dest.count) else { throw PageEditError.invalidBookmarkCoordinate }
            let coordinates = try dest.dropFirst().map {
                let value = try resolveReferences($0)
                let numeric = (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false
                guard value is NSNull || numeric || (value as? String)?.hasPrefix("/") == true else {
                    throw PageEditError.invalidBookmarkCoordinate
                }
                return value
            }
            return [dest[0]] + coordinates
        }

        func relink(_ dictionary: [String: Any], to destination: [Any]) throws -> [String: Any] {
            var updated = dictionary
            if let original = dictionary["/A"] {
                guard var action = try resolveReferences(original) as? [String: Any],
                      action["/S"] as? String == "/GoTo" else { throw PageEditError.assemblyFailed }
                action["/D"] = destination
                updated["/A"] = action
                updated.removeValue(forKey: "/Dest")
            } else {
                updated["/Dest"] = destination
            }
            return updated
        }

        fileprivate func namedDestinations(replacing replacements: [NamedTarget: [Any]] = [:]) throws
            -> (destinations: [NamedTarget: [Any]], changes: [String: Any]) {
            var destinations: [NamedTarget: [Any]] = [:]
            var changes: [String: Any] = [:]
            guard let trailer = objects["trailer"] as? [String: Any],
                  let trailerValue = trailer["value"] as? [String: Any], let root = trailerValue["/Root"] else {
                throw PageEditError.assemblyFailed
            }

            func editDictionary(_ value: Any, updating update: (inout [String: Any]) throws -> Bool)
                throws -> (value: Any, changed: Bool) {
                guard var dictionary = try resolveReferences(value) as? [String: Any],
                      try update(&dictionary) else { return (value, false) }
                if let reference = value as? String, reference.hasSuffix(" R") {
                    changes["obj:" + reference] = ["value": dictionary]
                    return (value, false)
                }
                return (dictionary, true)
            }

            func visitValue(_ value: Any, key: NamedTarget) throws -> (value: Any, changed: Bool) {
                let resolved = try resolveReferences(value)
                let dictionary = resolved as? [String: Any]
                let destination = try resolveReferences(dictionary?["/D"] ?? resolved) as? [Any]
                guard let destination else { return (value, false) }
                guard destinations.updateValue(destination, forKey: key) == nil else { throw PageEditError.assemblyFailed }
                guard let replacement = replacements[key] else { return (value, false) }
                if dictionary != nil {
                    return try editDictionary(value) { $0["/D"] = replacement; return true }
                }
                if let reference = value as? String, reference.hasSuffix(" R") {
                    changes["obj:" + reference] = ["value": replacement]
                    return (value, false)
                }
                return (replacement, true)
            }

            var nodes = 0
            func visitTree(_ tree: Any, depth: Int) throws -> (value: Any, changed: Bool) {
                nodes += 1
                guard depth < 64, nodes <= 10_000 else { throw PageEditError.assemblyFailed }
                return try editDictionary(tree) { dictionary in
                    var changed = false
                    if let original = dictionary["/Names"],
                       var pairs = try resolveReferences(original) as? [Any], pairs.count.isMultiple(of: 2) {
                        var updated = false
                        for index in stride(from: 0, to: pairs.count, by: 2) {
                            guard let name = pairs[index] as? String else { throw PageEditError.assemblyFailed }
                            let result = try visitValue(pairs[index + 1], key: NamedTarget(name: name, legacy: false))
                            if result.changed {
                                pairs[index + 1] = result.value
                                updated = true
                            }
                        }
                        if updated {
                            dictionary["/Names"] = pairs
                            changed = true
                        }
                    }
                    if let original = dictionary["/Kids"], var kids = try resolveReferences(original) as? [Any] {
                        var updated = false
                        for index in kids.indices {
                            let result = try visitTree(kids[index], depth: depth + 1)
                            if result.changed {
                                kids[index] = result.value
                                updated = true
                            }
                        }
                        if updated {
                            dictionary["/Kids"] = kids
                            changed = true
                        }
                    }
                    return changed
                }
            }

            _ = try editDictionary(root) { dictionary in
                var changed = false
                if let legacy = dictionary["/Dests"] {
                    let result = try editDictionary(legacy) { entries in
                        var updated = false
                        for (name, value) in entries {
                            let result = try visitValue(value, key: NamedTarget(name: name, legacy: true))
                            if result.changed {
                                entries[name] = result.value
                                updated = true
                            }
                        }
                        return updated
                    }
                    if result.changed {
                        dictionary["/Dests"] = result.value
                        changed = true
                    }
                }
                if let names = dictionary["/Names"] {
                    let result = try editDictionary(names) { tree in
                        guard let dests = tree["/Dests"] else { return false }
                        let updated = try visitTree(dests, depth: 0)
                        if updated.changed { tree["/Dests"] = updated.value }
                        return updated.changed
                    }
                    if result.changed {
                        dictionary["/Names"] = result.value
                        changed = true
                    }
                }
                return changed
            }
            return (destinations, changes)
        }

        fileprivate func targets(for page: Int) throws -> [BookmarkTarget] {
            var targets: [BookmarkTarget] = []
            var count = 0
            func visit(_ nodes: [[String: Any]], route: [Int]) throws {
                guard route.count < 64 else { throw PageEditError.assemblyFailed }
                for (index, node) in nodes.enumerated() {
                    count += 1
                    guard count <= 10_000 else { throw PageEditError.assemblyFailed }
                    let path = route + [index]
                    if node["destpageposfrom1"] as? Int == page + 1 {
                        guard let title = node["title"] as? String, let dest = node["dest"] as? [Any] else {
                            throw PageEditError.assemblyFailed
                        }
                        targets.append(BookmarkTarget(route: path, title: title, destination: try normalized(dest)))
                    }
                    if let kids = node["kids"] as? [[String: Any]], !kids.isEmpty { try visit(kids, route: path) }
                }
            }
            try visit(outlines, route: [])
            return targets
        }
    }

    static func restoreReplacementMetadata(from primary: URL, in assembled: URL, page: Int, unit: CGFloat,
                                           temporary: URL, tool: URL, execution: PrintExecution?) throws -> URL {
        let original = try DocumentMetadata(from: primary, into: temporary.appendingPathComponent("source-metadata.json"), tool: tool, execution: execution)
        let targets = try original.targets(for: page)
        let links = try original.linkTargets(for: page)
        guard original.pages.indices.contains(page), let originalPage = original.pages[page]["object"] as? String else {
            throw PageEditError.assemblyFailed
        }
        let named = try original.namedDestinations().destinations.filter { $0.value.first as? String == originalPage }
        guard unit != 1 || !targets.isEmpty || !links.isEmpty || !named.isEmpty else { return assembled }
        let edited = try DocumentMetadata(from: assembled, into: temporary.appendingPathComponent("result-metadata.json"), tool: tool, execution: execution)
        guard edited.pages.indices.contains(page), let ref = edited.pages[page]["object"] as? String else {
            throw PageEditError.assemblyFailed
        }
        let namedReplacements = try named.mapValues { [ref as Any] + (try original.normalized($0)).dropFirst() }
        var changes = try edited.namedDestinations(replacing: namedReplacements).changes
        if unit != 1 {
            guard var replacement = try edited.object(ref) as? [String: Any] else { throw PageEditError.assemblyFailed }
            replacement["/UserUnit"] = unit
            changes["obj:" + ref] = ["value": replacement]
        }
        for target in targets {
            let node = try edited.outline(at: target.route)
            guard node["title"] as? String == target.title, let object = node["object"] as? String,
                  let dictionary = try edited.object(object) as? [String: Any] else { throw PageEditError.assemblyFailed }
            changes["obj:" + object] = ["value": try edited.relink(dictionary, to: [ref as Any] + target.destination.dropFirst())]
        }
        let linksByPage = Dictionary(grouping: links, by: \.page)
        for (pageIndex, targets) in linksByPage {
            var annotations = try edited.annotationEntries(on: pageIndex)
            var changedInlineLink = false
            for target in targets {
                guard annotations.indices.contains(target.annotation) else { throw PageEditError.assemblyFailed }
                let entry = annotations[target.annotation]
                guard let link = try edited.link(entry), link["/Rect"] as? NSArray == target.rectangle
                else { throw PageEditError.assemblyFailed }
                let updated = try edited.relink(link, to: [ref as Any] + target.destination.dropFirst())
                if let reference = entry as? String {
                    changes["obj:" + reference] = ["value": updated]
                } else {
                    annotations[target.annotation] = updated
                    changedInlineLink = true
                }
            }
            if changedInlineLink {
                guard let reference = edited.pages[pageIndex]["object"] as? String,
                      var page = try edited.object(reference) as? [String: Any] else { throw PageEditError.assemblyFailed }
                page["/Annots"] = annotations
                changes["obj:" + reference] = ["value": page]
            }
        }
        let patch = temporary.appendingPathComponent("bookmark-update.json")
        let patched = temporary.appendingPathComponent("bookmarked.pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], changes]]).write(to: patch)
        var arguments = [assembled.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                         "--object-streams=preserve"]
        if unit != 1 { arguments.append("--min-version=1.6") }
        try run(tool, arguments: arguments + [patched.path], execution: execution)
        let verified = try DocumentMetadata(from: patched, into: temporary.appendingPathComponent("verified-bookmarks.json"), tool: tool, execution: execution)
        for target in targets {
            let node = try verified.outline(at: target.route)
            guard node["title"] as? String == target.title, node["destpageposfrom1"] as? Int == page + 1 else {
                throw PageEditError.assemblyFailed
            }
        }
        guard verified.pages.indices.contains(page), let finalReference = verified.pages[page]["object"] as? String else {
            throw PageEditError.assemblyFailed
        }
        if unit != 1 {
            guard let replacement = try verified.object(finalReference) as? [String: Any],
                  replacement["/UserUnit"] as? Double == Double(unit) else { throw PageEditError.assemblyFailed }
        }
        for (pageIndex, targets) in linksByPage {
            let annotations = try verified.annotationEntries(on: pageIndex)
            for target in targets {
                guard annotations.indices.contains(target.annotation),
                      let link = try verified.link(annotations[target.annotation]),
                      try verified.destination(in: link)?.first as? String == finalReference else {
                    throw PageEditError.assemblyFailed
                }
            }
        }
        let finalDestinations = try verified.namedDestinations().destinations
        for key in named.keys {
            guard finalDestinations[key]?.first as? String == finalReference else { throw PageEditError.assemblyFailed }
        }
        return patched
    }

    static func restoreCopiedAnnotationThreads(from sources: [URL], copiedThreads: Set<Int>, selections: [Selection],
                                               in assembled: URL, temporary: URL, tool: URL, execution: PrintExecution?) throws -> URL {
        let output = try DocumentMetadata(from: assembled, into: temporary.appendingPathComponent("assembled-annots.json"),
                                          tool: tool, execution: execution)
        var changes: [String: [String: [String: Any]]] = [:]
        var outputPage = 0
        for selection in selections {
            defer { outputPage += selection.pages.count }
            guard copiedThreads.contains(selection.source) else { continue }
            let source = try DocumentMetadata(from: sources[selection.source],
                                              into: temporary.appendingPathComponent("source-\(selection.source)-annots.json"),
                                              tool: tool, execution: execution)
            // qpdf may copy a linked annotation separately from its copy in /Annots.
            var imported: [String: [String]] = [:]
            for (offset, page) in selection.pages.enumerated() {
                let before = try source.annotationEntries(on: page)
                let after = try output.annotationEntries(on: outputPage + offset)
                guard before.count == after.count else { throw PageEditError.reviewMetadata }
                for (original, copy) in zip(before, after) {
                    if let original = original as? String, let copy = copy as? String {
                        imported[original, default: []].append(copy)
                    }
                }
            }
            for (original, copies) in imported {
                guard let annotation = try source.object(original) as? [String: Any],
                      let subtype = annotation["/Subtype"] as? String else { throw PageEditError.reviewMetadata }
                let keys = subtype == "/Popup" ? ["/Parent"] : ["/IRT", "/Popup"]
                for (occurrence, copy) in copies.enumerated() {
                    guard var importedAnnotation = try output.object(copy) as? [String: Any],
                          subtype == importedAnnotation["/Subtype"] as? String else { throw PageEditError.reviewMetadata }
                    var changed = false
                    for key in keys {
                        guard let target = annotation[key] as? String, let targets = imported[target] else { continue }
                        let importedTarget = targets[min(occurrence, targets.count - 1)]
                        guard importedAnnotation[key] as? String != importedTarget else { continue }
                        importedAnnotation[key] = importedTarget
                        changed = true
                    }
                    if changed { changes["obj:" + copy] = ["value": importedAnnotation] }
                }
            }
        }
        guard !changes.isEmpty else { return assembled }
        let patch = temporary.appendingPathComponent("copied-threads-update.json")
        let patched = temporary.appendingPathComponent("copied-threads.pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], changes]]).write(to: patch)
        try run(tool, arguments: [assembled.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                  "--object-streams=preserve", patched.path], execution: execution)
        return patched
    }

    static func renameReviewAnnotations(in donor: URL, document: PDFDocument, prefix: String,
                                        index: Int, temporary: URL, tool: URL, execution: PrintExecution?) throws -> URL {
        let owned = try ReviewAnnotationGraph.owned(in: document) { $0.hasPrefix(prefix) }
        guard !owned.isEmpty else { return donor }
        let replacement = "dpdf-review:" + UUID().uuidString.lowercased() + ":"
        let structure = try DocumentMetadata(from: donor,
                                             into: temporary.appendingPathComponent("donor-\(index)-structure.json"), tool: tool, execution: execution)
        let names = Set(owned.map(\.owner))
        var changes: [String: [String: [String: Any]]] = [:]
        for (reference, entry) in structure.objects where reference.hasPrefix("obj:") {
            guard let object = entry as? [String: Any], var annotation = object["value"] as? [String: Any],
                  annotation["/Subtype"] is String, let value = annotation["/NM"],
                  let name = try structure.resolveReferences(value) as? String, name.hasPrefix("u:"),
                  names.contains(String(name.dropFirst(2))) else { continue }
            annotation["/NM"] = "u:" + replacement + name.dropFirst(2 + prefix.count)
            changes[reference] = ["value": annotation]
        }
        guard changes.count == names.count else { throw PageEditError.reviewMetadata }
        let patch = temporary.appendingPathComponent("donor-\(index)-update.json")
        let patched = temporary.appendingPathComponent("donor-\(index)-renamed.pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], changes]]).write(to: patch)
        try run(tool, arguments: [donor.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                  "--object-streams=preserve", patched.path], execution: execution)
        guard let reopened = PDFDocument(url: patched),
              try ReviewAnnotationGraph.owned(in: reopened, matching: { $0.hasPrefix(prefix) }).isEmpty else {
            throw PageEditError.reviewMetadata
        }
        let renamed = try ReviewAnnotationGraph.owned(in: reopened) { $0.hasPrefix(replacement) }
        guard renamed.count == owned.count, zip(owned, renamed).allSatisfy({ original, updated in
            updated.owner == replacement + original.owner.dropFirst(prefix.count)
                && document.index(for: original.page) == reopened.index(for: updated.page)
                && original.annotation.type == updated.annotation.type
                && original.annotation.contents == updated.annotation.contents
                && original.rectangle == updated.rectangle
        }) else { throw PageEditError.reviewMetadata }
        return patched
    }

    static func restoreReviewMetadata(from original: PDFDocument, review: ReviewRevisions, pageOrder: [Int?],
                                      in assembled: URL, temporary: URL, tool: URL, execution: PrintExecution?) throws -> URL {
        guard let document = PDFDocument(url: assembled) else { throw PageEditError.assemblyFailed }
        let bytes = try review.reconciledPageAssembly(from: original, to: document, pageOrder: pageOrder)
        let structure = try DocumentMetadata(from: assembled, into: temporary.appendingPathComponent("review-structure.json"),
                                             tool: tool, execution: execution)
        guard let trailer = structure.objects["trailer"] as? [String: Any],
              let value = trailer["value"] as? [String: Any], let root = value["/Root"] as? String,
              var catalog = try structure.object(root) as? [String: Any], catalog["/dPDFReview"] != nil else {
            throw ReviewError.outputUnavailable
        }
        catalog["/dPDFReview"] = "u:" + String(decoding: bytes, as: UTF8.self)
        let changes = ["obj:" + root: ["value": catalog]]
        let patch = temporary.appendingPathComponent("review-update.json")
        let patched = temporary.appendingPathComponent("reviewed.pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], changes]]).write(to: patch)
        try run(tool, arguments: [assembled.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                  "--object-streams=preserve", patched.path], execution: execution)
        guard let reopened = PDFDocument(url: patched), let catalog = reopened.documentRef?.catalog else {
            throw ReviewError.outputUnavailable
        }
        var stored: CGPDFStringRef?
        guard CGPDFDictionaryGetString(catalog, "dPDFReview", &stored), let stored,
              let text = CGPDFStringCopyTextString(stored) as String?, Data(text.utf8) == bytes,
              try review.reconciledPageAssembly(from: original, to: reopened, pageOrder: pageOrder) == bytes else {
            throw ReviewError.outputUnavailable
        }
        return patched
    }
}
