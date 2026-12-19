use crate::files::{normalize_path, within, FileConfig, IndexedMatch, IndexedNameMatcher};
use crate::matcher::letter_mask;
use crate::query::ParsedQuery;
use crate::{Candidate, FileSearchOptions, FolderIndexConfig, FolderIndexEvent, FolderIndexStatus, PriorityLevel, SearchError};
use memmap2::{Mmap, MmapOptions};
use rayon::prelude::*;
use rkyv::{Archive, Deserialize, Serialize};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::{CString, OsStr};
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::UNIX_EPOCH;
use unicode_normalization::UnicodeNormalization;

const ROOT: u32 = u32::MAX;
const DIRECTORY: u8 = 1;
const HIDDEN: u8 = 2;
const SYMLINK: u8 = 4;
const DELETED: u8 = 8;
const MUST_SCAN: u32 = 1;
const DROPPED: u32 = 2 | 4 | 8;
const HISTORY_DONE: u32 = 16;
const ROOT_CHANGED: u32 = 32;
const MOUNT_CHANGED: u32 = 64 | 128;
const RESULT_LIMIT: usize = 2000;
const QUERY_CHUNK: usize = 16384;

fn error(message: impl ToString) -> SearchError { SearchError::Index { message: message.to_string() } }

#[derive(Clone, Archive, Serialize, Deserialize)]
struct Node {
    parent: u32,
    name_offset: u32,
    name_len: u32,
    flags: u8,
    mtime: u32,
    // getattrlistbulk omits data length for directories and unsupported volumes.
    size: i64,
    letters: u64,
}

#[derive(Clone, Archive, Serialize, Deserialize)]
struct Snapshot {
    version: u32,
    config_key: String,
    event_id: u64,
    nodes: Vec<Node>,
    names: Vec<u8>,
}

impl Snapshot {
    fn new(config_key: String, event_id: u64) -> Self {
        Self { version: 4, config_key, event_id, nodes: Vec::new(), names: Vec::new() }
    }

    fn push(&mut self, parent: u32, name: &str, flags: u8, mtime: u32, size: i64) -> Result<u32, SearchError> {
        let name: String = name.nfc().collect();
        let id = u32::try_from(self.nodes.len()).map_err(error)?;
        if id == ROOT { return Err(error("索引条目超出表容量")); }
        let name_offset = u32::try_from(self.names.len()).map_err(error)?;
        let name_len = u32::try_from(name.len()).map_err(error)?;
        name_offset.checked_add(name_len).ok_or_else(|| error("索引名称池超出容量"))?;
        self.names.extend_from_slice(name.as_bytes());
        self.nodes.push(Node { parent, name_offset, name_len, flags, mtime, size, letters: letter_mask(&name) });
        Ok(id)
    }

    fn compact(&mut self) -> Result<(), SearchError> {
        let mut compact = Self::new(self.config_key.clone(), self.event_id);
        let mut moved = vec![ROOT; self.nodes.len()];
        for (index, node) in self.nodes.iter().enumerate() {
            if node.flags & DELETED != 0 { continue; }
            let parent = if node.parent == ROOT { ROOT } else { moved[node.parent as usize] };
            let name = std::str::from_utf8(&self.names[node.name_offset as usize..(node.name_offset + node.name_len) as usize]).map_err(error)?;
            moved[index] = compact.push(parent, name, node.flags, node.mtime, node.size)?;
        }
        *self = compact;
        Ok(())
    }
}

// Mapped snapshots are immutable. Writers publish a new inode by rename, so an
// in-flight query keeps a valid mapping while a later generation is installed.
enum Table { Owned(Snapshot), Mapped(Mmap) }

impl Table {
    fn archived(&self) -> Option<&ArchivedSnapshot> {
        match self {
            Self::Mapped(bytes) => {
                // load() validated both the archive and our parent/name invariants.
                Some(unsafe { rkyv::access_unchecked::<ArchivedSnapshot>(bytes) })
            },
            Self::Owned(_) => None,
        }
    }
    fn len(&self) -> usize {
        match self { Self::Owned(snapshot) => snapshot.nodes.len(), _ => self.archived().unwrap().nodes.len() }
    }
    fn node(&self, index: usize) -> Node {
        match self {
            Self::Owned(snapshot) => snapshot.nodes[index].clone(),
            _ => { let node = &self.archived().unwrap().nodes[index]; Node {
                parent: node.parent.to_native(), name_offset: node.name_offset.to_native(),
                name_len: node.name_len.to_native(), flags: node.flags, mtime: node.mtime.to_native(),
                letters: node.letters.to_native(), size: node.size.to_native(),
            } },
        }
    }
    fn name(&self, node: &Node) -> &str {
        let names: &[u8] = match self { Self::Owned(snapshot) => &snapshot.names, _ => &self.archived().unwrap().names };
        std::str::from_utf8(&names[node.name_offset as usize..(node.name_offset + node.name_len) as usize]).expect("validated UTF-8 pool")
    }
    fn path(&self, mut index: usize) -> String {
        let mut components = Vec::new();
        loop {
            let node = self.node(index);
            components.push(self.name(&node));
            if node.parent == ROOT { break; }
            index = node.parent as usize;
        }
        components.reverse();
        let root = components[0].trim_end_matches('/');
        if components.len() == 1 { return if root.is_empty() { "/".into() } else { root.into() }; }
        format!("{}/{}", root, components[1..].join("/"))
    }
    fn event_id(&self) -> u64 {
        match self { Self::Owned(snapshot) => snapshot.event_id, _ => self.archived().unwrap().event_id.to_native() }
    }
    fn config_key(&self) -> &str {
        match self { Self::Owned(snapshot) => &snapshot.config_key, _ => self.archived().unwrap().config_key.as_str() }
    }
    fn owned(&self) -> Result<Snapshot, SearchError> {
        match self {
            Self::Owned(snapshot) => Ok(snapshot.clone()),
            _ => rkyv::deserialize::<Snapshot, rkyv::rancor::Error>(self.archived().unwrap()).map_err(error),
        }
    }
    fn directories(&self) -> HashMap<String, u32> {
        (0..self.len()).filter(|index| self.node(*index).flags & (DIRECTORY | DELETED) == DIRECTORY)
            .map(|index| (self.path(index), index as u32)).collect()
    }
    fn count(&self) -> u64 { (0..self.len()).filter(|index| self.node(*index).flags & DELETED == 0).count() as u64 }

