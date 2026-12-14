import Foundation

/// A published work found in a bibliographic database.
struct WorkCandidate {
    let title: String
    let authors: [String]
    let year: Int?
    let url: String?
    let source: String
}

/// Serializes requests to one service and spaces them out to respect its rate limit.
actor RequestGate {
    private var last: Task<Void, Never>?
    private let spacing: Double

    init(spacing: Double) { self.spacing = spacing }

    func run<T>(_ op: @escaping () async throws -> T) async throws -> T {
        let previous = last
        let spacing = spacing
        let task = Task { () -> Result<T, Error> in
            await previous?.value
            let start = Date()
            let result: Result<T, Error>
            do { result = .success(try await op()) } catch { result = .failure(error) }
            let wait = spacing - Date().timeIntervalSince(start)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            return result
        }
        last = Task { _ = await task.value }
        return try await task.value.get()
    }
}

/// Looks references up in Crossref, arXiv and OpenAlex and judges whether they exist.
enum CitationChecker {
    static let openAlexKeyDefault = "OpenAlexAPIKey"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "QuickPDF/1.0 (macOS citation checker)"]
        return URLSession(configuration: config)
    }()
    private static let crossrefGate = RequestGate(spacing: 0.25)
    private static let arxivGate = RequestGate(spacing: 3.1)
    private static let openAlexGate = RequestGate(spacing: 0.15)
    private static let openAlexState = OpenAlexState()

    private actor OpenAlexState {
        var available = true
        func disable() { available = false }
    }

    struct HTTPError: Error { let status: Int }

    // MARK: Checking

    /// `arxivKnown` holds batch-fetched arXiv records; an ID mapped to nil was looked up and doesn't exist.
    static func check(_ ref: Reference, arxivKnown: [String: WorkCandidate?] = [:]) async -> CheckResult {
        var problems: [String] = []
        var best: CheckResult?

        if let doi = ref.doi {
            if let work = try? await crossrefWork(doi: doi) {
                if let r = evaluate([work], ref), r.verdict == .match {
                    return with(r, detail: "DOI resolves to this paper")
                }
                problems.append("DOI points to “\(work.title)”")
            } else if let exists = try? await doiExists(doi) {
                if exists {
                    best = CheckResult(verdict: .partial, detail: "DOI exists but has no metadata to compare", matchedURL: "https://doi.org/\(doi)")
                } else {
                    problems.append("DOI \(doi) does not exist")
                }
            }
        }

        if let id = ref.arxiv {
            var work: WorkCandidate?
            var looked = false
            if let known = arxivKnown[id] {
                work = known
                looked = true
            } else if let found = try? await arxivLookup([id]) {
                work = found[id]
                looked = true
            }
            if let work {
                if let r = evaluate([work], ref), r.verdict == .match {
                    return with(r, detail: problems.isEmpty ? "arXiv:\(id) matches" : "arXiv:\(id) matches, but " + problems.joined(separator: "; "))
                }
                problems.append("arXiv:\(id) is “\(work.title)”")
            } else if looked {
                problems.append("arXiv:\(id) does not exist")
            }
        }

        let searches: [() async throws -> [WorkCandidate]] = [
            { try await crossrefSearch(ref.text) },
            { try await openAlexSearch(ref.title) },
            { try await arxivSearch(ref.title) },
        ]
        var anySucceeded = false
        for search in searches {
            guard let found = try? await search() else { continue }
            anySucceeded = true
            guard let r = evaluate(found, ref) else { continue }
            if r.verdict == .match {
                if problems.isEmpty { return r }
                return CheckResult(verdict: .partial, detail: "Paper exists, but " + problems.joined(separator: "; "),
                                   matchedTitle: r.matchedTitle, matchedYear: r.matchedYear, matchedURL: r.matchedURL)
            }
            if best == nil { best = r }
        }

        if let best {
            let extra = problems.isEmpty ? "" : " (" + problems.joined(separator: "; ") + ")"
            return with(best, detail: best.detail + extra)
        }
        if !anySucceeded && problems.isEmpty {
            return CheckResult(verdict: .failed, detail: "Lookup failed (offline or rate limited)")
        }
        let why = problems.isEmpty ? "" : ": " + problems.joined(separator: "; ")
        return CheckResult(verdict: .noMatch, detail: "No matching paper found" + why)
    }

    private static func with(_ r: CheckResult, detail: String) -> CheckResult {
        var r = r
        r.detail = detail
        return r
    }

    // MARK: Scoring

    private static let stopwords: Set<String> = ["a", "an", "the", "of", "for", "and", "in", "on", "with", "to", "from", "by",
                                                 "via", "at", "is", "are", "as", "its", "into", "using", "towards", "toward", "or"]

    static func tokens(_ s: String) -> [String] {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 && !stopwords.contains($0) }
    }

    private static func lcs(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var cur = [Int](repeating: 0, count: b.count + 1)
            for (j, y) in b.enumerated() { cur[j + 1] = x == y ? prev[j] + 1 : max(prev[j + 1], cur[j]) }
            prev = cur
        }
        return prev[b.count]
    }

    /// Best candidate: title must appear (in order) in the reference; authors or year must agree too.
    static func evaluate(_ candidates: [WorkCandidate], _ ref: Reference) -> CheckResult? {
        let refTokens = tokens(ref.text)
        let refSet = Set(refTokens)
        let guessed = Set(tokens(ref.title))
        var best: (score: Double, result: CheckResult)?
        for c in candidates {
            let ct = tokens(c.title)
            guard !ct.isEmpty else { continue }
            var titleScore = Double(lcs(ct, refTokens)) / Double(ct.count)
            // A shorter real title inside a longer cited one ("Speech recognition") isn't a match.
            if guessed.count >= 3 || ct.count <= 3, !guessed.isEmpty {
                let coverage = Double(guessed.intersection(ct).count) / Double(guessed.count)
                titleScore = min(titleScore, coverage / 0.8)
            }
            let surnames = c.authors.prefix(5).compactMap { tokens($0).last }
            let authorOK = surnames.contains { refSet.contains($0) }
            let yearOK = c.year != nil && ref.year != nil && abs(c.year! - ref.year!) <= 1
            let yearText = c.year.map { " (\($0))" } ?? ""

            let result: CheckResult
            let rank: Double
            if titleScore >= 0.85 && (authorOK || yearOK) {
                result = CheckResult(verdict: .match, detail: "Found in \(c.source)", matchedTitle: c.title, matchedYear: c.year, matchedURL: c.url)
                rank = 2 + titleScore
            } else if titleScore >= 0.85 {
                result = CheckResult(verdict: .partial, detail: "Title found in \(c.source), but authors and year differ",
                                     matchedTitle: c.title, matchedYear: c.year, matchedURL: c.url)
                rank = 1 + titleScore
            } else if titleScore >= 0.65 && (authorOK || yearOK) {
                result = CheckResult(verdict: .partial, detail: "Similar title in \(c.source): “\(c.title)”\(yearText)",
                                     matchedTitle: c.title, matchedYear: c.year, matchedURL: c.url)
                rank = titleScore
            } else {
                continue
            }
            if best == nil || rank > best!.score { best = (rank, result) }
        }
        return best?.result
    }

    // MARK: Services

    private static func getJSON(_ url: URL) async throws -> Any {
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw HTTPError(status: status) }
        return try JSONSerialization.jsonObject(with: data)
    }

    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    private static func crossrefCandidate(_ item: [String: Any]) -> WorkCandidate? {
        guard let title = (item["title"] as? [String])?.first else { return nil }
        let authors = (item["author"] as? [[String: Any]] ?? []).compactMap { ($0["family"] ?? $0["name"]) as? String }
        let parts = (item["issued"] as? [String: Any])?["date-parts"] as? [[Any]]
        let year = (parts?.first?.first as? NSNumber)?.intValue
        let doi = item["DOI"] as? String
        return WorkCandidate(title: title, authors: authors, year: year, url: doi.map { "https://doi.org/\($0)" }, source: "Crossref")
    }

    static func crossrefWork(doi: String) async throws -> WorkCandidate? {
        let url = URL(string: "https://api.crossref.org/works/\(encode(doi))")!
        do {
            let json = try await crossrefGate.run { try await getJSON(url) }
            return ((json as? [String: Any])?["message"] as? [String: Any]).flatMap(crossrefCandidate)
        } catch let e as HTTPError where e.status == 404 {
            return nil
        }
    }

    static func doiExists(_ doi: String) async throws -> Bool {
        let url = URL(string: "https://doi.org/api/handles/\(encode(doi))")!
        let (_, response) = try await session.data(from: url)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return true
        case 404: return false
        case let s: throw HTTPError(status: s ?? 0)
        }
    }

    static func crossrefSearch(_ text: String) async throws -> [WorkCandidate] {
        let q = encode(String(text.prefix(400)))
        let url = URL(string: "https://api.crossref.org/works?query.bibliographic=\(q)&rows=5&select=DOI,title,author,issued")!
        let json = try await crossrefGate.run { try await getJSON(url) }
        let items = ((json as? [String: Any])?["message"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        return items.compactMap(crossrefCandidate)
    }

    static func openAlexSearch(_ title: String) async throws -> [WorkCandidate] {
        guard await openAlexState.available else { throw HTTPError(status: 0) }
        var query = "https://api.openalex.org/works?search=\(encode(String(title.prefix(200))))&per-page=5&select=id,display_name,publication_year,authorships,doi"
        if let key = UserDefaults.standard.string(forKey: openAlexKeyDefault), !key.isEmpty { query += "&api_key=\(encode(key))" }
        do {
            let json = try await openAlexGate.run { try await getJSON(URL(string: query)!) }
            let results = (json as? [String: Any])?["results"] as? [[String: Any]] ?? []
            return results.compactMap { r in
                guard let title = r["display_name"] as? String else { return nil }
                let authors = (r["authorships"] as? [[String: Any]] ?? []).compactMap { ($0["author"] as? [String: Any])?["display_name"] as? String }
                return WorkCandidate(title: title, authors: authors, year: r["publication_year"] as? Int,
                                     url: (r["doi"] as? String) ?? (r["id"] as? String), source: "OpenAlex")
            }
        } catch let e as HTTPError where [401, 402, 403, 429].contains(e.status) {
            await openAlexState.disable()
            throw e
        }
    }

    private static func arxivEntries(_ data: Data) throws -> [WorkCandidate] {
        let xml = try XMLDocument(data: data)
        return try xml.nodes(forXPath: "//*[local-name()='entry']").compactMap { entry in
            func text(_ name: String) -> String? {
                (try? entry.nodes(forXPath: "*[local-name()='\(name)']"))?.first?.stringValue?
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            guard let title = text("title"), let id = text("id"), id.contains("/abs/") else { return nil }
            let authors = (try? entry.nodes(forXPath: "*[local-name()='author']/*[local-name()='name']"))?.compactMap(\.stringValue) ?? []
            let year = text("published").flatMap { Int($0.prefix(4)) }
            return WorkCandidate(title: title, authors: authors, year: year, url: id.replacingOccurrences(of: "http://", with: "https://"), source: "arXiv")
        }
    }

    private static func arxivID(fromURL url: String) -> String {
        let id = url.components(separatedBy: "/abs/").last ?? url
        return id.replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression)
    }

    /// Batch lookup; IDs missing from the result don't exist.
    static func arxivLookup(_ ids: [String]) async throws -> [String: WorkCandidate] {
        var out: [String: WorkCandidate] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 50).map({ Array(ids[$0..<min($0 + 50, ids.count)]) }) {
            let url = URL(string: "https://export.arxiv.org/api/query?id_list=\(chunk.joined(separator: ","))&max_results=\(chunk.count)")!
            let data = try await arxivGate.run { () -> Data in
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HTTPError(status: (response as? HTTPURLResponse)?.statusCode ?? 0) }
                return data
            }
            for work in try arxivEntries(data) { out[arxivID(fromURL: work.url ?? "")] = work }
        }
        return out
    }

    static func arxivSearch(_ title: String) async throws -> [WorkCandidate] {
        let words = tokens(title).prefix(7)
        guard words.count >= 2 else { return [] }
        let q = words.map { "ti:\($0)" }.joined(separator: " AND ")
        let url = URL(string: "https://export.arxiv.org/api/query?search_query=\(encode(q))&max_results=5")!
        let data = try await arxivGate.run { () -> Data in
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HTTPError(status: (response as? HTTPURLResponse)?.statusCode ?? 0) }
            return data
        }
        return try arxivEntries(data)
    }
}
