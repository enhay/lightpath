use crate::files::{normalize_path, within, FileConfig, FileOrder, IndexedMatch, IndexedNameMatcher};
use crate::index_cache::{self, error, Mapping, Origin};
use crate::matcher::letter_mask;
use crate::query::ParsedQuery;
use crate::{Candidate, FileSearchOptions, FolderIndexConfig, FolderIndexEvent, FolderIndexStatus, PriorityLevel, SearchError};
use rayon::prelude::*;
use rkyv::{Archive, Deserialize, Serialize};
use rkyv::vec::{ArchivedVec, VecResolver};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::{CString, OsStr};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::UNIX_EPOCH;
use unicode_normalization::UnicodeNormalization;

const SNAPSHOT_VERSION: u32 = 5;
const SKIPPED_DIRECTORY_NAMES: &[&str] = &["build", "target", "dist", "site-packages"];
const SKIPPED_HOME_PATHS: &[&str] = &["/Library/Caches", "/Library/pnpm/store", "/go/pkg/mod"];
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
        Self { version: SNAPSHOT_VERSION, config_key, event_id, nodes: Vec::new(), names: Vec::new() }
    }

    fn push(&mut self, parent: u32, name: &str, flags: u8, mtime: u32, size: i64) -> Result<u32, SearchError> {
        let id = u32::try_from(self.nodes.len()).map_err(error)?;
        if id == ROOT { return Err(error("索引条目超出表容量")); }
        let name_offset = u32::try_from(self.names.len()).map_err(error)?;
        let name_len = u32::try_from(name.len()).map_err(error)?;
        name_offset.checked_add(name_len).ok_or_else(|| error("索引名称池超出容量"))?;
        self.names.extend_from_slice(name.as_bytes());
        self.nodes.push(Node { parent, name_offset, name_len, flags, mtime, size, letters: letter_mask(name) });
        Ok(id)
    }

}

#[derive(Archive, Serialize, Deserialize)]
struct FolderDelta {
    origin: Origin,
    rows: Snapshot,
    removed: Vec<u32>,
}

// Rows keep their IDs until compaction. Readers share the mapped base while
// changes append to its node and name spaces and hide superseded base rows.
#[derive(Clone)]
struct Table {
    base: Option<Arc<Mapping>>,
    delta: Snapshot,
    removed: Vec<u64>,
}

impl Table {
    fn new(snapshot: Snapshot) -> Self { Self { base: None, delta: snapshot, removed: Vec::new() } }