    fn load(path: &Path) -> Result<Self, SearchError> {
        let file = File::open(path).map_err(error)?;
        // The app exclusively writes snapshots with atomic replacement and never
        // mutates a published file. Maps hold the old inode across replacement.
        let mapping = unsafe { MmapOptions::new().map(&file) }.map_err(error)?;
        let archived = rkyv::access::<ArchivedSnapshot, rkyv::rancor::Error>(&mapping).map_err(error)?;
        if archived.version.to_native() != 4 { return Err(error("索引快照版本不兼容，请重建索引")); }
        for (index, node) in archived.nodes.iter().enumerate() {
            let parent = node.parent.to_native();
            if parent != ROOT && parent as usize >= index { return Err(error("索引快照父节点无效")); }
            let start = node.name_offset.to_native() as usize;
            let length = node.name_len.to_native() as usize;
            let end = start.checked_add(length).ok_or_else(|| error("索引快照名称范围无效"))?;
            let name = archived.names.get(start..end).ok_or_else(|| error("索引快照名称范围无效"))?;
            let name = std::str::from_utf8(name).map_err(error)?;
            if name.is_empty() || (parent == ROOT && !name.starts_with('/'))
                || (parent != ROOT && (name.contains('/') || name == "." || name == "..")) {
                return Err(error("索引快照名称无效"));
            }
        }
        Ok(Self::Mapped(mapping))
    }
}

struct IndexState {
    config: Option<FolderIndexConfig>,
    files: Arc<FileConfig>,
    table: Option<Arc<Table>>,
    directories: Option<HashMap<String, u32>>,
    dirty: bool,
    ready: bool,
    needs_rebuild: bool,
    replaying: bool,
    entry_count: u64,
    // Changes since the content worker last took a snapshot. None requires a full reconciliation.
    content_delta: Option<(usize, Vec<String>)>,
}

pub(crate) struct FolderIndex {
    directory: PathBuf,
    generation: Arc<AtomicU64>,
    state: Mutex<IndexState>,
    // FSEvents batches and explicit rebuilds share one writer. Configuration
    // changes use only state/generation and can cancel a traversal immediately.
    writer: Mutex<()>,
}

impl FolderIndex {
    pub fn new(history_dir: &str) -> Self {
        Self {
            directory: Path::new(history_dir).join("index"), generation: Arc::new(AtomicU64::new(0)),
            state: Mutex::new(IndexState { config: None, files: Arc::new(FileConfig::empty()), table: None,
                directories: None, dirty: false, ready: false, needs_rebuild: false, replaying: true, entry_count: 0, content_delta: None }), writer: Mutex::new(()),
        }
    }
    pub fn generation(&self) -> u64 { self.generation.load(Ordering::Acquire) }
    fn current(&self, generation: u64) -> bool { self.generation() == generation }
    pub fn status(&self) -> FolderIndexStatus {
        let state = self.state.lock().expect("index state");
        self.status_locked(&state)
    }
    fn status_locked(&self, state: &IndexState) -> FolderIndexStatus {
        FolderIndexStatus { generation: self.generation(), event_id: state.table.as_ref().map_or(0, |table| table.event_id()),
            entry_count: state.entry_count, ready: state.ready, needs_rebuild: state.needs_rebuild }
    }
    pub fn reset_content_tracking(&self) {
        self.state.lock().expect("index state").content_delta = None;
    }

    pub fn content_changes(&self, generation: u64) -> Option<(Vec<String>, Option<Vec<String>>)> {
        let (table, mut delta, files) = {
            let mut state = self.state.lock().expect("index state");
            if !self.current(generation) || !state.ready { return None; }
            let table = state.table.clone()?;
            let delta = state.content_delta.replace((table.len(), Vec::new()));
            (table, delta, state.files.clone())
        };
        if let Some((_, roots)) = &mut delta { roots.sort(); roots.dedup(); }
        let mut paths = Vec::new();
        for index in delta.as_ref().map_or(0, |d| d.0)..table.len() {
            if index % 4096 == 0 && !self.current(generation) { return None; }
            let node = table.node(index);
            if node.flags & (DIRECTORY | DELETED | SYMLINK) != 0 || !crate::content_index::supported(table.name(&node)) { continue; }
            let path = table.path(index);
            if crate::content_index::allowed(&path, &files) { paths.push(path); }
        }
        Some((paths, delta.map(|d| d.1)))
    }

    pub fn content_name_candidates(&self, generation: u64, matcher: &crate::content_index::NameHints, cancelled: &AtomicBool) -> Option<impl Iterator<Item = String>> {
        let table = self.state.lock().expect("index state").table.clone()?;
        // Scan the in-memory names, not the filesystem. Resolve paths only for likely files.
        let chunks: Option<Vec<_>> = (0..table.len().div_ceil(QUERY_CHUNK)).into_par_iter().map(|chunk| {
            let matcher = matcher.clone();
            let mut hits = Vec::new();
            for index in chunk * QUERY_CHUNK..((chunk + 1) * QUERY_CHUNK).min(table.len()) {
                if index % 64 == 0 && (cancelled.load(Ordering::Acquire) || !self.current(generation)) { return None; }
                let node = table.node(index);
                if node.flags & (DIRECTORY | SYMLINK | DELETED) != 0 { continue; }
                let name = table.name(&node);
                let Some((stem, _)) = name.rsplit_once('.') else { continue; };
                let score = matcher.score(stem);
                if score == 0 || !crate::content_index::supported(name) { continue; }
                hits.push((score, node.mtime, index));
            }
            Some(hits)
        }).collect();
        let mut hits: Vec<_> = chunks?.into_iter().flatten().collect();
        hits.sort_unstable_by(|a, b| b.cmp(a));
        Some(hits.into_iter().map(move |(_, _, i)| table.path(i)))
    }

