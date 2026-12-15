import EditorSession
import Foundation

// The helper program the Windows app runs: one JSON request per line in, one JSON answer per line out
// (see `EditorSession`). It ends when its input closes, that is when the app quits.
let session = EditorSession()
let output = FileHandle.standardOutput
while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    output.write(Data((session.handle(trimmed) + "\n").utf8))
}
