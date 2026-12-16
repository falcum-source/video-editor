//! The project with its undo and redo steps, as in History.swift.

use crate::model::Project;

#[derive(Clone)]
struct Step { name: String, project: Project }

#[derive(Clone)]
pub struct History {
    project: Project,
    undo_steps: Vec<Step>,
    redo_steps: Vec<Step>,
    /// The state before a drag that is still going on.
    drag_start: Option<Project>,
    pub limit: usize,
    /// Goes up by one each time the project changes (an edit, undo, redo or a drag given up), so a screen can keep
    /// what it worked out from the project until it changes. Not saved; the Swift History has no need of it.
    revision: u64,
}

impl History {
    pub fn new(project: Project) -> History {
        History { project, undo_steps: vec![], redo_steps: vec![], drag_start: None, limit: 200, revision: 0 }
    }

    /// See `revision`: different whenever the project may have changed.
    pub fn revision(&self) -> u64 { self.revision }

    pub fn project(&self) -> &Project { &self.project }
    pub fn can_undo(&self) -> bool { !self.undo_steps.is_empty() }
    pub fn can_redo(&self) -> bool { !self.redo_steps.is_empty() }
    pub fn undo_name(&self) -> Option<&str> { self.undo_steps.last().map(|s| s.name.as_str()) }
    pub fn redo_name(&self) -> Option<&str> { self.redo_steps.last().map(|s| s.name.as_str()) }
    pub fn is_dragging(&self) -> bool { self.drag_start.is_some() }
    /// Every step's name, oldest first: those undo takes back, then those redo puts back (for a History panel).
    pub fn undo_names(&self) -> Vec<&str> { self.undo_steps.iter().map(|s| s.name.as_str()).collect() }
    pub fn redo_names(&self) -> Vec<&str> { self.redo_steps.iter().rev().map(|s| s.name.as_str()).collect() }

    fn record(&mut self, name: &str, before: Project) {
        if before == self.project { return; }
        self.undo_steps.push(Step { name: name.into(), project: before });
        if self.undo_steps.len() > self.limit {
            let extra = self.undo_steps.len() - self.limit;
            self.undo_steps.drain(..extra);
        }
        self.redo_steps.clear();
    }

    /// One edit, as one undo step. If it fails, nothing changes.
    pub fn perform<T, E>(&mut self, name: &str, edit: impl FnOnce(&mut Project) -> Result<T, E>) -> Result<T, E> {
        let mut next = self.project.clone();
        let result = edit(&mut next)?;
        let before = std::mem::replace(&mut self.project, next);
        self.revision += 1;
        if self.drag_start.is_none() { self.record(name, before); }
        Ok(result)
    }

    /// A drag: every change until `end_drag` becomes one undo step.
    pub fn begin_drag(&mut self) { if self.drag_start.is_none() { self.drag_start = Some(self.project.clone()); } }

    pub fn end_drag(&mut self, name: &str) {
        if let Some(before) = self.drag_start.take() { self.record(name, before); }
    }

    pub fn cancel_drag(&mut self) {
        if let Some(before) = self.drag_start.take() { self.project = before; self.revision += 1; }
    }

    pub fn undo(&mut self) -> bool {
        self.cancel_drag();
        let Some(step) = self.undo_steps.pop() else { return false };
        let current = std::mem::replace(&mut self.project, step.project);
        self.redo_steps.push(Step { name: step.name, project: current });
        self.revision += 1;
        true
    }

    pub fn redo(&mut self) -> bool {
        self.cancel_drag();
        let Some(step) = self.redo_steps.pop() else { return false };
        let current = std::mem::replace(&mut self.project, step.project);
        self.undo_steps.push(Step { name: step.name, project: current });
        self.revision += 1;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_revision_moves_on_with_every_change_and_only_then() {
        let mut h = History::new(Project::new("t"));
        let r0 = h.revision();
        assert!(h.perform("Fail", |_| Err::<(), _>("no")).is_err());
        assert_eq!(h.revision(), r0, "a failed edit changes nothing");
        h.perform("Add", |p| { p.add_marker(crate::time::Time::ZERO, "m", crate::model::MarkerColor::Red); Ok::<_, ()>(()) }).unwrap();
        let r1 = h.revision();
        assert!(r1 > r0);
        assert!(h.undo() && h.revision() > r1);
        let r2 = h.revision();
        assert!(h.redo() && h.revision() > r2);
        let r3 = h.revision();
        h.begin_drag();
        assert_eq!(h.revision(), r3);
        h.perform("", |p| { p.name = "x".into(); Ok::<_, ()>(()) }).unwrap();
        let r4 = h.revision();
        h.cancel_drag();
        assert!(h.revision() > r4 && h.project().name != "x");
        assert!(!h.undo() || h.revision() > r4);
    }

    #[test]
    fn the_steps_are_listed_in_the_order_they_were_made() {
        let mut h = History::new(Project::new("t"));
        for name in ["One", "Two", "Three"] {
            h.perform(name, |p| { p.name.push('x'); Ok::<_, ()>(()) }).unwrap();
        }
        assert_eq!(h.undo_names(), vec!["One", "Two", "Three"]);
        assert!(h.redo_names().is_empty());
        h.undo();
        h.undo();
        assert_eq!(h.undo_names(), vec!["One"]);
        // Redo puts back "Two" first.
        assert_eq!(h.redo_names(), vec!["Two", "Three"]);
    }
}