    pub fn content_directories(&self, terms: &[String]) -> Vec<String> {
        let table = self.state.lock().expect("index state").table.clone();
        let Some(table) = table else { return Vec::new(); };
        (0..table.len()).filter_map(|i| {
            let node = table.node(i);
            if node.flags & (DIRECTORY | SYMLINK | DELETED) != DIRECTORY { return None; }
            let name = table.name(&node).to_lowercase();
            terms.iter().any(|term| name.contains(term)).then(|| table.path(i))
        }).collect()
    }

    pub fn diagnose(&self, path: &str) -> crate::IndexDiagnosis {
        use crate::IndexDiagnosis::*;
        let Ok(metadata) = std::fs::symlink_metadata(path) else { return Missing; };
        let name = Path::new(path).file_name().and_then(|s| s.to_str()).unwrap_or(path);
        let candidate = empty_candidate(path.into(), name.into(), metadata.is_dir(), None);
        let (table, files, config) = {
            let state = self.state.lock().expect("index state");
            match state.files.priority(&candidate) {
                PriorityLevel::Ignore => return Ignored,
                PriorityLevel::NoIndex => return Excluded,
                _ => {}
            }
            let Some(config) = state.config.as_ref().filter(|c| c.enabled) else { return Disabled; };
            if !config.roots.iter().any(|root| within(path, &root.path)) { return OutsideRoots; }
            let Some(table) = state.table.clone().filter(|_| state.ready) else { return Preparing; };
            (table, state.files.clone(), config.clone())
        };
        if !allowed_event_path(path, &config, &files, &self.own_directory()) { return Excluded; }
        for i in 0..table.len() {
            let node = table.node(i);
            if node.flags & DELETED == 0 && (node.parent == ROOT || table.name(&node) == name) && table.path(i) == path {
                return if files.priority_with_hidden(&candidate, node.flags & HIDDEN != 0) == PriorityLevel::Low { LowPriority } else { Indexed };
            }
        }
        NotIndexed
    }

    pub fn exclusions(&self) -> Vec<String> {
        self.state.lock().expect("index state").config.as_ref().map(|config| config.excluded_directory_names.clone()).unwrap_or_default()
    }

    pub fn invalidate_rules(&self, files: Arc<FileConfig>) {
        let mut state = self.state.lock().expect("index state");
        if state.files.index_fingerprint != files.index_fingerprint {
            self.generation.fetch_add(1, Ordering::AcqRel);
            state.table = None;
            state.directories = None;
            state.dirty = false;
            state.ready = false;
            state.entry_count = 0;
            state.needs_rebuild = state.config.as_ref().is_some_and(|config| config.enabled);
        }
        state.files = files;
    }
    pub fn configure(&self, mut config: FolderIndexConfig, files: Arc<FileConfig>) -> Result<FolderIndexStatus, SearchError> {
        for root in &mut config.roots {
            root.path = normalize_path(&root.path).ok_or_else(|| error("增强索引目录必须为绝对路径"))?;
            if root.volume_id.is_empty() { return Err(error("增强索引目录缺少卷日志标识")); }
        }
        config.roots.sort_by(|a, b| a.path.cmp(&b.path));
        config.roots.dedup_by(|a, b| a.path == b.path);
        for name in &mut config.excluded_directory_names {
            *name = name.nfc().collect();
            if name.is_empty() || name.contains('/') || name == "." || name == ".." {
                return Err(error("排除目录必须填写单个目录名称"));
            }
        }
        config.excluded_directory_names.sort();
        config.excluded_directory_names.dedup();
        let key = config_key(&config, &files);
        let generation;
        {
            let mut state = self.state.lock().expect("index state");
            if state.config.as_ref().is_some_and(|previous| config_key(previous, &state.files) == key) {
                state.files = files;
                return Ok(self.status_locked(&state));
            }
            generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
            *state = IndexState { config: Some(config.clone()), files, table: None, directories: None, dirty: false, ready: false,
                needs_rebuild: config.enabled, replaying: true, entry_count: 0, content_delta: None };
        }
        if !config.enabled { return Ok(self.status()); }
        let snapshot = self.directory.join("snapshot.rkyv");
        // A corrupt or obsolete derived index is rebuilt from the filesystem;
        // never expose unchecked bytes or block the explicit rebuild command.
        let table = if snapshot.exists() { Table::load(&snapshot).ok() } else { None };
        if let Some(table) = table.filter(|table| table.config_key() == key) {
            let entry_count = table.count();
            let mut state = self.state.lock().expect("index state");
            if self.current(generation) {
                state.table = Some(Arc::new(table)); state.ready = true; state.needs_rebuild = false; state.entry_count = entry_count;
            }
        }
        Ok(self.status())
    }

    pub fn rebuild(&self, generation: u64, event_id: u64) -> Result<FolderIndexStatus, SearchError> {
        let _writer = self.writer.lock().expect("index writer");
        let Some((config, files, _)) = self.inputs(generation) else { return Ok(self.status()); };
        let mut snapshot = Snapshot::new(config_key(&config, &files), event_id);
        let mut directories = HashMap::new();
        for root in &config.roots {
            self.scan(&root.path, ROOT, &config, &files, generation, &mut snapshot, &mut directories)?;
            if !self.current(generation) { return Ok(self.status()); }
        }
        self.publish(snapshot, directories, generation, true, None)?;
        self.flush_locked(generation)?;
        Ok(self.status())
    }

    fn inputs(&self, generation: u64) -> Option<(FolderIndexConfig, Arc<FileConfig>, Option<Arc<Table>>)> {
        let state = self.state.lock().expect("index state");
        let config = state.config.as_ref()?;
        (self.current(generation) && config.enabled).then(|| (config.clone(), state.files.clone(), state.table.clone()))
    }

