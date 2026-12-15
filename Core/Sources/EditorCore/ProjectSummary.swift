import Foundation

/// What the projects list shows of one project, without reading the whole project. Saved as `summary.json` beside
/// `project.json` each time the project is saved (`SummaryFile`); projects saved before that have none, and their
/// summary is made from the project itself (`init(project:created:modified:)`).
public struct ProjectSummary: Identifiable, Hashable, Codable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var id: UUID
    public var name: String
    public var created: Date
    /// When the project was last saved.
    public var modified: Date
    public var duration: Time
    /// Size and frame rate.
    public var settings: ProjectSettings
    /// Clips on every track, titles included.
    public var clipCount: Int
    /// The `format` of the project file it describes: a project saved by a newer app is not listed.
    public var projectFormat: Int
    /// The project's picture (`thumbnail.jpg` in its folder), when there is one. Filled in by the app's store, never
    /// saved: the folder's place on the device can change between launches.
    public var thumbnailURL: URL?
    /// When that picture was made, so a list notices a new one at the same place. Not saved either.
    public var thumbnailDate: Date?

    public init(project: Project, created: Date, modified: Date, thumbnailURL: URL? = nil, thumbnailDate: Date? = nil) {
        format = ProjectSummary.currentFormat
        id = project.id
        name = project.name
        self.created = created
        self.modified = modified
        duration = project.duration
        settings = project.settings
        clipCount = project.tracks.reduce(0) { $0 + $1.clips.count }
        projectFormat = project.format
        self.thumbnailURL = thumbnailURL
        self.thumbnailDate = thumbnailDate
    }

    private enum CodingKeys: String, CodingKey {
        case format, id, name, created, modified, duration, settings, clipCount, projectFormat
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(Int.self, forKey: .format)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        created = try c.decode(Date.self, forKey: .created)
        modified = try c.decode(Date.self, forKey: .modified)
        duration = try c.decode(Time.self, forKey: .duration)
        settings = try c.decode(ProjectSettings.self, forKey: .settings)
        clipCount = try c.decodeIfPresent(Int.self, forKey: .clipCount) ?? 0
        projectFormat = try c.decodeIfPresent(Int.self, forKey: .projectFormat) ?? 1
        thumbnailURL = nil
        thumbnailDate = nil
    }
}

public enum SummaryFile {
    public enum Failure: Error, Equatable { case newerFormat(Int) }

    public static func encode(_ summary: ProjectSummary) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Seconds since 1970 with their fractions: the list is sorted by these, and ISO 8601 would drop the fractions.
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(summary)
    }

    /// Throws for a summary written by a newer app (the caller then reads the project itself) or one that can't be
    /// read.
    public static func decode(_ data: Data) throws -> ProjectSummary {
        struct Head: Decodable { var format: Int }
        let format = try JSONDecoder().decode(Head.self, from: data).format
        guard format <= ProjectSummary.currentFormat else { throw Failure.newerFormat(format) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(ProjectSummary.self, from: data)
    }
}