    fn archived(&self) -> Option<&ArchivedSnapshot> {
        // load() validated the archive and parent/name invariants before publication.
        self.base.as_ref().map(|base| unsafe { rkyv::access_unchecked::<ArchivedSnapshot>(&base.bytes) })
    }
    fn len(&self) -> usize {
        self.archived().map_or(0, |base| base.nodes.len()) + self.delta.nodes.len()
    }
    fn name_bytes(&self) -> usize {
        self.archived().map_or(0, |base| base.names.len()) + self.delta.names.len()
    }
    fn node(&self, index: usize) -> Node {
        let Some(base) = self.archived() else { return self.delta.nodes[index].clone(); };
        let Some(node) = base.nodes.get(index) else { return self.delta.nodes[index - base.nodes.len()].clone(); };
        let deleted = self.removed[index / 64] & (1 << (index % 64)) != 0;
        Node {
            parent: node.parent.to_native(), name_offset: node.name_offset.to_native(),
            name_len: node.name_len.to_native(), flags: node.flags | if deleted { DELETED } else { 0 },
            mtime: node.mtime.to_native(), letters: node.letters.to_native(), size: node.size.to_native(),
        }
    }
    fn name(&self, node: &Node) -> &str {
        let offset = node.name_offset as usize;
        let (names, start): (&[u8], usize) = match self.archived() {
            Some(base) if offset < base.names.len() => (&base.names, offset),
            Some(base) => (&self.delta.names, offset - base.names.len()),
            None => (&self.delta.names, offset),
        };
        std::str::from_utf8(&names[start..start + node.name_len as usize]).expect("validated UTF-8 pool")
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
    fn append(&mut self, batch: Snapshot, removed: &[u32]) {
        let base_len = self.archived().map_or(0, |base| base.nodes.len());
        for &id in removed {
            let i = id as usize;
            if i < base_len { self.removed[i / 64] |= 1 << (i % 64); }
            else { self.delta.nodes[i - base_len].flags |= DELETED; }
        }
        self.delta.event_id = batch.event_id;
        self.delta.nodes.extend(batch.nodes);
        self.delta.names.extend(batch.names);
    }

    // Compact either the whole table or only the mutable tail. Parents in
    // the immutable prefix keep their IDs when writing a small checkpoint.
    fn compact(&self, first_node: usize, first_byte: usize) -> Snapshot {
        let mut compact = Snapshot::new(self.delta.config_key.clone(), self.delta.event_id);
        let mut moved = vec![ROOT; self.len() - first_node];
        for i in first_node..self.len() {
            let mut node = self.node(i);
            if node.flags & DELETED != 0 { continue; }
            let name = self.name(&node);
            if node.parent != ROOT && node.parent as usize >= first_node {
                node.parent = moved[node.parent as usize - first_node];
            }
            node.name_offset = (first_byte + compact.names.len()) as u32;
            moved[i - first_node] = (first_node + compact.nodes.len()) as u32;
            compact.names.extend_from_slice(name.as_bytes());
            compact.nodes.push(node);
        }
        compact
    }

    fn validate(archived: &ArchivedSnapshot, first_node: usize, first_byte: usize) -> Result<(), SearchError> {
        if archived.version.to_native() != SNAPSHOT_VERSION { return Err(error("索引快照版本不兼容，请重建索引")); }
        if archived.nodes.len() + first_node > ROOT as usize || archived.names.len() + first_byte > u32::MAX as usize {
            return Err(error("索引快照超出表容量"));
        }
        archived.nodes.par_iter().enumerate().with_min_len(QUERY_CHUNK).try_for_each(|(index, node)| {
            let parent = node.parent.to_native();
            if parent != ROOT && parent as usize >= first_node + index { return Err(error("索引快照父节点无效")); }
            let start = (node.name_offset.to_native() as usize).checked_sub(first_byte).ok_or_else(|| error("索引快照名称范围无效"))?;
            let length = node.name_len.to_native() as usize;
            let end = start.checked_add(length).ok_or_else(|| error("索引快照名称范围无效"))?;
            let name = archived.names.get(start..end).ok_or_else(|| error("索引快照名称范围无效"))?;
            let name = std::str::from_utf8(name).map_err(error)?;
            if name.is_empty() || name.contains('\0') || (parent == ROOT && !name.starts_with('/'))
                || (parent != ROOT && (name.contains('/') || name == "." || name == "..")) {
                return Err(error("索引快照名称无效"));
            }
            Ok(())
        })
    }

    fn load(path: &Path) -> Result<Self, SearchError> {
        let mapping = Mapping::open(path)?;
        let archived = rkyv::access::<ArchivedSnapshot, rkyv::rancor::Error>(&mapping.bytes).map_err(error)?;
        Self::validate(archived, 0, 0)?;
        let delta = Snapshot::new(archived.config_key.to_string(), archived.event_id.to_native());
        let removed = vec![0; archived.nodes.len().div_ceil(64)];
        Ok(Self { base: Some(Arc::new(mapping)), delta, removed })
    }

    fn restore_delta(&mut self, path: &Path) -> Result<(), SearchError> {
        let mapping = Mapping::open(path)?;
        let saved = rkyv::access::<ArchivedFolderDelta, rkyv::rancor::Error>(mapping.delta()?).map_err(error)?;
        let base = self.base.as_ref().expect("mapped base");
        if saved.origin != base.origin || saved.rows.config_key.as_str() != self.delta.config_key
            || saved.rows.event_id.to_native() < self.delta.event_id { return Ok(()); }
        let base_len = self.len();
        Self::validate(&saved.rows, base_len, self.name_bytes())?;
        if saved.removed.iter().any(|id| id.to_native() as usize >= base_len) { return Err(error("索引移除记录无效")); }
        // Publish the event position only after validating the complete change set.
        self.delta = rkyv::deserialize::<Snapshot, rkyv::rancor::Error>(&saved.rows).map_err(error)?;
        for id in saved.removed.iter().map(|id| id.to_native() as usize) {
            self.removed[id / 64] |= 1 << (id % 64);
        }
        Ok(())
    }

    fn checkpoint(&self) -> Option<FolderDelta> {
        let base = self.archived()?;
        let threshold = (base.nodes.len() / 8).max(128);
        if self.delta.nodes.len() >= threshold && self.delta.nodes.iter().filter(|n| n.flags & DELETED == 0).count() >= threshold {
            return None;
        }
        // A bitset is faster during search. On disk store only superseded row IDs.
        let mut removed = Vec::new();
        for (index, &word) in self.removed.iter().enumerate() {
            let mut bits = word;
            while bits != 0 {
                removed.push((index * 64) as u32 + bits.trailing_zeros());
                bits &= bits - 1;
            }
        }
        let rows = self.compact(base.nodes.len(), base.names.len());
        Some(FolderDelta { origin: self.base.as_ref().unwrap().origin, rows, removed })
    }
}

// Write the same v4 snapshot directly from the two row ranges. Joining them
// in a temporary Snapshot costs another full index worth of resident memory.
impl Archive for Table {
    type Archived = ArchivedSnapshot;
    type Resolver = SnapshotResolver;