    fn own_directory(&self) -> String { normalize_path(self.directory.to_str().unwrap_or("")).unwrap_or_default() }

    fn scan(&self, path: &str, parent: u32, config: &FolderIndexConfig, files: &Arc<FileConfig>, generation: u64,
        snapshot: &mut Snapshot, directories: &mut HashMap<String, u32>) -> Result<(), SearchError> {
        if !self.current(generation) || directories.contains_key(path) { return Ok(()); }
        let root_metadata = match std::fs::symlink_metadata(path) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(failure) => return Err(error(format!("读取索引目录 {path}：{failure}"))),
        };
        let device = root_metadata.dev();
        let own_directory = self.own_directory();
        if within(path, &own_directory) { return Ok(()); }
        let root_name = Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or(path);
        if root_metadata.is_dir() && config.excluded_directory_names.iter().any(|name| name == root_name) { return Ok(()); }
        if files.priority(&empty_candidate(path.to_owned(), root_name.to_owned(), root_metadata.is_dir(), None)) == PriorityLevel::NoIndex { return Ok(()); }
        let name = if parent == ROOT { path } else { root_name };
        let mtime = root_metadata.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|time| time.as_secs().min(u64::from(u32::MAX)) as u32).unwrap_or(0);
        let hidden = root_name.starts_with('.') || metadata_hidden(&root_metadata)
            || (parent != ROOT && snapshot.nodes[parent as usize].flags & HIDDEN != 0);
        let flags = if root_metadata.is_dir() { DIRECTORY } else { 0 } | if root_metadata.is_symlink() { SYMLINK } else { 0 }
            | if hidden { HIDDEN } else { 0 };
        let id = snapshot.push(parent, name, flags, mtime, if root_metadata.is_file() { root_metadata.len() as i64 } else { -1 })?;
        if !root_metadata.is_dir() { return Ok(()); }
        directories.insert(path.to_owned(), id);
        let walk = Walk { index: self, generation, config, files, own_directory, device,
            output: Mutex::new((snapshot, directories)), failure: Mutex::new(None) };
        scan_pool().scope(|scope| walk.read(scope, path.as_bytes().to_vec(), path.to_owned(), id, hidden));
        walk.failure.into_inner().expect("scan failure").map_or(Ok(()), Err)
    }

    pub fn apply(&self, generation: u64, events: Vec<FolderIndexEvent>) -> Result<FolderIndexStatus, SearchError> {
        let _writer = self.writer.lock().expect("index writer");
        let Some((config, files, table)) = self.inputs(generation) else { return Ok(self.status()); };
        let Some(table) = table else { return Err(error("增强索引尚未构建")); };
        let previous_replaying = self.state.lock().expect("index state").replaying;
        let replaying = previous_replaying && !events.iter().any(|event| event.flags & HISTORY_DONE != 0);
        let previous_checkpoint = table.event_id();
        let checkpoint = if replaying { previous_checkpoint } else {
            events.iter().map(|event| event.event_id).max().unwrap_or(previous_checkpoint).max(previous_checkpoint)
        };
        let own_directory = self.own_directory();
        let mut affected = Vec::new();
        for event in &events {
            if event.flags & DROPPED != 0 {
                affected.extend(config.roots.iter().map(|root| root.path.clone()));
                continue;
            }
            if event.flags & HISTORY_DONE != 0 { continue; }
            let Some(path) = normalize_path(&event.path) else { continue; };
            if within(&path, &own_directory) { continue; }
            for root in &config.roots {
                if within(&path, &root.path) { affected.push(path.clone()); break; }
                if (event.flags & (MUST_SCAN | ROOT_CHANGED | MOUNT_CHANGED) != 0) && within(&root.path, &path) {
                    affected.push(root.path.clone());
                }
            }
        }
        affected.sort(); affected.dedup();
        if affected.is_empty() && !(previous_replaying && !replaying) { return Ok(self.status()); }
        let mut minimal: Vec<String> = Vec::new();
        for path in affected {
            if !minimal.iter().any(|parent| within(&path, parent)) { minimal.push(path); }
        }
        // A missing parent means a coalesced creation event did not name each
        // intermediate directory. Rescan the nearest indexed ancestor instead.
        let cached = self.state.lock().expect("index state").directories.take();
        let mut directories = cached.unwrap_or_else(|| table.directories());
        for path in &mut minimal {
            if config.roots.iter().any(|root| root.path == *path) { continue; }
            while let Some(parent) = Path::new(path).parent().and_then(|parent| parent.to_str()) {
                if directories.contains_key(parent) { break; }
                if config.roots.iter().any(|root| root.path == parent) { *path = parent.to_owned(); break; }
                *path = parent.to_owned();
            }
        }
        minimal.sort(); minimal.dedup();
        let mut roots: Vec<String> = Vec::new();
        for path in minimal {
            if !roots.iter().any(|parent| within(&path, parent)) { roots.push(path); }
        }
        let minimal = roots;
        let mut snapshot = table.owned()?;
        snapshot.event_id = checkpoint;
        let mut targets: HashMap<u32, HashSet<&str>> = HashMap::new();
        for path in &minimal {
            // A configured root may also be indexed below another configured root.
            // Match both representations, just as the full-path comparison did.
            targets.entry(ROOT).or_default().insert(path);
            if let Some(parent) = Path::new(path).parent().and_then(|parent| parent.to_str()).and_then(|parent| directories.get(parent)) {
                if let Some(name) = Path::new(path).file_name().and_then(|name| name.to_str()) {
                    targets.entry(*parent).or_default().insert(name);
                }
            }
        }
        for index in 0..table.len() {
            if index % 256 == 0 && !self.current(generation) { return Ok(self.status()); }
            let node = table.node(index);
            if node.flags & DELETED != 0 { continue; }
            if (node.parent != ROOT && snapshot.nodes[node.parent as usize].flags & DELETED != 0)
                || targets.get(&node.parent).is_some_and(|names| names.contains(table.name(&node))) {
                snapshot.nodes[index].flags |= DELETED;
            }
        }
        directories.retain(|_, id| snapshot.nodes[*id as usize].flags & DELETED == 0);
        for path in &minimal {
            if !self.current(generation) { return Ok(self.status()); }
            if !allowed_event_path(path, &config, &files, &own_directory) { continue; }
            let parent = if config.roots.iter().any(|root| root.path == *path) { ROOT }
                else { Path::new(path).parent().and_then(|parent| parent.to_str()).and_then(|parent| directories.get(parent)).copied().unwrap_or(ROOT) };
            self.scan(path, parent, &config, &files, generation, &mut snapshot, &mut directories)?;
        }
        // Tombstones preserve row IDs within a batch; compact after a quarter of
        // the table has been removed so rename-heavy directories stay bounded.
        if snapshot.nodes.iter().filter(|node| node.flags & DELETED != 0).count() > snapshot.nodes.len() / 4 {
            snapshot.compact()?;
            let compacted = Table::Owned(snapshot);
            directories = compacted.directories();
            let Table::Owned(snapshot) = compacted else { unreachable!() };
            return self.publish(snapshot, directories, generation, replaying, None);
        }
        self.publish(snapshot, directories, generation, replaying, Some(minimal))
    }

    fn publish(&self, snapshot: Snapshot, directories: HashMap<String, u32>, generation: u64, replaying: bool, changes: Option<Vec<String>>) -> Result<FolderIndexStatus, SearchError> {
        let count = snapshot.nodes.iter().filter(|node| node.flags & DELETED == 0).count() as u64;
        let mut state = self.state.lock().expect("index state");
        if !self.current(generation) { return Ok(self.status_locked(&state)); }
        if let Some(paths) = changes {
            if let Some((_, pending)) = &mut state.content_delta { pending.extend(paths); }
        } else { state.content_delta = None; }
        state.table = Some(Arc::new(Table::Owned(snapshot)));
        state.directories = Some(directories);
        state.dirty = true;
        state.entry_count = count; state.ready = true; state.needs_rebuild = false; state.replaying = replaying;
        Ok(self.status_locked(&state))
    }

    pub fn flush(&self, generation: u64, wait_for_writer: bool) -> Result<bool, SearchError> {
        let _writer = if wait_for_writer { self.writer.lock().expect("index writer") } else {
            match self.writer.try_lock() {
                Ok(writer) => writer,
                Err(std::sync::TryLockError::WouldBlock) => return Ok(false),
                Err(std::sync::TryLockError::Poisoned(_)) => panic!("index writer poisoned"),
            }
        };
        self.flush_locked(generation)
    }

    fn flush_locked(&self, generation: u64) -> Result<bool, SearchError> {
        let table = {
            let state = self.state.lock().expect("index state");
            if !self.current(generation) || !state.dirty { return Ok(true); }
            state.table.clone().expect("dirty index table")
        };
        // Only publish creates dirty tables, and it always owns the snapshot.
        // Serialize its checkpoint together with its records, never status alone.
        let Table::Owned(snapshot) = table.as_ref() else { unreachable!("dirty mapped index") };
        let bytes = rkyv::to_bytes::<rkyv::rancor::Error>(snapshot).map_err(error)?;
        if !self.current(generation) { return Ok(true); }
        std::fs::create_dir_all(&self.directory).map_err(error)?;
        let temporary = self.directory.join(format!("snapshot-{generation}.pending"));
        let mut file = OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&temporary).map_err(error)?;
        file.write_all(&bytes).map_err(error)?;
        file.sync_all().map_err(error)?;
        drop(file);
        {
            let state = self.state.lock().expect("index state");
            if !self.current(generation) {
                drop(state);
                std::fs::remove_file(temporary).map_err(error)?;
                return Ok(true);
            }
            std::fs::rename(&temporary, self.directory.join("snapshot.rkyv")).map_err(error)?;
        }
        File::open(&self.directory).and_then(|directory| directory.sync_all()).map_err(error)?;
        let mut state = self.state.lock().expect("index state");
        if self.current(generation) { state.dirty = false; }
        Ok(true)
    }

    /// File search windows page through all matches. Other contexts retain the best
    /// `RESULT_LIMIT` matches plus history matches, which have their own ranking.
    pub fn query(&self, query: &ParsedQuery, files: &FileConfig, options: Option<&FileSearchOptions>, history: &HashSet<String>,
        now: i64, cancelled: &AtomicBool) -> (u64, Vec<(Candidate, IndexedMatch)>) {
        let (generation, table) = {
            let state = self.state.lock().expect("index state");
            (self.generation(), state.table.clone())
        };
        let Some(table) = table else { return (generation, Vec::new()); };
        // Only file search windows pass options; elsewhere any filter keeps the historical index recall.
        let conditions = if options.is_some() { files.browses(query, options) } else { !query.filters.is_empty() || query.has_anchor() };
        if query.path_groups.is_empty() && !conditions && query.filename_words.iter().all(|word| word.chars().count() < 2) {
            // Spotlight recall skips the same queries: a lone character matches most of the index.
            return (generation, Vec::new());
        }
        let required = query.filename_words.iter().fold(0, |mask, word| mask | letter_mask(word));
        let criteria = options.and_then(|options| options.criteria.as_ref());
        if criteria.is_some_and(|criteria| !criteria.has_index_anchor() && criteria.needs_metadata()) { return (generation, Vec::new()); }
        let hide_low = options.is_some_and(|options| !options.include_uncommon);
        let browse = query.filters.is_empty() && !query.has_anchor() && query.filename_words.iter().all(|word| word.chars().count() < 2);
        let sidebar = options.filter(|o| browse && o.modified_within_days.is_none()).map(|o| files.sidebar_queries(o)).unwrap_or_default();
        let needs_size = query.needs_size() || options.is_some_and(|o| o.sort == crate::FileSearchSort::Size)
            || files.filters.iter().any(|f| files.prepare(&format!("{}:", f.keyword)).needs_size());
        let modified_since = options.filter(|_| browse || !query.filters.is_empty()).and_then(|options| options.modified_within_days)
            .map(|days| now.saturating_sub(i64::from(days) * 86400));
        let matcher = IndexedNameMatcher::new(query);
        let opened_names: HashSet<_> = history.iter().filter_map(|p| p.rsplit('/').next()).collect();
        let chunks: Option<Vec<_>> = (0..table.len().div_ceil(QUERY_CHUNK)).into_par_iter().map(|chunk| {
            let mut kept = Vec::new();
            let mut ranked = Vec::new();
            for index in chunk * QUERY_CHUNK..((chunk + 1) * QUERY_CHUNK).min(table.len()) {
                if index % 64 == 0 && (cancelled.load(Ordering::Acquire) || !self.current(generation)) { return None; }
                let node = table.node(index);
                if node.flags & DELETED != 0 || node.letters & required != required { continue; }
                let modified_at = (node.mtime != 0).then_some(i64::from(node.mtime));
                if modified_since.is_some_and(|since| !modified_at.is_some_and(|time| time >= since)) { continue; }
                let size = u64::try_from(node.size).ok();
                if (!query.needs_size() || size.is_some()) && !query.accepts_metadata(modified_at, size, node.flags & DIRECTORY != 0) { continue; }
                let stored_name = table.name(&node);
                let name = if node.parent == ROOT { Path::new(stored_name).file_name().and_then(|name| name.to_str()).unwrap_or(stored_name) } else { stored_name };
                if !query.accepts_name(name, node.flags & DIRECTORY != 0) { continue; }
                let mut path = None;
                if !matcher.contiguous(name) {
                    // A previous selection can still match an abbreviation even if its visit aged out.
                    if !opened_names.contains(name) { continue; }
                    let full = table.path(index);
                    if !history.contains(&full) { continue; }
                    path = Some(full);
                }
                let Some(filename) = matcher.matched(name) else { continue; };
                let filename = if let Some(criteria) = criteria {
                    let Some(filename) = criteria.filename_match(name) else { continue; };
                    filename
                } else { filename };
                let matched = IndexedMatch { filename, hidden: node.flags & HIDDEN != 0 };
                let mut candidate = empty_candidate(path.unwrap_or_else(|| table.path(index)), name.to_owned(), node.flags & DIRECTORY != 0, modified_at);
                if !candidate.is_folder {
                    candidate.size_bytes = size;
                    if criteria.is_none() && candidate.size_bytes.is_none() && needs_size {
                        candidate.size_bytes = std::fs::metadata(&candidate.path).ok().map(|m| m.len());
                    }
                }
                if !sidebar.is_empty() && !sidebar.iter().any(|q| files.matches_filter(&candidate, q, now)) { continue; }
                if criteria.is_some_and(|criteria| !criteria.accepts_base(&candidate)) { continue; }
                let hide_low = hide_low && !criteria.is_some_and(|criteria| files.explicitly_includes_uncommon(&candidate, criteria));
                let Some(order) = files.file_order(&candidate, query, now, hide_low, matched.hidden) else { continue; };
                if let Some(criteria) = criteria {
                    crate::file_metadata::enrich(&mut candidate, criteria);
                    if !criteria.accepts(&candidate, None) { continue; }
                }
                if history.contains(&candidate.path) { kept.push((candidate, matched)); }
                else {
                    let rank = (order, matched.filename.score, candidate.modified_at);
                    ranked.push((candidate, matched, rank));
                }
            }
            Some((kept, ranked))
        }).collect();
        let Some(chunks) = chunks else { return (generation, Vec::new()); };
        let (mut kept, mut ranked) = (Vec::new(), Vec::new());
        for (chunk_kept, chunk_ranked) in chunks { kept.extend(chunk_kept); ranked.extend(chunk_ranked); }
        if options.is_none() && ranked.len() > RESULT_LIMIT {
            ranked.select_nth_unstable_by(RESULT_LIMIT - 1, |left, right| {
                right.2.cmp(&left.2).then_with(|| left.0.path.cmp(&right.0.path))
            });
            ranked.truncate(RESULT_LIMIT);
        }
        kept.extend(ranked.into_iter().map(|(candidate, matched, _)| (candidate, matched)));
        (generation, kept)
    }
}

