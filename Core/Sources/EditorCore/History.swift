import Foundation

/// The project with its undo and redo steps. A project is a plain value whose arrays are shared until changed, so
/// keeping the earlier states costs little.
public struct History: Sendable {
    public struct Step: Sendable {
        public var name: String
        var project: Project
    }

    public private(set) var project: Project
    public private(set) var undoSteps: [Step] = []
    public private(set) var redoSteps: [Step] = []
    /// The state before a drag that is still going on.
    private var dragStart: Project?
    public var limit = 200

    public init(_ project: Project) { self.project = project }

    public var canUndo: Bool { !undoSteps.isEmpty }
    public var canRedo: Bool { !redoSteps.isEmpty }
    public var undoName: String? { undoSteps.last?.name }
    public var redoName: String? { redoSteps.last?.name }

    private mutating func record(_ name: String, before: Project) {
        guard before != project else { return }
        undoSteps.append(Step(name: name, project: before))
        if undoSteps.count > limit { undoSteps.removeFirst(undoSteps.count - limit) }
        redoSteps.removeAll()
    }

    /// One edit, as one undo step. If it throws, nothing changes.
    @discardableResult
    public mutating func perform<T>(_ name: String, _ edit: (inout Project) throws -> T) rethrows -> T {
        var next = project
        let result = try edit(&next)
        let before = project
        project = next
        if dragStart == nil { record(name, before: before) }
        return result
    }

    /// Changes the project in every state it has been and may be again (the undo and redo steps, the state before
    /// a drag) without an undo step: for facts that don't depend on the edits, such as what was read from a media
    /// file (`Project.setDetails`). `change` must leave a state it doesn't apply to as it is.
    public mutating func amendEverywhere(_ change: (inout Project) -> Void) {
        change(&project)
        for i in undoSteps.indices { change(&undoSteps[i].project) }
        for i in redoSteps.indices { change(&redoSteps[i].project) }
        if dragStart != nil { change(&dragStart!) }
    }

    /// A drag: every change until `endDrag` becomes one undo step.
    public mutating func beginDrag() { if dragStart == nil { dragStart = project } }

    public mutating func endDrag(_ name: String) {
        guard let before = dragStart else { return }
        dragStart = nil
        record(name, before: before)
    }

    public mutating func cancelDrag() {
        if let before = dragStart { project = before }
        dragStart = nil
    }

    @discardableResult
    public mutating func undo() -> Bool {
        cancelDrag()
        guard let step = undoSteps.popLast() else { return false }
        redoSteps.append(Step(name: step.name, project: project))
        project = step.project
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        cancelDrag()
        guard let step = redoSteps.popLast() else { return false }
        undoSteps.append(Step(name: step.name, project: project))
        project = step.project
        return true
    }
}