    fn resolve(&self, resolver: SnapshotResolver, out: rkyv::Place<ArchivedSnapshot>) {
        rkyv::munge::munge!(let ArchivedSnapshot { version, config_key, event_id, nodes, names } = out);
        self.delta.version.resolve(resolver.version, version);
        self.delta.config_key.resolve(resolver.config_key, config_key);
        self.delta.event_id.resolve(resolver.event_id, event_id);
        ArchivedVec::resolve_from_len(self.len(), resolver.nodes, nodes);
        ArchivedVec::resolve_from_len(self.name_bytes(), resolver.names, names);
    }
}

impl<S> Serialize<S> for Table
where
    S: rkyv::rancor::Fallible + rkyv::ser::Allocator + rkyv::ser::Writer + ?Sized,
    S::Error: rkyv::rancor::Source,
{
    fn serialize(&self, serializer: &mut S) -> Result<SnapshotResolver, S::Error> {
        let config_key = self.delta.config_key.serialize(serializer)?;
        // Nodes are fixed-size records with no out-of-line fields.
        let nodes = ArchivedVec::serialize_from_unknown_length_iter(&mut (0..self.len()).map(|i| self.node(i)), serializer)?;
        let names = VecResolver::from_pos(serializer.pos());
        if let Some(base) = self.archived() { serializer.write(&base.names)?; }
        serializer.write(&self.delta.names)?;
        Ok(SnapshotResolver { version: (), config_key, event_id: (), nodes, names })
    }
}

// Only the event writer needs reverse links. Cache row IDs instead of all
// absolute paths, and visit only siblings and the subtrees being replaced.
#[derive(Default)]
struct Children(HashMap<u32, Vec<u32>>);

impl Children {
    fn build(table: &Table) -> (Self, u64) {
        let mut children = Self::default();
        let mut count = 0;
        let mut live = (0..table.len()).filter_map(|i| {
            let node = table.node(i);
            (node.flags & DELETED == 0).then_some((node.parent, i as u32))
        }).peekable();
        // The walker emits siblings together. Resolve their parent only once per run.
        while let Some((parent, id)) = live.next() {
            let siblings = children.0.entry(parent).or_default();
            siblings.push(id);
            count += 1;
            while let Some((_, id)) = live.next_if(|(p, _)| *p == parent) {
                siblings.push(id);
                count += 1;
            }
        }
        (children, count)
    }

    // Coalesced creation events may name a file under a directory we have
    // never seen. Start the rescan at the first missing component.
    fn locate(&self, table: &Table, path: &str, config: &FolderIndexConfig) -> (String, u32) {
        let root = self.0.get(&ROOT).into_iter().flatten().filter_map(|&id| {
            let name = table.name(&table.node(id as usize));
            within(path, name).then_some((name, id))
        }).max_by_key(|(name, _)| name.len());
        let Some((name, mut parent)) = root else {
            let root = config.roots.iter().find(|r| within(path, &r.path)).expect("event in configured root");
            return (root.path.clone(), ROOT);
        };
        if path == name { return (path.to_owned(), ROOT); }
        let mut rest = path[name.len()..].trim_start_matches('/');
        while let Some((component, tail)) = rest.split_once('/') {
            let child = self.0.get(&parent).and_then(|items| items.iter().find(|&&id| {
                let node = table.node(id as usize);
                node.flags & DIRECTORY != 0 && table.name(&node) == component
            }));
            let Some(&id) = child else { return (path[..path.len() - tail.len() - 1].to_owned(), parent); };
            parent = id;
            rest = tail;
        }
        (path.to_owned(), parent)
    }