// Directory reads block in the kernel. A pool of their own keeps a rebuild from
// starving queries, which match on the global pool.
fn scan_pool() -> &'static rayon::ThreadPool {
    static POOL: OnceLock<rayon::ThreadPool> = OnceLock::new();
    POOL.get_or_init(|| rayon::ThreadPoolBuilder::new().thread_name(|index| format!("lightpath-index-scan-{index}"))
        .build().expect("index scan pool"))
}

// getattrlistbulk(2) attribute bit and vnode types that libc does not export.
const ATTR_CMN_ERROR: u32 = 0x2000_0000;
const VDIR: u32 = 2;
const VLNK: u32 = 5;

thread_local! {
    static ATTRIBUTE_BUFFER: RefCell<Vec<u8>> = RefCell::new(vec![0; 256 * 1024]);
}

fn field<T: Copy>(record: &[u8], offset: usize) -> Option<T> {
    let bytes = record.get(offset..offset.checked_add(size_of::<T>())?)?;
    // Attribute records are only 4-byte aligned.
    Some(unsafe { std::ptr::read_unaligned(bytes.as_ptr().cast()) })
}

struct Listed { name: String, flags: u8, mtime: u32, size: i64, directory: Option<(Vec<u8>, String)> }

struct Walk<'a> {
    index: &'a FolderIndex,
    generation: u64,
    config: &'a FolderIndexConfig,
    files: &'a FileConfig,
    own_directory: String,
    device: u64,
    output: Mutex<(&'a mut Snapshot, &'a mut HashMap<String, u32>)>,
    failure: Mutex<Option<SearchError>>,
}

