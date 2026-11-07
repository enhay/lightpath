use crate::{HistoryKey, SearchError};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Execution {
    pub timestamp: u64,
    pub key: HistoryKey,
    pub used_query: String,
    pub parameters: Option<String>,
}

pub(crate) struct History {
    path: PathBuf,
    pub entries: Vec<Execution>,
}

pub(crate) fn history_error(error: impl std::fmt::Display) -> SearchError {
    SearchError::History { message: error.to_string() }
}

// Invalid JSON must not disable search. Preserve its exact bytes before starting fresh.
fn decode_history<T: serde::de::DeserializeOwned>(path: &Path, data: &[u8]) -> Result<Vec<T>, SearchError> {
    match serde_json::from_slice(data) {
        Ok(entries) => Ok(entries),
        Err(_) => {
            let timestamp = SystemTime::now().duration_since(UNIX_EPOCH).map_err(history_error)?.as_nanos();
            let backup = path.with_extension(format!("json.corrupt-{timestamp}"));
            let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(backup).map_err(history_error)?;
            use std::io::Write;
            file.write_all(data).map_err(history_error)?;
            file.sync_all().map_err(history_error)?;
            save_json(path, &Vec::<u8>::new())?;
            Ok(Vec::new())
        }
    }
}

impl History {
    pub fn load(directory: String) -> Result<Self, SearchError> {
        let path = PathBuf::from(directory).join("SearchHistory.json");
        let entries = match std::fs::read(&path) {
            Ok(data) => organize(decode_history(&path, &data)?),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => return Err(history_error(error)),
        };
        Ok(Self { path, entries })
    }

    pub fn record(&mut self, key: HistoryKey, used_query: String, parameters: Option<String>) -> Result<(), SearchError> {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_err(history_error)?.as_nanos() as u64;
        let timestamp = now.max(self.entries.iter().map(|e| e.timestamp).max().unwrap_or(0).saturating_add(1));
        let mut entries = self.entries.clone();
        entries.push(Execution { timestamp, key, used_query, parameters });
        let entries = organize(entries);
        save_json(&self.path, &entries)?;
        self.entries = entries;
        Ok(())
    }
}

fn save_json(path: &Path, entries: &impl Serialize) -> Result<(), SearchError> {
    std::fs::create_dir_all(path.parent().expect("history has a parent")).map_err(history_error)?;
    let pending = path.with_extension("json.tmp");
    let mut file = std::fs::File::create(&pending).map_err(history_error)?;
    serde_json::to_writer_pretty(&mut file, entries).map_err(history_error)?;
    file.sync_all().map_err(history_error)?;
    std::fs::rename(pending, path).map_err(history_error)
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct PathVisit {
    pub path: String,
    pub is_folder: bool,
    pub source_app: String,
    pub visited_at: u64,
}

pub(crate) struct PathHistory {
    path: PathBuf,
    pub entries: Vec<PathVisit>,
}

impl PathHistory {
    pub fn load(directory: &str) -> Result<Self, SearchError> {
        let path = PathBuf::from(directory).join("PathHistory.json");
        let entries = match std::fs::read(&path) {
            Ok(data) => organize_paths(decode_history(&path, &data)?),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => return Err(history_error(error)),
        };
        Ok(Self { path, entries })
    }

    pub fn record(&mut self, path: String, is_folder: bool, source_app: String) -> Result<(), SearchError> {
        let path = crate::files::normalize_path(&path).ok_or_else(|| history_error("历史路径必须为绝对路径"))?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_err(history_error)?.as_nanos() as u64;
        let visited_at = now.max(self.entries.iter().map(|entry| entry.visited_at).max().unwrap_or(0).saturating_add(1));
        let mut entries = self.entries.clone();
        entries.push(PathVisit { path, is_folder, source_app, visited_at });
        let entries = organize_paths(entries);
        save_json(&self.path, &entries)?;
        self.entries = entries;
        Ok(())
    }

    pub fn remove(&mut self, path: &str) -> Result<(), SearchError> {
        let Some(path) = crate::files::normalize_path(path) else { return Err(history_error("历史路径必须为绝对路径")); };
        let entries: Vec<_> = self.entries.iter().filter(|entry| entry.path != path).cloned().collect();
        if entries.len() != self.entries.len() {
            save_json(&self.path, &entries)?;
            self.entries = entries;
        }
        Ok(())
    }
}

fn organize_paths(mut entries: Vec<PathVisit>) -> Vec<PathVisit> {
    entries.sort_by_key(|entry| std::cmp::Reverse(entry.visited_at));
    let mut paths = HashSet::new();
    entries.into_iter().filter_map(|mut entry| {
        entry.path = crate::files::normalize_path(&entry.path)?;
        paths.insert(entry.path.clone()).then_some(entry)
    }).take(2000).collect()
}

pub(crate) fn organize(mut entries: Vec<Execution>) -> Vec<Execution> {
    entries.sort_by_key(|entry| std::cmp::Reverse(entry.timestamp));
    let mut older_keys = HashSet::new();
    let mut older_count = 0;
    entries.into_iter().enumerate().filter_map(|(index, entry)| {
        if index < 2000 {
            return Some(entry);
        }
        if older_count < 1000 && older_keys.insert(entry.key.clone()) {
            older_count += 1;
            Some(entry)
        } else {
            None
        }
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::SearchItemKind;

    // Later index compaction must not deduplicate the recent learning records.
    #[test]
    fn cleanup_preserves_recent_duplicates_and_latest_of_each_old_key() {
        let entries = (0..5000).map(|timestamp| Execution {
            timestamp,
            key: HistoryKey { kind: SearchItemKind::Application, id: if timestamp >= 3000 { "recent".into() } else { (timestamp / 2).to_string() } },
            used_query: timestamp.to_string(),
            parameters: None,
        }).collect();
        let retained = organize(entries);
        assert_eq!(retained.len(), 3000);
        assert_eq!(retained[1999].timestamp, 3000);
        assert_eq!(retained[2000].timestamp, 2999);
        assert_eq!(retained[2999].timestamp, 1001);
    }

    // Adding Finder visits must update a canonical path instead of duplicating older dialog visits.
    #[test]
    fn path_cleanup_keeps_the_latest_visit_and_source_for_each_normalized_path() {
        let entries = organize_paths(vec![
            PathVisit { path: "/tmp/report".into(), is_folder: false, source_app: "dialog".into(), visited_at: 1 },
            PathVisit { path: "/tmp/./report".into(), is_folder: false, source_app: "Finder".into(), visited_at: 3 },
            PathVisit { path: "/tmp/documents".into(), is_folder: true, source_app: "Finder".into(), visited_at: 2 },
        ]);
        assert_eq!(entries.iter().map(|entry| (entry.path.as_str(), entry.source_app.as_str(), entry.visited_at)).collect::<Vec<_>>(),
            vec![("/tmp/report", "Finder", 3), ("/tmp/documents", "Finder", 2)]);
    }
}