    fn remove(&mut self, table: &Table, targets: &HashMap<u32, HashSet<&str>>) -> Vec<u32> {
        let mut removed = Vec::new();
        for (parent, names) in targets {
            if let Some(items) = self.0.get_mut(parent) {
                items.retain(|&id| {
                    if !names.contains(table.name(&table.node(id as usize))) { return true; }
                    removed.push(id);
                    false
                });
            }
        }
        let mut cursor = 0;
        while cursor < removed.len() {
            if let Some(children) = self.0.remove(&removed[cursor]) { removed.extend(children); }
            cursor += 1;
        }
        removed
    }
}

struct IndexState {
    config: Option<FolderIndexConfig>,
    files: Arc<FileConfig>,
    table: Option<Arc<Table>>,
    children: Option<Children>,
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
                children: None, dirty: false, ready: false, needs_rebuild: false, replaying: true, entry_count: 0, content_delta: None }), writer: Mutex::new(()),
        }
    }
    pub fn generation(&self) -> u64 { self.generation.load(Ordering::Acquire) }
    fn current(&self, generation: u64) -> bool { self.generation() == generation }
    pub fn status(&self) -> FolderIndexStatus {
        let state = self.state.lock().expect("index state");
        self.status_locked(&state)
    }
    fn status_locked(&self, state: &IndexState) -> FolderIndexStatus {
        FolderIndexStatus { generation: self.generation(), event_id: state.table.as_ref().map_or(0, |table| table.delta.event_id),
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
            state.children = None;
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
            *state = IndexState { config: Some(config.clone()), files, table: None, children: None, dirty: false, ready: false,
                needs_rebuild: config.enabled, replaying: true, entry_count: 0, content_delta: None };
        }
        if !config.enabled { return Ok(self.status()); }
        let snapshot = self.directory.join("snapshot.rkyv");
        // A corrupt or obsolete derived index is rebuilt from the filesystem;
        // never expose unchecked bytes or block the explicit rebuild command.
        let table = if snapshot.exists() { Table::load(&snapshot).ok() } else { None };
        if let Some(mut table) = table.filter(|table| table.delta.config_key == key) {
            // Corrupt or missing deltas replay from the main snapshot's earlier FSEvents position.
            let _ = table.restore_delta(&snapshot.with_extension("delta"));
            let (children, entry_count) = Children::build(&table);
            let mut state = self.state.lock().expect("index state");
            if self.current(generation) {
                state.table = Some(Arc::new(table)); state.children = Some(children); state.ready = true; state.needs_rebuild = false; state.entry_count = entry_count;
            }
        }
        Ok(self.status())
    }

    pub fn rebuild(&self, generation: u64, event_id: u64) -> Result<FolderIndexStatus, SearchError> {
        let _writer = self.writer.lock().expect("index writer");
        let Some((config, files, _)) = self.inputs(generation) else { return Ok(self.status()); };
        let mut snapshot = Snapshot::new(config_key(&config, &files), event_id);
        let mut scanned = HashSet::new();
        for root in &config.roots {
            self.scan(&root.path, ROOT, None, &config, &files, generation, &mut snapshot, &mut scanned)?;
            if !self.current(generation) { return Ok(self.status()); }
        }
        self.replace(snapshot, generation, true);
        self.flush_locked(generation)?;
        Ok(self.status())
    }

    fn inputs(&self, generation: u64) -> Option<(FolderIndexConfig, Arc<FileConfig>, Option<Arc<Table>>)> {
        let state = self.state.lock().expect("index state");
        let config = state.config.as_ref()?;
        (self.current(generation) && config.enabled).then(|| (config.clone(), state.files.clone(), state.table.clone()))
    }

    fn own_directory(&self) -> String { normalize_path(self.directory.to_str().unwrap_or("")).unwrap_or_default() }

    fn scan(&self, path: &str, parent: u32, base: Option<&Table>, config: &FolderIndexConfig, files: &Arc<FileConfig>, generation: u64,
        snapshot: &mut Snapshot, scanned: &mut HashSet<String>) -> Result<(), SearchError> {
        if !self.current(generation) || scanned.contains(path) { return Ok(()); }
        let root_metadata = match std::fs::symlink_metadata(path) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(failure) => return Err(error(format!("读取索引目录 {path}：{failure}"))),
        };
        let device = root_metadata.dev();
        let own_directory = self.own_directory();
        if within(path, &own_directory) { return Ok(()); }
        let root_name = Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or(path);
        if root_metadata.is_dir() && excluded_directory(config, files, path, root_name, parent == ROOT) { return Ok(()); }
        if files.rule_priority(path, root_name) == Some(PriorityLevel::NoIndex) { return Ok(()); }
        let name = if parent == ROOT { path } else { root_name };
        let mtime = root_metadata.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|time| time.as_secs().min(u64::from(u32::MAX)) as u32).unwrap_or(0);
        let hidden = root_name.starts_with('.') || metadata_hidden(&root_metadata)
            || (parent != ROOT && base.unwrap().node(parent as usize).flags & HIDDEN != 0);
        let flags = if root_metadata.is_dir() { DIRECTORY } else { 0 } | if root_metadata.is_symlink() { SYMLINK } else { 0 }
            | if hidden { HIDDEN } else { 0 };
        let id = snapshot.push(parent, name, flags, mtime, if root_metadata.is_file() { root_metadata.len() as i64 } else { -1 })?;
        if !root_metadata.is_dir() { return Ok(()); }
        let offset = base.map_or(0, Table::len) as u32;
        let id = offset.checked_add(id).ok_or_else(|| error("索引条目超出表容量"))?;
        let walk = Walk { index: self, generation, config, files, own_directory, device,
            offset, output: Mutex::new((snapshot, scanned)), failure: Mutex::new(None) };
        scan_pool().scope(|scope| walk.read(scope, path.as_bytes().to_vec(), path.to_owned(), id, hidden));
        walk.failure.into_inner().expect("scan failure").map_or(Ok(()), Err)
    }

    pub fn apply(&self, generation: u64, events: Vec<FolderIndexEvent>) -> Result<FolderIndexStatus, SearchError> {
        let _writer = self.writer.lock().expect("index writer");
        let Some((config, files, table)) = self.inputs(generation) else { return Ok(self.status()); };
        let Some(table) = table else { return Err(error("增强索引尚未构建")); };
        let previous_replaying = self.state.lock().expect("index state").replaying;
        let replaying = previous_replaying && !events.iter().any(|event| event.flags & HISTORY_DONE != 0);
        let previous_checkpoint = table.delta.event_id;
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
        if affected.is_empty() && !(previous_replaying && !replaying) { return Ok(self.status()); }
        let (cached, count) = {
            let mut state = self.state.lock().expect("index state");
            if !self.current(generation) { return Ok(self.status_locked(&state)); }
            (state.children.take(), state.entry_count)
        };
        // A failed traversal discards the writer's cache, never the searchable table.
        let mut children = cached.unwrap_or_else(|| Children::build(&table).0);
        affected.sort_unstable();
        affected.dedup();
        let mut roots: Vec<_> = affected.iter().map(|path| children.locate(&table, path, &config)).collect();
        // Path ordering groups descendants even when 'a-b' sorts before 'a/b' as bytes.
        roots.sort_unstable_by(|a, b| Path::new(&a.0).cmp(Path::new(&b.0)));
        roots.dedup_by(|child, parent| within(&child.0, &parent.0));
        let mut batch = Snapshot::new(String::new(), checkpoint);
        let mut scanned = HashSet::new();
        let mut targets: HashMap<u32, HashSet<&str>> = HashMap::new();
        for (path, parent) in &roots {
            if !self.current(generation) { return Ok(self.status()); }
            let name = if *parent == ROOT { path.as_str() } else { path.rsplit('/').next().unwrap() };
            targets.entry(*parent).or_default().insert(name);
            if allowed_event_path(path, &config, &files, &own_directory) {
                self.scan(path, *parent, Some(&table), &config, &files, generation, &mut batch, &mut scanned)?;
            }
            for root in config.roots.iter().filter(|root| root.path != *path && within(&root.path, path)) {
                targets.entry(ROOT).or_default().insert(&root.path);
                if allowed_event_path(&root.path, &config, &files, &own_directory) {
                    self.scan(&root.path, ROOT, Some(&table), &config, &files, generation, &mut batch, &mut scanned)?;
                }
            }
        }
        let len = table.len() + batch.nodes.len();
        if len > ROOT as usize { return Err(error("索引条目超出表容量")); }
        if table.name_bytes() + batch.names.len() > u32::MAX as usize { return Err(error("索引名称池超出容量")); }
        let removed = children.remove(&table, &targets);
        let changed = !removed.is_empty() || !batch.nodes.is_empty();
        let count = count + batch.nodes.len() as u64 - removed.len() as u64;
        let offset = table.name_bytes() as u32;
        for (i, node) in batch.nodes.iter_mut().enumerate() {
            node.name_offset += offset;
            children.0.entry(node.parent).or_default().push((table.len() + i) as u32);
        }
        if len - count as usize > len / 4 {
            let mut updated = (*table).clone();
            updated.append(batch, &removed);
            self.replace(updated.compact(0, 0), generation, replaying);
            // Publish a mapped base before the next event, even if a search still holds the compacted rows.
            self.flush_locked(generation)?;
            return Ok(self.status());
        }
        drop(table);
        let mut state = self.state.lock().expect("index state");
        if !self.current(generation) { return Ok(self.status_locked(&state)); }
        let table = Arc::make_mut(state.table.as_mut().expect("configured index"));
        table.append(batch, &removed);
        if changed {
            if let Some((_, pending)) = &mut state.content_delta {
                pending.extend(roots.into_iter().map(|(path, _)| path));
            }
        }
        state.children = Some(children);
        // Excluded-tree events can be replayed safely. Persist their checkpoint with the next real edit.
        state.dirty |= changed || (previous_replaying && !replaying && checkpoint != previous_checkpoint);
        state.entry_count = count;
        state.replaying = replaying;
        Ok(self.status_locked(&state))
    }

    fn replace(&self, snapshot: Snapshot, generation: u64, replaying: bool) {
        let table = Table::new(snapshot);
        let (children, count) = Children::build(&table);
        let mut state = self.state.lock().expect("index state");
        if !self.current(generation) { return; }
        state.content_delta = None;
        state.table = Some(Arc::new(table));
        state.children = Some(children);
        state.dirty = true;
        state.entry_count = count; state.ready = true; state.needs_rebuild = false; state.replaying = replaying;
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
        // Rows and their FSEvents position must be installed atomically.
        std::fs::create_dir_all(&self.directory).map_err(error)?;
        let main = self.directory.join("snapshot.rkyv");
        let delta = main.with_extension("delta");
        let temporary = main.with_extension("pending");
        let mapped = if let Some(changes) = table.checkpoint() {
            index_cache::write_delta(&temporary, &changes)?;
            None
        } else {
            index_cache::write_snapshot(&temporary, table.as_ref())?;
            Some(Table::load(&temporary)?)
        };
        {
            let state = self.state.lock().expect("index state");
            if !self.current(generation) {
                drop(state);
                std::fs::remove_file(temporary).map_err(error)?;
                return Ok(true);
            }
            std::fs::rename(&temporary, if mapped.is_some() { &main } else { &delta }).map_err(error)?;
            if mapped.is_some() { index_cache::remove(&delta)?; }
        }
        index_cache::sync_directory(&self.directory)?;
        let mut state = self.state.lock().expect("index state");
        if self.current(generation) {
            if let Some(mapped) = mapped { state.table = Some(Arc::new(mapped)); }
            state.dirty = false;
        }
        Ok(true)
    }

    /// File search windows page through all matches. Other contexts retain the best
    /// `RESULT_LIMIT` matches plus history matches, which have their own ranking.
    pub fn query(&self, query: &ParsedQuery, files: &FileConfig, options: Option<&FileSearchOptions>, prefer_folders: Option<bool>, history: &HashSet<String>,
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
        let chunks = (0..table.len().div_ceil(QUERY_CHUNK)).into_par_iter().map(|chunk| {
            let mut kept = Vec::new();
            let mut ranked = Vec::new();
            let mut parent = ROOT;
            let mut prefix = String::new();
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
                let Some(mut matched) = matcher.matched(name, node.flags & HIDDEN != 0, || {
                    // Resolve a path only when this name could be a learned abbreviation.
                    opened_names.contains(name) && history.contains(path.get_or_insert_with(|| table.path(index)))
                }) else { continue; };
                if let Some(criteria) = criteria {
                    let Some(filename) = criteria.filename_match(name) else { continue; };
                    matched.filename = filename;
                }
                let path = path.unwrap_or_else(|| {
                    if node.parent == ROOT { return stored_name.to_owned(); }
                    // Siblings arrive together in a directory scan.
                    if parent != node.parent {
                        parent = node.parent;
                        prefix = table.path(parent as usize);
                        if prefix != "/" { prefix.push('/'); }
                    }
                    let mut path = String::with_capacity(prefix.len() + name.len());
                    path.push_str(&prefix);
                    path.push_str(name);
                    path
                });
                let mut candidate = empty_candidate(path, name.to_owned(), node.flags & DIRECTORY != 0, modified_at);
                if !candidate.is_folder {
                    candidate.size_bytes = size;
                    if criteria.is_none() && candidate.size_bytes.is_none() && needs_size {
                        candidate.size_bytes = std::fs::metadata(&candidate.path).ok().map(|m| m.len());
                    }
                }
                if !sidebar.is_empty() && !sidebar.iter().any(|q| files.matches_filter(&candidate, q, now)) { continue; }
                if criteria.is_some_and(|criteria| !criteria.accepts_base(&candidate)) { continue; }
                let hide_low = hide_low && !criteria.is_some_and(|criteria| files.explicitly_includes_uncommon(&candidate, criteria));
                let Some(order) = files.file_order(&candidate, query, now, hide_low, Some(&matched)) else { continue; };
                if let Some(criteria) = criteria {
                    crate::file_metadata::enrich(&mut candidate, criteria);
                    if !criteria.accepts(&candidate, None) { continue; }
                }
                if options.is_some() || history.contains(&candidate.path) { kept.push((candidate, matched)); }
                else { ranked.push((candidate, matched, order)); }
            }
            retain_best(&mut ranked, prefer_folders);
            Some((kept, ranked))
        });
        if options.is_some() {
            let all: Option<Vec<_>> = chunks.collect();
            return (generation, all.into_iter().flatten().flat_map(|(kept, _)| kept).collect());
        }
        // No item below the cutoff in its own partition can enter the global
        // top results. Keep learned paths outside the cutoff at every merge.
        let result = chunks.try_reduce(|| (Vec::new(), Vec::new()), |(mut kept, mut ranked), (other, candidates)| {
            kept.extend(other);
            ranked.extend(candidates);
            retain_best(&mut ranked, prefer_folders);
            Some((kept, ranked))
        });
        let Some((mut kept, ranked)) = result else { return (generation, Vec::new()); };
        kept.extend(ranked.into_iter().map(|(candidate, matched, _)| (candidate, matched)));
        (generation, kept)
    }
}