impl Walk<'_> {
    // Publishes a directory's entries before reading any subdirectory, so every row
    // follows its parent. An unreadable directory keeps its own row and gets no children.
    fn read<'s>(&'s self, scope: &rayon::Scope<'s>, raw: Vec<u8>, path: String, id: u32, hidden: bool) {
        if !self.index.current(self.generation) || self.failure.lock().expect("scan failure").is_some() { return; }
        let listed = self.list(&raw, &path, hidden);
        let mut subdirectories = Vec::new();
        {
            let mut output = self.output.lock().expect("scan output");
            let (snapshot, directories) = &mut *output;
            for entry in listed {
                if entry.directory.as_ref().is_some_and(|(_, path)| directories.contains_key(path)) { continue; }
                let child = match snapshot.push(id, &entry.name, entry.flags, entry.mtime, entry.size) {
                    Ok(child) => child,
                    Err(failure) => { *self.failure.lock().expect("scan failure") = Some(failure); return; },
                };
                if let Some((raw, path)) = entry.directory {
                    directories.insert(path.clone(), child);
                    subdirectories.push((raw, path, child, entry.flags & HIDDEN != 0));
                }
            }
        }
        for (raw, path, child, hidden) in subdirectories {
            scope.spawn(move |scope| self.read(scope, raw, path, child, hidden));
        }
    }

    fn list(&self, raw: &[u8], path: &str, hidden: bool) -> Vec<Listed> {
        let mut listed = Vec::new();
        let Ok(c_path) = CString::new(raw) else { return listed; };
        let descriptor = unsafe { libc::open(c_path.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC) };
        if descriptor < 0 { return listed; }
        let mut request = libc::attrlist { bitmapcount: libc::ATTR_BIT_MAP_COUNT, reserved: 0,
            commonattr: libc::ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | libc::ATTR_CMN_NAME | libc::ATTR_CMN_OBJTYPE
                | libc::ATTR_CMN_MODTIME | libc::ATTR_CMN_FLAGS,
            volattr: 0, dirattr: libc::ATTR_DIR_MOUNTSTATUS, fileattr: libc::ATTR_FILE_DATALENGTH, forkattr: 0 };
        ATTRIBUTE_BUFFER.with_borrow_mut(|buffer| loop {
            let count = unsafe { libc::getattrlistbulk(descriptor, &mut request as *mut libc::attrlist as *mut libc::c_void,
                buffer.as_mut_ptr().cast(), buffer.len(), 0) };
            if count < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted { continue; }
            if count <= 0 { break; }
            let mut offset = 0;
            for _ in 0..count {
                let Some(length) = field::<u32>(buffer, offset).map(|length| length as usize) else { break; };
                let Some(record) = buffer.get(offset..offset + length) else { break; };
                if let Some(entry) = self.entry(record, raw, path, hidden) { listed.push(entry); }
                offset += length;
            }
        });
        unsafe { libc::close(descriptor) };
        listed
    }

    // Fields follow the returned-attribute set in bit order, common before directory ones.
    fn entry(&self, record: &[u8], raw: &[u8], path: &str, hidden: bool) -> Option<Listed> {
        let returned: libc::attribute_set_t = field(record, 4)?;
        let mut offset = 4 + size_of::<libc::attribute_set_t>();
        if returned.commonattr & ATTR_CMN_ERROR != 0 {
            if field::<u32>(record, offset)? != 0 { return None; }
            offset += 4;
        }
        if returned.commonattr & libc::ATTR_CMN_NAME == 0 || returned.commonattr & libc::ATTR_CMN_OBJTYPE == 0 { return None; }
        let reference: libc::attrreference_t = field(record, offset)?;
        let start = offset.checked_add_signed(reference.attr_dataoffset as isize)?;
        let raw_name = record.get(start..start.checked_add(reference.attr_length as usize)?)?.split(|byte| *byte == 0).next()?;
        offset += size_of::<libc::attrreference_t>();
        let kind: u32 = field(record, offset)?;
        offset += 4;
        let mut mtime = 0;
        if returned.commonattr & libc::ATTR_CMN_MODTIME != 0 {
            mtime = field::<i64>(record, offset)?.clamp(0, i64::from(u32::MAX)) as u32;
            offset += size_of::<libc::timespec>();
        }
        let mut file_flags = 0;
        if returned.commonattr & libc::ATTR_CMN_FLAGS != 0 {
            file_flags = field::<u32>(record, offset)?;
            offset += 4;
        }
        let mount_point = returned.dirattr & libc::ATTR_DIR_MOUNTSTATUS != 0
            && field::<u32>(record, offset)? & libc::DIR_MNTSTATUS_MNTPOINT != 0;

        if returned.dirattr & libc::ATTR_DIR_MOUNTSTATUS != 0 { offset += 4; }
        let size = if returned.fileattr & libc::ATTR_FILE_DATALENGTH != 0 { field::<i64>(record, offset)? } else { -1 };
        let name = std::str::from_utf8(raw_name).ok()?;
        let name: String = if name.is_ascii() { name.to_owned() } else { name.nfc().collect() };
        let is_directory = kind == VDIR;
        let child = if path == "/" { format!("/{name}") } else { format!("{path}/{name}") };
        if within(&child, &self.own_directory) { return None; }
        if is_directory && self.config.excluded_directory_names.contains(&name) { return None; }
        let mut raw_child = raw.to_vec();
        raw_child.push(b'/');
        raw_child.extend_from_slice(raw_name);
        // A mount point reports the covered directory's device; only an lstat sees the mounted volume.
        if mount_point && std::fs::symlink_metadata(OsStr::from_bytes(&raw_child)).is_ok_and(|metadata| metadata.dev() != self.device) {
            return None;
        }
        if self.files.priority(&empty_candidate(child.clone(), name.clone(), is_directory, None)) == PriorityLevel::NoIndex { return None; }
        let hidden = hidden || name.starts_with('.') || file_flags & libc::UF_HIDDEN != 0;
        let flags = if is_directory { DIRECTORY } else { 0 } | if kind == VLNK { SYMLINK } else { 0 } | if hidden { HIDDEN } else { 0 };
        Some(Listed { name, flags, mtime, size, directory: is_directory.then_some((raw_child, child)) })
    }
}

