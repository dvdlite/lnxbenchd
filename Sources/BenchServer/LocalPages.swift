import BenchCore
import Foundation

/// Pages made as HTML files in a project's `.bench/artifacts`, sent whole
/// to a client that asks for one (the artifactPages feature). After
/// upstream's `ArtifactTabs.read` (Bench/Companion/ArtifactTabs.swift).
/// lnxbenchd has no browser tabs, so no project lists any as open
/// (`CompanionProject.artifactTabs`): the pages are reached from the
/// project's artifacts.
enum LocalPages {
    /// The biggest page sent. The connection takes 32 MB messages, and a
    /// page grows a little on the way.
    static let largest = 16 << 20

    /// Changes each time the file does: its modification time in
    /// milliseconds and its size, as upstream's.
    static func revision(modified: Date, size: Int) -> String {
        "\(Int(modified.timeIntervalSince1970 * 1000))-\(size)"
    }

    /// One of a project's pages, whole. Anything else on the host is
    /// answered as missing, as is a link in the folder that points out of it.
    static func read(_ url: String, inProject folder: URL, host: String) -> ArtifactPage {
        guard let page = URL(string: url).flatMap({ LocalArtifacts.page(at: $0, inProject: folder) }),
            let attributes = try? FileManager.default.attributesOfItem(atPath: page.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let modified = attributes[.modificationDate] as? Date, let size = (attributes[.size] as? NSNumber)?.intValue
        else {
            return ArtifactPage(url: url, revision: "", problem: "It's no longer on \(host).")
        }
        // From before the read: if the page changes meanwhile, it's asked for again.
        let revision = revision(modified: modified, size: size)
        guard size <= largest else {
            return ArtifactPage(url: url, revision: revision, problem: "It's too big to send here.")
        }
        guard let data = try? Data(contentsOf: page) else {
            return ArtifactPage(url: url, revision: revision, problem: "lnxbenchd couldn't read it on \(host).")
        }
        return ArtifactPage(url: url, revision: revision, html: String(decoding: data, as: UTF8.self))
    }
}
