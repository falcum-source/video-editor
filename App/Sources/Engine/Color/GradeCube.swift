import EditorCore
import Foundation

/// A snapshot of the selected grade. Reading a look and formatting 33³ colours
/// can take several frames, so the Files picker only receives the finished data.
struct GradeCube: Sendable {
    let title: String
    private let color: ColorAdjustment
    private let sourceTime: Time

    init(clip: Clip, playhead: Time, name: String) {
        title = EditorModel.fileName(for: name) + " Grade"
        sourceTime = clip.sourceTime(at: playhead)
        var adjustment = clip.color
        for i in adjustment.grade.secondaries.indices {
            adjustment.grade.secondaries[i].showMask = false
        }
        color = adjustment
    }

    enum Failure: LocalizedError {
        case missingLook(String)

        var errorDescription: String? {
            switch self {
            case .missingLook(let name): return "Couldn’t read “\(name)”. Import the look again or remove it before exporting."
            }
        }
    }

    func data(library: LUTLibrary = .shared) async throws -> Data {
        let worker = Task.detached(priority: .userInitiated) { [self] in
            try Task.checkCancellation()
            var table: CubeLUT?
            if let look = color.lut, look.intensity(at: sourceTime) > 0 {
                guard let found = library.table(for: look) else { throw Failure.missingLook(look.name) }
                table = found
            }
            try Task.checkCancellation()
            let cube = color.exportedLUT(size: 33, lut: table, at: sourceTime, title: title)
            try Task.checkCancellation()
            return Data(cube.cubeText().utf8)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: { worker.cancel() }
    }
}
