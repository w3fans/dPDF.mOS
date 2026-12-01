import Foundation

extension PageAssembly {
    private struct BookmarkTarget {
        let route: [Int]
        let title: String
        var destination: [Any]
    }

    private struct LinkTarget {
        let page: Int
        let link: Int
        let rectangle: NSArray
        let destination: [Any]
    }

    private struct DocumentMetadata {
        let pages: [[String: Any]]
        let outlines: [[String: Any]]
        let objects: [String: Any]

        init(from input: URL, into output: URL, tool: URL) throws {
            guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw PageEditError.assemblyFailed }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            try PageAssembly.run(tool, arguments: ["--json", "--json-stream-data=none", input.path], stdout: handle)
            let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...64 * 1024 * 1024).contains(size),
                  let json = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any],
                  let pages = json["pages"] as? [[String: Any]],
                  let outlines = json["outlines"] as? [[String: Any]],
                  let qpdf = json["qpdf"] as? [[String: Any]], qpdf.count == 2 else {
                throw PageEditError.assemblyFailed
            }
            self.pages = pages
            self.outlines = outlines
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

        func links(on page: Int) throws -> [(reference: String, dictionary: [String: Any])] {
            guard pages.indices.contains(page), let reference = pages[page]["object"] as? String,
                  let dictionary = try object(reference) as? [String: Any] else { throw PageEditError.assemblyFailed }
            guard let entries = dictionary["/Annots"] else { return [] }
            guard let annotations = try resolveReferences(entries) as? [Any] else { throw PageEditError.assemblyFailed }
            return try annotations.compactMap { annotation in
                guard let dictionary = try resolveReferences(annotation) as? [String: Any],
                      dictionary["/Subtype"] as? String == "/Link",
                      let reference = annotation as? String else { return nil }
                return (reference, dictionary)
            }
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

        func linkTargets(for replacement: Int) throws -> [LinkTarget] {
            guard pages.indices.contains(replacement), let pageReference = pages[replacement]["object"] as? String else {
                throw PageEditError.assemblyFailed
            }
            var targets: [LinkTarget] = []
            for page in pages.indices where page != replacement {
                for (index, link) in try links(on: page).enumerated() {
                    guard let destination = try destination(in: link.dictionary),
                          destination.first as? String == pageReference else { continue }
                    guard let rectangle = link.dictionary["/Rect"] as? NSArray else { throw PageEditError.assemblyFailed }
                    targets.append(LinkTarget(page: page, link: index, rectangle: rectangle,
                                              destination: try normalized(destination)))
                }
            }
            return targets
        }

        func normalized(_ dest: [Any]) throws -> [Any] {
            guard (2...6).contains(dest.count) else { throw PageEditError.assemblyFailed }
            let coordinates = try dest.dropFirst().map {
                let value = try resolveReferences($0)
                guard value is NSNull || value is NSNumber || (value as? String)?.hasPrefix("/") == true else {
                    throw PageEditError.assemblyFailed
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

        func targets(for page: Int) throws -> [BookmarkTarget] {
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

    static func restoreNavigationTargets(from primary: URL, in assembled: URL, page: Int, temporary: URL, tool: URL) throws -> URL {
        let original = try DocumentMetadata(from: primary, into: temporary.appendingPathComponent("source-metadata.json"), tool: tool)
        let targets = try original.targets(for: page)
        let links = try original.linkTargets(for: page)
        guard !targets.isEmpty || !links.isEmpty else { return assembled }
        let edited = try DocumentMetadata(from: assembled, into: temporary.appendingPathComponent("result-metadata.json"), tool: tool)
        guard edited.pages.indices.contains(page), let ref = edited.pages[page]["object"] as? String else {
            throw PageEditError.assemblyFailed
        }
        var changes: [String: Any] = [:]
        for target in targets {
            let node = try edited.outline(at: target.route)
            guard node["title"] as? String == target.title, let object = node["object"] as? String,
                  let dictionary = try edited.object(object) as? [String: Any] else { throw PageEditError.assemblyFailed }
            changes["obj:" + object] = ["value": try edited.relink(dictionary, to: [ref as Any] + target.destination.dropFirst())]
        }
        for target in links {
            let annotations = try edited.links(on: target.page)
            guard annotations.indices.contains(target.link) else { throw PageEditError.assemblyFailed }
            let link = annotations[target.link]
            guard link.dictionary["/Rect"] as? NSArray == target.rectangle else { throw PageEditError.assemblyFailed }
            changes["obj:" + link.reference] = [
                "value": try edited.relink(link.dictionary, to: [ref as Any] + target.destination.dropFirst())
            ]
        }
        let patch = temporary.appendingPathComponent("bookmark-update.json")
        let patched = temporary.appendingPathComponent("bookmarked.pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], changes]]).write(to: patch)
        try run(tool, arguments: [assembled.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                  "--object-streams=preserve", patched.path])
        let verified = try DocumentMetadata(from: patched, into: temporary.appendingPathComponent("verified-bookmarks.json"), tool: tool)
        for target in targets {
            let node = try verified.outline(at: target.route)
            guard node["title"] as? String == target.title, node["destpageposfrom1"] as? Int == page + 1 else {
                throw PageEditError.assemblyFailed
            }
        }
        guard verified.pages.indices.contains(page), let finalReference = verified.pages[page]["object"] as? String else {
            throw PageEditError.assemblyFailed
        }
        for target in links {
            let annotations = try verified.links(on: target.page)
            guard annotations.indices.contains(target.link),
                  try verified.destination(in: annotations[target.link].dictionary)?.first as? String == finalReference else {
                throw PageEditError.assemblyFailed
            }
        }
        return patched
    }
}