fn retain_best(ranked: &mut Vec<(Candidate, IndexedMatch, FileOrder)>, prefer_folders: Option<bool>) {
    if ranked.len() <= RESULT_LIMIT { return; }
    ranked.select_nth_unstable_by(RESULT_LIMIT - 1, |(a, am, ao), (b, bm, bo)| {
        let preferred = |candidate: &Candidate| prefer_folders == Some(candidate.is_folder);
        preferred(b).cmp(&preferred(a)).then_with(|| bo.cmp(ao)).then_with(|| bm.filename.score.cmp(&am.filename.score))
            .then_with(|| b.modified_at.cmp(&a.modified_at)).then_with(|| a.path.cmp(&b.path))
    });
    ranked.truncate(RESULT_LIMIT);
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
    offset: u32,
    output: Mutex<(&'a mut Snapshot, &'a mut HashSet<String>)>,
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
            let (snapshot, scanned) = &mut *output;
            for entry in listed {
                let child = match snapshot.push(id, &entry.name, entry.flags, entry.mtime, entry.size) {
                    Ok(child) => child,
                    Err(failure) => { *self.failure.lock().expect("scan failure") = Some(failure); return; },
                };
                if let Some((raw, path)) = entry.directory {
                    // Explicit roots can overlap. Only those paths are needed
                    // to avoid a second traversal of an already scanned root.
                    if self.config.roots.len() > 1 && self.config.roots.iter().any(|r| r.path == path) {
                        scanned.insert(path.clone());
                    }
                    let Some(child) = self.offset.checked_add(child) else {
                        *self.failure.lock().expect("scan failure") = Some(error("索引条目超出表容量"));
                        return;
                    };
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
        if is_directory && excluded_directory(self.config, self.files, &child, &name, false) { return None; }
        if self.files.rule_priority(&child, &name) == Some(PriorityLevel::NoIndex) { return None; }
        let directory = if is_directory {
            let mut raw_child = Vec::with_capacity(raw.len() + 1 + raw_name.len());
            raw_child.extend_from_slice(raw);
            raw_child.push(b'/');
            raw_child.extend_from_slice(raw_name);
            // A mount point reports the covered directory's device; only an lstat sees the mounted volume.
            if mount_point && std::fs::symlink_metadata(OsStr::from_bytes(&raw_child)).is_ok_and(|metadata| metadata.dev() != self.device) {
                return None;
            }
            Some((raw_child, child))
        } else { None };
        let hidden = hidden || name.starts_with('.') || file_flags & libc::UF_HIDDEN != 0;
        let flags = if is_directory { DIRECTORY } else { 0 } | if kind == VLNK { SYMLINK } else { 0 } | if hidden { HIDDEN } else { 0 };
        Some(Listed { name, flags, mtime, size, directory })
    }
}

fn config_key(config: &FolderIndexConfig, files: &FileConfig) -> String {
    format!("{config:?}\n{SKIPPED_DIRECTORY_NAMES:?}\n{SKIPPED_HOME_PATHS:?}\n{}", files.index_fingerprint)
}

fn empty_candidate(path: String, name: String, is_folder: bool, modified_at: Option<i64>) -> Candidate {
    Candidate { path, name, is_folder, content_types: Vec::new(), modified_at, last_used_at: None, use_count: 0 , ..Default::default() }
}

// Explicit roots are scanned separately, even when a parent is also indexed.
fn excluded_directory(config: &FolderIndexConfig, files: &FileConfig, path: &str, name: &str, is_root: bool) -> bool {
    if config.excluded_directory_names.iter().any(|excluded| excluded == name) { return true; }
    if is_root { return false; }
    name.starts_with('.') || SKIPPED_DIRECTORY_NAMES.iter().any(|dir| name.eq_ignore_ascii_case(dir))
        || (!files.home_path.is_empty() && path.strip_prefix(&files.home_path).is_some_and(|relative| SKIPPED_HOME_PATHS.contains(&relative)))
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
            if metadata.is_dir() && (excluded_directory(config, files, &current.to_string_lossy(), name, current == Path::new(&root.path))
                || root_device.is_some_and(|device| metadata.dev() != device)) { return false; }
            if files.rule_priority(&current.to_string_lossy(), name) == Some(PriorityLevel::NoIndex) { return false; }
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
        index.state.lock().unwrap().table = Some(Arc::new(Table::new(snapshot)));
        let files = FileConfig::new(&crate::SearchConfig { keywords: Vec::new(), priority_rules: Vec::new(), home_path: "/Users/test".into(),
            filters: vec![crate::SearchFilter { keyword: "pdf".into(), title: "PDF".into(), search_for_files: true, search_for_folders: false,
                extensions: vec!["pdf".into()], search_in_folders: Vec::new(), extra_query: String::new(), modified_within_days: None },
                crate::SearchFilter { keyword: "file".into(), title: "File".into(), search_for_files: true, search_for_folders: false,
                extensions: Vec::new(), search_in_folders: Vec::new(), extra_query: String::new(), modified_within_days: None }] }).unwrap();
        for (text, days, expected) in [("", None, vec![]), ("pdf:", None, vec!["old.pdf", "report.pdf"]), ("file:", None, vec![]),
            ("", Some(1), vec!["note.txt", "report.pdf"]), ("pdf:", Some(1), vec!["report.pdf"]), ("file:", Some(1), vec!["note.txt", "report.pdf"])] {
            let options = FileSearchOptions { modified_within_days: days, ..FileSearchOptions::default() };
            let parsed = files.prepare(text);
            let (_, matches) = index.query(&parsed, &files, Some(&options), None, &HashSet::new(), 100001, &AtomicBool::new(false));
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
        index.state.lock().unwrap().table = Some(Arc::new(Table::new(snapshot)));
        let files = FileConfig::empty();
        let options = FileSearchOptions::default();
        for text in [".pdf", "风控 .pdf"] {
            let (_, matches) = index.query(&crate::query::parse(text), &files, Some(&options), None,
                &HashSet::new(), 0, &AtomicBool::new(false));
            assert_eq!(matches.into_iter().map(|(candidate, _)| candidate.path).collect::<HashSet<_>>(), expected);
        }
    }

    // Limiting a broad search by name alone can hide the only folder from a save panel.
    #[test]
    fn save_panel_keeps_folders_before_limiting_index_results() {
        let index = FolderIndex::new("/tmp/lightpath-save-index-test");
        let mut snapshot = Snapshot::new(String::new(), 0);
        let root = snapshot.push(ROOT, "/documents", DIRECTORY, 0, -1).unwrap();
        for number in 0..3072 {
            snapshot.push(root, &format!("report-{number}.pdf"), 0, 0, -1).unwrap();
        }
        snapshot.push(root, "annual report archive", DIRECTORY, 0, -1).unwrap();
        index.state.lock().unwrap().table = Some(Arc::new(Table::new(snapshot)));
        let (_, matches) = index.query(&crate::query::parse("report"), &FileConfig::empty(), None, Some(true),
            &HashSet::new(), 0, &AtomicBool::new(false));
        let folders: Vec<_> = matches.into_iter().filter(|(item, _)| item.is_folder).map(|(item, _)| item.path).collect();
        assert_eq!(folders, ["/documents/annual report archive"]);
    }
}
