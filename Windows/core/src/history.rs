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
}

impl History {
    pub fn new(project: Project) -> History {
        History { project, undo_steps: vec![], redo_steps: vec![], drag_start: None, limit: 200 }
    }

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
        if self.drag_start.is_none() { self.record(name, before); }
        Ok(result)
    }

    /// A drag: every change until `end_drag` becomes one undo step.
    pub fn begin_drag(&mut self) { if self.drag_start.is_none() { self.drag_start = Some(self.project.clone()); } }

    pub fn end_drag(&mut self, name: &str) {
        if let Some(before) = self.drag_start.take() { self.record(name, before); }
    }

    pub fn cancel_drag(&mut self) {
        if let Some(before) = self.drag_start.take() { self.project = before; }
    }

    pub fn undo(&mut self) -> bool {
        self.cancel_drag();
        let Some(step) = self.undo_steps.pop() else { return false };
        let current = std::mem::replace(&mut self.project, step.project);
        self.redo_steps.push(Step { name: step.name, project: current });
        true
    }

    pub fn redo(&mut self) -> bool {
        self.cancel_drag();
        let Some(step) = self.redo_steps.pop() else { return false };
        let current = std::mem::replace(&mut self.project, step.project);
        self.undo_steps.push(Step { name: step.name, project: current });
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