fn config_key(config: &FolderIndexConfig, files: &FileConfig) -> String {
    format!("{:?}\n{}", config, files.index_fingerprint)
}

fn empty_candidate(path: String, name: String, is_folder: bool, modified_at: Option<i64>) -> Candidate {
    Candidate { path, name, is_folder, content_types: Vec::new(), modified_at, last_used_at: None, use_count: 0 , ..Default::default() }
}

fn allowed_event_path(path: &str, config: &FolderIndexConfig, files: &FileConfig, own_directory: &str) -> bool {
    if within(path, own_directory) { return false; }
    let Some(root) = config.roots.iter().filter(|root| within(path, &root.path)).max_by_key(|root| root.path.len()) else { return false; };
    let root_device = std::fs::symlink_metadata(&root.path).ok().map(|metadata| metadata.dev());
    let mut current = Path::new(path);
    loop {
        let name = current.file_name().and_then(|name| name.to_str()).unwrap_or("");
        if let Ok(metadata) = std::fs::symlink_metadata(current) {
            if current != Path::new(path) && metadata.is_symlink() { return false; }
            if metadata.is_dir() && (config.excluded_directory_names.iter().any(|excluded| excluded == name)
                || root_device.is_some_and(|device| metadata.dev() != device)) { return false; }
            let candidate = empty_candidate(current.to_string_lossy().into_owned(), name.to_owned(), metadata.is_dir(), None);
            if files.priority(&candidate) == PriorityLevel::NoIndex { return false; }
        }
        if current == Path::new(&root.path) { return true; }
        let Some(parent) = current.parent() else { return false; };
        current = parent;
    }
}

#[cfg(target_os = "macos")]
fn metadata_hidden(metadata: &std::fs::Metadata) -> bool {
    use std::os::macos::fs::MetadataExt;
    metadata.st_flags() & 0x00008000 != 0 // UF_HIDDEN, sys/stat.h
}

#[cfg(not(target_os = "macos"))]
fn metadata_hidden(_: &std::fs::Metadata) -> bool { false }

#[cfg(test)]
mod tests {
    use super::*;

    // Condition browsing must not recall empty input, a category spanning all files, or outside the window.
    #[test]
    fn empty_query_recalls_index_by_category_or_date_and_prepares_spotlight() {
        let index = FolderIndex::new("/tmp/lightpath-condition-index-test");
        let mut snapshot = Snapshot::new(String::new(), 0);
        let root = snapshot.push(ROOT, "/reports", DIRECTORY, 0, -1).unwrap();
        snapshot.push(root, "report.pdf", 0, 100000, -1).unwrap();
        snapshot.push(root, "old.pdf", 0, 1, -1).unwrap();
        snapshot.push(root, "note.txt", 0, 100000, -1).unwrap();
        index.state.lock().unwrap().table = Some(Arc::new(Table::Owned(snapshot)));
        let files = FileConfig::new(&crate::SearchConfig { keywords: Vec::new(), priority_rules: Vec::new(), home_path: "/Users/test".into(),
            filters: vec![crate::SearchFilter { keyword: "pdf".into(), title: "PDF".into(), search_for_files: true, search_for_folders: false,
                extensions: vec!["pdf".into()], search_in_folders: Vec::new(), extra_query: String::new(), modified_within_days: None },
                crate::SearchFilter { keyword: "file".into(), title: "File".into(), search_for_files: true, search_for_folders: false,
                extensions: Vec::new(), search_in_folders: Vec::new(), extra_query: String::new(), modified_within_days: None }] }).unwrap();
        for (text, days, expected) in [("", None, vec![]), ("pdf:", None, vec!["old.pdf", "report.pdf"]), ("file:", None, vec![]),
            ("", Some(1), vec!["note.txt", "report.pdf"]), ("pdf:", Some(1), vec!["report.pdf"]), ("file:", Some(1), vec!["note.txt", "report.pdf"])] {
            let options = FileSearchOptions { modified_within_days: days, ..FileSearchOptions::default() };
            let parsed = files.prepare(text);
            let (_, matches) = index.query(&parsed, &files, Some(&options), &HashSet::new(), 100001, &AtomicBool::new(false));
            let mut names: Vec<_> = matches.into_iter().map(|(candidate, _)| candidate.name).collect();
            names.sort();
            assert_eq!(names, expected);
            assert_eq!(files.spotlight_query(&parsed, Some(&options), true).is_some(), !expected.is_empty());
        }
        assert!(files.spotlight_query(&files.prepare("pdf:"), None, false).is_none());
    }

    // Later candidate-selection optimizations must preserve every match for window pagination.
    #[test]
    fn file_search_window_retains_all_index_matches() {
        let index = FolderIndex::new("/tmp/lightpath-window-index-test");
        let mut snapshot = Snapshot::new(String::new(), 0);
        let root = snapshot.push(ROOT, "/reports", DIRECTORY, 0, -1).unwrap();
        let expected: HashSet<_> = (0..3072).map(|number| {
            let name = format!("风控报告-{number}.pdf");
            snapshot.push(root, &name, 0, 0, -1).unwrap();
            format!("/reports/{name}")
        }).collect();
        snapshot.push(root, "说明.txt", 0, 0, -1).unwrap();
        index.state.lock().unwrap().table = Some(Arc::new(Table::Owned(snapshot)));
        let files = FileConfig::empty();
        let options = FileSearchOptions::default();
        for text in [".pdf", "风控 .pdf"] {
            let (_, matches) = index.query(&crate::query::parse(text), &files, Some(&options),
                &HashSet::new(), 0, &AtomicBool::new(false));
            assert_eq!(matches.into_iter().map(|(candidate, _)| candidate.path).collect::<HashSet<_>>(), expected);
        }
    }
}
