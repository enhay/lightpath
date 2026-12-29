use crate::files::FileConfig;
use crate::index_cache::{self, error, Mapping, Origin};
use crate::{Candidate, FileSearchConceptScope, FileSearchCriteria, PriorityLevel, SearchError};
use rayon::prelude::*;
use rkyv::{Archive, Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fs::{self, OpenOptions};
use std::ops::Bound::{Included, Unbounded};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use unicode_normalization::UnicodeNormalization;

#[derive(Clone, Debug, uniffi::Record)]
pub struct ContentTask {
    pub path: String,
    pub modified_ns: i64,
    pub size: u64,
    pub native: bool,
    pub fallback: bool,
    pub excerpt: Option<String>,
}

fn extension(path: &str) -> String {
    Path::new(path).extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase()
}

fn image(ext: &str) -> bool {
    matches!(ext, "jpg" | "jpeg" | "png" | "heic" | "webp" | "tiff" | "bmp")
}

fn text(ext: &str) -> bool { matches!(ext, "txt" | "md" | "csv" | "docx" | "xlsx" | "pptx") }

pub(crate) fn supported(path: &str) -> bool {
    let ext = extension(path);
    text(&ext) || image(&ext) || matches!(ext.as_str(), "pdf" | "doc" | "xls" | "ppt" | "rtf" | "pages" | "numbers" | "key")
}

fn candidate(path: &str, modified_ns: i64) -> Candidate {
    Candidate { path: path.into(), name: path.rsplit('/').next().unwrap_or("").into(),
        modified_at: Some(modified_ns / 1_000_000_000), ..Default::default() }
}

pub(crate) fn allowed(path: &str, files: &FileConfig) -> bool {
    if image(&extension(path)) && (path.contains("/Library/CloudStorage/") || path.contains("/Library/Mobile Documents/")) { return false; }
    !matches!(files.priority(&candidate(path, 0)), PriorityLevel::Ignore | PriorityLevel::NoIndex)
}

fn stamp(meta: &fs::Metadata) -> Option<(i64, u64)> {
    #[cfg(target_os = "macos")]
    if std::os::macos::fs::MetadataExt::st_flags(meta) & 0x40000000 != 0 { return None; } // SF_DATALESS
    if !meta.is_file() || !(1..=50_000_000).contains(&meta.len()) { return None; }
    Some((meta.mtime().checked_mul(1_000_000_000)?.checked_add(meta.mtime_nsec())?, meta.len()))
}

fn current(path: &str) -> Option<(i64, u64)> { stamp(&fs::symlink_metadata(path).ok()?) }

impl ContentTask {
    pub(crate) fn new(path: String) -> Option<Self> {
        let (modified_ns, size) = current(&path)?;
        Some(Self { native: !text(&extension(&path)), path, modified_ns, size, fallback: false, excerpt: None })
    }
    fn valid(&self) -> bool { current(&self.path) == Some((self.modified_ns, self.size)) }

    pub(crate) fn extract(&self) -> Option<String> {
        let ext = extension(&self.path);
        if !text(&ext) || !self.valid() { return None; }
        // O_NOFOLLOW_ANY prevents an ancestor being replaced by a symlink after the residency check.
        let file = OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK | 0x20000000).open(&self.path).ok()?;
        if stamp(&file.metadata().ok()?) != Some((self.modified_ns, self.size)) { return None; }
        crate::content_text::extract(&file, &ext).map(|s| clean(&s))
    }
}

fn clean(value: &str) -> String {
    value.split_whitespace().collect::<Vec<_>>().join(" ").nfc().filter(|c| !c.is_control()).take(1000).collect()
}

#[derive(Archive, Serialize, Deserialize)]
struct Entry { modified_ns: i64, size: u64, start: u64, end: u64 }

// Each entry addresses a UTF-8 slice. An empty slice is a terminal extraction failure.
#[derive(Archive, Serialize, Deserialize, Default)]
struct Snapshot { entries: BTreeMap<String, Entry>, pool: String }

impl Snapshot {
    fn push(&mut self, path: String, modified_ns: i64, size: u64, text: &str) {
        let start = self.pool.len() as u64;
        self.pool.push_str(text);
        self.entries.insert(path, Entry { modified_ns, size, start, end: self.pool.len() as u64 });
    }
}

struct View(Mapping);
impl View {
    fn load(path: &Path) -> Result<Self, SearchError> {
        let mapping = Mapping::open(path)?;
        let snapshot = rkyv::access::<ArchivedSnapshot, rkyv::rancor::Error>(&mapping.bytes).map_err(error)?;
        for (_, e) in snapshot.entries.iter() {
            if snapshot.pool.get(e.start.to_native() as usize..e.end.to_native() as usize).is_none() {
                return Err(error("内容索引摘录范围无效"));
            }
        }
        Ok(Self(mapping))
    }
    fn snapshot(&self) -> &ArchivedSnapshot {
        // load validated this mapping before publishing it.
        unsafe { rkyv::access_unchecked(&self.0.bytes) }
    }
    fn text(&self, entry: &ArchivedEntry) -> &str {
        &self.snapshot().pool[entry.start.to_native() as usize..entry.end.to_native() as usize]
    }

    fn load_changes(&self, path: &Path) -> Option<Changes> {
        let mapping = Mapping::open(path).ok()?;
        let saved = rkyv::access::<ArchivedContentDelta, rkyv::rancor::Error>(mapping.delta().ok()?).ok()?;
        if saved.origin != self.0.origin { return None; }
        rkyv::deserialize::<Changes, rkyv::rancor::Error>(&saved.changes).ok()
    }
}

#[derive(Archive, Serialize, Deserialize)]
struct Excerpt {
    modified_ns: i64,
    size: u64,
    text: String,
}

type Changes = BTreeMap<String, Option<Arc<Excerpt>>>;

#[derive(Archive, Serialize, Deserialize)]
struct ContentDelta {
    origin: Origin,
    changes: Changes,
}

// A first build may contain hundreds of thousands of files. Publish every completed batch
// to readers but amortize disk rewrites over progressively larger parts of the build.
#[derive(Clone, Default)]
struct Published {
    generation: Option<u64>,
    base: Option<Arc<View>>,
    changes: Changes,
}

impl Published {
    fn lookup(&self, path: &str) -> Option<(i64, u64, &str)> {
        if let Some(entry) = self.changes.get(path) {
            let excerpt = entry.as_ref()?;
            return Some((excerpt.modified_ns, excerpt.size, &excerpt.text));
        }
        let view = self.base.as_ref()?;
        let e = view.snapshot().entries.get(path)?;
        Some((e.modified_ns.to_native(), e.size.to_native(), view.text(e)))
    }

    fn merge_threshold(&self) -> usize {
        self.base.as_ref().map_or(128, |base| (base.snapshot().entries.len() / 8).max(128))
    }

    fn persist(&self, path: &Path) -> Result<Option<View>, SearchError> {
        let temporary = path.with_extension("pending");
        let delta = path.with_extension("delta");
        if let Some(base) = self.base.as_ref().filter(|_| self.changes.len() < self.merge_threshold()) {
            let saved = ContentDelta { origin: base.0.origin, changes: self.changes.clone() };
            index_cache::write_delta(&temporary, &saved)?;
            fs::rename(temporary, delta).map_err(error)?;
            index_cache::sync_directory(path.parent().unwrap())?;
            return Ok(None);
        }
        let mut snapshot = Snapshot::default();
        if let Some(base) = &self.base {
            snapshot.pool.reserve(base.snapshot().pool.len());
            for (path, entry) in base.snapshot().entries.iter() {
                if !self.changes.contains_key(path.as_str()) {
                    snapshot.push(path.to_string(), entry.modified_ns.to_native(), entry.size.to_native(), base.text(entry));
                }
            }
        }
        for (path, change) in &self.changes {
            if let Some(e) = change { snapshot.push(path.clone(), e.modified_ns, e.size, &e.text); }
        }
        index_cache::write_snapshot(&temporary, &snapshot)?;
        drop(snapshot);
        let base = View::load(&temporary)?;
        fs::rename(temporary, path).map_err(error)?;
        index_cache::remove(&delta)?;
        index_cache::sync_directory(path.parent().unwrap())?;
        Ok(Some(base))
    }
}

#[derive(Default)]
struct Writer {
    dirty: bool,
    pending: BTreeMap<Arc<str>, i64>,
    queue: BTreeSet<(i64, Arc<str>)>,
    indexed: BTreeSet<Arc<str>>,
}

impl Writer {
    fn dequeue(&mut self, path: &str) {
        if let Some((path, time)) = self.pending.remove_entry(path) { self.queue.remove(&(time, path)); }
    }
}

pub(crate) struct ContentIndex {
    path: PathBuf,
    writer: Mutex<Writer>,
    view: Mutex<Arc<Published>>,
}

impl ContentIndex {
    pub fn new(dir: &str) -> Self {
        Self { path: Path::new(dir).join("index/content-v1.rkyv"), writer: Mutex::default(), view: Mutex::default() }
    }

    pub fn bytes(&self) -> i64 {
        [&self.path, &self.path.with_extension("delta")].iter()
            .filter_map(|path| fs::metadata(path).ok()).map(|meta| meta.len() as i64).sum()
    }

    pub fn reset(&self, index: &crate::folder_index::FolderIndex, remove_files: bool) -> Result<(), SearchError> {
        let mut writer = self.writer.lock().unwrap();
        let previous = std::mem::take(&mut *self.view.lock().unwrap());
        let dirty = std::mem::take(&mut *writer).dirty;
        // A cancelled batch was already dequeued. Resume with a fresh file inventory.
        index.reset_content_tracking();
        if !remove_files {
            if dirty { previous.persist(&self.path)?; }
            else if index_cache::remove(&self.path.with_extension("pending"))? {
                // A terminated initial build may have left only unpublished excerpts.
                index_cache::sync_directory(self.path.parent().unwrap())?;
            }
            return Ok(());
        }
        // A failure removing one file must not prevent clearing the other excerpts.
        let mut failure = None;
        let mut removed = false;
        for path in [&self.path, &self.path.with_extension("delta"), &self.path.with_extension("pending")] {
            match index_cache::remove(path) {
                Ok(deleted) => removed |= deleted,
                Err(e) => { failure.get_or_insert(e); }
            }
        }
        if removed { index_cache::sync_directory(self.path.parent().unwrap())?; }
        failure.map_or(Ok(()), Err)
    }

    pub fn refresh(&self, index: &crate::folder_index::FolderIndex, generation: u64) -> Result<(), SearchError> {
        let mut w = self.writer.lock().unwrap();
        let Some((paths, changes)) = index.content_changes(generation) else { return Ok(()); };
        if paths.is_empty() && changes.as_ref().is_some_and(Vec::is_empty) { return Ok(()); }
        if self.view.lock().unwrap().generation.is_none() {
            if let Ok(view) = View::load(&self.path) {
                // A missing or stale delta is safe: the file inventory below rechecks all stamps.
                let changes = view.load_changes(&self.path.with_extension("delta")).unwrap_or_default();
                w.indexed.extend(view.snapshot().entries.iter().filter(|(path, _)| !changes.contains_key(path.as_str()))
                    .map(|(path, _)| Arc::from(path.as_str())));
                w.indexed.extend(changes.iter().filter(|(_, value)| value.is_some()).map(|(path, _)| Arc::from(path.as_str())));
                *self.view.lock().unwrap() = Arc::new(Published { generation: None, base: Some(Arc::new(view)), changes });
            }
        }
        let published = self.view.lock().unwrap().clone();
        let mut invalidated = Vec::new();
        let incoming: HashSet<_> = paths.into_iter().collect();
        let mut removed = Vec::new();
        if let Some(roots) = changes {
            for root in roots {
                if let Some(path) = w.indexed.get(root.as_str()).filter(|_| !incoming.contains(&root)) { removed.push(path.clone()); }
                let prefix = if root == "/" { root } else { root + "/" };
                removed.extend(w.indexed.range::<str, _>((Included(prefix.as_str()), Unbounded))
                    .take_while(|path| path.starts_with(&prefix))
                    .filter(|path| !incoming.contains(path.as_ref())).cloned());
            }
        } else {
            removed.extend(w.indexed.iter().filter(|path| !incoming.contains(path.as_ref())).cloned());
        }
        for path in removed {
            w.indexed.remove(&path);
            w.dequeue(&path);
            if published.lookup(&path).is_some() { invalidated.push(path.to_string()); }
        }
        for path in incoming {
            if index.generation() != generation { return Ok(()); }
            let stamp = current(&path);
            if let Some((modified, size, _)) = published.lookup(&path) {
                if stamp == Some((modified, size)) { continue; }
                invalidated.push(path.clone());
            }
            w.dequeue(&path);
            if let Some((modified, _)) = stamp {
                let path: Arc<str> = path.into();
                w.indexed.replace(path.clone());
                w.pending.insert(path.clone(), modified);
                w.queue.insert((modified, path));
            } else { w.indexed.remove(path.as_str()); }
        }
        if invalidated.is_empty() && published.generation == Some(generation) { return Ok(()); }
        drop(published);
        w.dirty |= !invalidated.is_empty();
        self.publish(&mut w, |view| {
            view.generation = Some(generation);
            for path in invalidated { view.changes.insert(path, None); }
        })
    }

    pub fn tasks(&self, generation: u64) -> Vec<ContentTask> {
        let mut w = self.writer.lock().unwrap();
        if self.view.lock().unwrap().generation != Some(generation) { return vec![]; }
        let mut batch = Vec::new();
        while batch.len() < 128 {
            let Some((_, path)) = w.queue.pop_last() else { break; };
            w.pending.remove(&path);
            if let Some(task) = ContentTask::new(path.to_string()) { batch.push(task); }
        }
        batch
    }

    pub fn save(&self, generation: u64, tasks: Vec<ContentTask>) -> Result<(), SearchError> {
        let mut w = self.writer.lock().unwrap();
        if self.view.lock().unwrap().generation != Some(generation) { return Ok(()); }
        let mut completed = Vec::new();
        for task in tasks {
            if !w.indexed.contains(task.path.as_str()) || !task.valid() { continue; }
            completed.push((task.path, Excerpt { modified_ns: task.modified_ns, size: task.size,
                text: task.excerpt.map(|s| clean(&s)).unwrap_or_default() }));
        }
        if completed.is_empty() { return Ok(()); }
        w.dirty = true;
        self.publish(&mut w, |view| {
            for (path, excerpt) in completed { view.changes.insert(path, Some(Arc::new(excerpt))); }
        })
    }

    fn publish(&self, w: &mut Writer, update: impl FnOnce(&mut Published)) -> Result<(), SearchError> {
        // Copy the delta only if a search is still reading the prior version.
        let mut published = self.view.lock().unwrap();
        let view = Arc::make_mut(&mut published);
        update(view);
        // Do not rewrite the base once for invalidations and again for their replacements.
        let threshold = view.merge_threshold();
        let full_batch = view.changes.len() >= threshold && (w.queue.is_empty()
            || view.changes.values().flatten().nth(threshold - 1).is_some());
        if w.dirty && (full_batch || (view.base.is_none() && w.queue.is_empty())) {
            let pending = published.clone();
            drop(published);
            self.flush_locked(w, &pending)?;
        }
        Ok(())
    }

    pub fn flush(&self, generation: u64, wait_for_writer: bool) -> Result<bool, SearchError> {
        let mut writer = if wait_for_writer { self.writer.lock().unwrap() } else {
            match self.writer.try_lock() {
                Ok(writer) => writer,
                Err(std::sync::TryLockError::WouldBlock) => return Ok(false),
                Err(std::sync::TryLockError::Poisoned(_)) => panic!("content writer poisoned"),
            }
        };
        if let Some(view) = self.view(generation).filter(|_| writer.dirty) { self.flush_locked(&mut writer, &view)?; }
        Ok(true)
    }

    fn flush_locked(&self, writer: &mut Writer, view: &Published) -> Result<(), SearchError> {
        if let Some(base) = view.persist(&self.path)? {
            *self.view.lock().unwrap() = Arc::new(Published { generation: view.generation, base: Some(Arc::new(base)), changes: BTreeMap::new() });
        }
        writer.dirty = false;
        Ok(())
    }

    fn view(&self, generation: u64) -> Option<Arc<Published>> {
        let view = self.view.lock().unwrap();
        (view.generation == Some(generation)).then(|| view.clone())
    }
}

#[derive(Clone)]
pub(crate) struct Evidence {
    pub terms: HashSet<String>,
    pub snippet: String,
    pub fallback: bool,
}

type Hit = (Candidate, Evidence);

struct Query<'a> {
    criteria: &'a FileSearchCriteria,
    terms: Vec<(&'a String, regex::Regex)>,
}

impl<'a> Query<'a> {
    fn new(criteria: &'a FileSearchCriteria) -> Self {
        let mut terms: Vec<_> = criteria.concepts.iter().filter(|c| c.scope == FileSearchConceptScope::NameOrDirectory)
            .flat_map(|c| &c.terms).filter_map(|term| {
                // OCR and PDF line breaks can separate Han characters. clean() has already
                // collapsed each whitespace run. Never skip punctuation or intervening words.
                let pattern = if crate::files::han_word(term) {
                    term.chars().map(|c| c.to_string()).collect::<Vec<_>>().join(" ?")
                } else { regex::escape(term) };
                Some((term, regex::RegexBuilder::new(&pattern).case_insensitive(true).build().ok()?))
            }).collect();
        // Preserve the user's most specific clue even if the model budget shortens the snippet.
        let description = criteria.query_text.as_deref().unwrap_or_default().to_lowercase();
        terms.sort_by_cached_key(|(term, _)| std::cmp::Reverse((description.contains(&term.to_lowercase()), term.chars().count())));
        Self { criteria, terms }
    }

    fn hit(&self, path: &str, modified: i64, size: u64, excerpt: &str, fallback: bool, metadata_hit: bool) -> Option<Hit> {
        if excerpt.is_empty() { return None; }
        let mut first = None;
        let mut terms = HashSet::new();
        for (original, term) in &self.terms {
            if let Some(found) = term.find(excerpt) {
                first.get_or_insert(found.start());
                terms.insert((*original).clone());
            }
        }
        if terms.is_empty() && !metadata_hit && !fallback { return None; }
        let mut item = candidate(path, modified);
        let mut evidence = Evidence { terms, snippet: String::new(), fallback };
        if !self.criteria.accepts_content(&item, Some(&evidence)) || current(path) != Some((modified, size)) { return None; }
        crate::file_metadata::enrich(&mut item, self.criteria);
        if !self.criteria.accepts(&item, Some(&evidence)) { return None; }
        let start = excerpt[..first.unwrap_or(0)].chars().count().saturating_sub(20);
        evidence.snippet = excerpt.chars().skip(start).take(180).collect();
        Some((item, evidence))
    }
}

// Fragments select files for extraction only. Query::hit still evaluates the original concepts.
#[derive(Clone)]
pub(crate) struct NameHints {
    words: Vec<String>,
    anchors: regex::Regex,
}

impl NameHints {
    fn new(criteria: &FileSearchCriteria) -> Option<Self> {
        let words: Vec<_> = criteria.concepts.iter().filter(|c| c.scope == FileSearchConceptScope::NameOrDirectory)
            .flat_map(|c| &c.terms).flat_map(|term| term.split(|ch: char| !ch.is_alphanumeric()))
            .filter(|word| crate::files::specific(word)).map(str::to_lowercase).collect();
        // Use the same minimum specificity as search. Compile once for the whole index scan.
        let mut anchors = BTreeSet::new();
        for word in &words {
            for (offset, _) in word.char_indices() {
                let suffix = &word[offset..];
                for (i, ch) in suffix.char_indices() {
                    let prefix = &suffix[..i + ch.len_utf8()];
                    if crate::files::specific(prefix) {
                        anchors.insert(regex::escape(prefix));
                        break;
                    }
                }
            }
        }
        if anchors.is_empty() { return None; }
        let anchors = regex::RegexBuilder::new(&anchors.into_iter().collect::<Vec<_>>().join("|")).case_insensitive(true).build().ok()?;
        Some(Self { words, anchors })
    }

    // Longest contiguous overlap with one word. Separate concepts and repeated fragments
    // must not combine into a stronger match.
    pub fn score(&self, stem: &str) -> usize {
        if !self.anchors.is_match(stem) { return 0; }
        let name = stem.to_lowercase();
        let mut longest = 0;
        for (start, _) in name.char_indices() {
            for (i, (end, ch)) in name[start..].char_indices().enumerate().skip(longest) {
                let fragment = &name[start..start + end + ch.len_utf8()];
                if !crate::files::specific(fragment) { continue; }
                if !self.words.iter().any(|word| word.contains(fragment)) { break; }
                longest = i + 1;
            }
        }
        longest
    }
}

impl ContentIndex {
    pub fn search(&self, generation: u64, criteria: &FileSearchCriteria, indexed: &[(Candidate, crate::files::IndexedMatch)], cancelled: &std::sync::atomic::AtomicBool) -> Vec<Hit> {
        let Some(view) = self.view(generation) else { return Vec::new(); };
        let query = Query::new(criteria);
        let names: HashSet<_> = indexed.iter().map(|(item, _)| item.path.as_str()).collect();
        if query.terms.is_empty() {
            return names.into_par_iter().filter_map(|path| {
                let (modified, size, text) = view.lookup(path)?;
                query.hit(path, modified, size, text, false, true)
            }).collect();
        }
        let mut rows = Vec::new();
        if let Some(base) = &view.base {
            rows.extend(base.snapshot().entries.iter().filter(|(path, _)| !view.changes.contains_key(path.as_str()))
                .map(|(path, e)| (path.as_str(), e.modified_ns.to_native(), e.size.to_native(), base.text(e))));
        }
        rows.extend(view.changes.iter().filter_map(|(path, change)| {
            change.as_ref().map(|e| (path.as_str(), e.modified_ns, e.size, e.text.as_str()))
        }));
        rows.into_par_iter().filter_map(|(path, modified, size, text)| {
            if cancelled.load(std::sync::atomic::Ordering::Relaxed) { return None; }
            query.hit(path, modified, size, text, false, names.contains(path))
        }).collect()
    }

    pub fn immediate(&self, criteria: &FileSearchCriteria, tasks: Vec<ContentTask>) -> Vec<Hit> {
        let query = Query::new(criteria);
        let mut hits = Vec::new();
        let mut fallback = Vec::new();
        for task in tasks {
            let Some(text) = task.excerpt else { continue; };
            if let Some((item, mut evidence)) = query.hit(&task.path, task.modified_ns, task.size, &clean(&text), task.fallback, true) {
                evidence.fallback = false;
                if task.fallback && !criteria.accepts(&item, Some(&evidence)) {
                    evidence.fallback = true;
                    fallback.push((item, evidence));
                } else {
                    hits.push((item, evidence));
                }
            }
        }
        let parents: HashSet<_> = hits.iter().filter_map(|(item, _)| Path::new(&item.path).parent().map(Path::to_owned)).collect();
        hits.extend(fallback.into_iter().filter(|(item, _)| !parents.contains(Path::new(&item.path).parent().unwrap())));
        hits
    }

    pub fn directory_tasks(&self, index: &crate::folder_index::FolderIndex, roots: Vec<String>, files: &FileConfig,
        criteria: &FileSearchCriteria, cancelled: &std::sync::atomic::AtomicBool) -> Vec<ContentTask> {
        let generation = index.generation();
        let view = self.view(generation);
        let matcher = NameHints::new(criteria);
        let mut limits = criteria.clone();
        limits.concepts.retain(|c| c.required && c.scope != FileSearchConceptScope::NameOrDirectory);
        let prepare = |mut task: ContentTask| {
            if let Some((_, _, text)) = view.as_ref().and_then(|v| v.lookup(&task.path))
                .filter(|(modified, size, _)| (*modified, *size) == (task.modified_ns, task.size)) {
                if !task.fallback || text.is_empty() { return None; }
                task.excerpt = Some(text.to_owned());
            }
            if limits.needs_metadata() {
                let mut item = candidate(&task.path, task.modified_ns);
                crate::file_metadata::enrich(&mut item, &limits);
                if !limits.accepts(&item, None) { return None; }
            }
            Some(task)
        };
        let stopped = || cancelled.load(std::sync::atomic::Ordering::Relaxed) || index.generation() != generation;
        const BUDGET: usize = 30;
        if roots.is_empty() {
            let Some(matcher) = &matcher else { return Vec::new(); };
            let Some(paths) = index.content_name_candidates(generation, matcher, cancelled) else { return Vec::new(); };
            // Only the index supplies paths here. Never expand a partial name into a directory scan.
            return paths.take_while(|_| !stopped()).filter_map(|path| {
                if !allowed(&path, files) { return None; }
                let task = ContentTask::new(path)?;
                let item = candidate(&task.path, task.modified_ns);
                if files.priority(&item) == PriorityLevel::Low && !files.explicitly_includes_uncommon(&item, criteria) { return None; }
                // Reserve the shared budget for files the metadata search cannot already return.
                if !limits.accepts_base(&item) || criteria.accepts_base(&item) { return None; }
                prepare(task)
            }).take(BUDGET).collect();
        }
        let excluded = index.exclusions();
        let mut tasks = Vec::new();
        for root in roots {
            if stopped() { return Vec::new(); }
            let dir = Path::new(&root);
            if dir.components().any(|c| excluded.iter().any(|name| name.as_str() == c.as_os_str()))
                || dir.ancestors().any(|p| {
                    !fs::symlink_metadata(p).is_ok_and(|meta| meta.is_dir())
                        || files.priority(&candidate(&p.to_string_lossy(), 0)) == PriorityLevel::NoIndex
                }) { continue; }
            let Ok(entries) = fs::read_dir(dir) else { continue; };
            let start = tasks.len();
            let mut count = 0;
            for entry in entries.flatten() {
                if stopped() { return Vec::new(); }
                let Some(path) = entry.path().to_str().and_then(crate::files::normalize_path) else { continue; };
                if !supported(&path) || !allowed(&path, files) { continue; }
                let Some(task) = ContentTask::new(path) else { continue; };
                count += 1;
                if limits.accepts_base(&candidate(&task.path, task.modified_ns)) { tasks.push(task); }
            }
            if count <= 20 {
                for task in &mut tasks[start..] { task.fallback = true; }
            }
        }
        tasks.sort_by_cached_key(|task| {
            let stem = Path::new(&task.path).file_stem().and_then(|s| s.to_str()).unwrap_or("");
            let score = matcher.as_ref().map_or(0, |m| m.score(stem));
            std::cmp::Reverse((score, task.modified_ns))
        });
        tasks.into_iter().take_while(|_| !stopped()).filter_map(prepare).take(BUDGET).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{FileSearchConcept, FolderIndexConfig, FolderIndexEvent, FolderIndexRoot, SearchEngine};
    use std::time::{SystemTime, UNIX_EPOCH};

    // Folding a delta into an older snapshot must preserve the final replacement across restart.
    #[test]
    fn checkpoint_restores_the_last_excerpt_without_reextracting() {
        let root = std::env::temp_dir().join(format!("checkpoint-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        let path = root.join("notes.md");
        let config = FolderIndexConfig { enabled: true, roots: vec![FolderIndexRoot {
            path: root.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: vec![] };
        let open = || SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let engine = open();
        let generation = engine.configure_folder_index(config.clone()).unwrap().generation;
        fs::write(&path, "合同").unwrap();
        engine.rebuild_folder_index(generation, 1).unwrap();
        let process = || {
            engine.refresh_content_index(generation).unwrap();
            let mut batch = engine.content_tasks(generation);
            for task in &mut batch { task.excerpt = engine.extract_text(task.clone()); }
            engine.save_content(generation, batch).unwrap();
        };
        process();
        for (event_id, text) in [(2, "合同草案"), (3, "合同已盖章")] {
            fs::write(&path, text).unwrap();
            engine.apply_fs_events(generation, vec![FolderIndexEvent { path: path.to_str().unwrap().into(), flags: 0, event_id }]).unwrap();
            process();
        }
        engine.flush_folder_index(generation, true).unwrap();
        drop(engine);
        let restarted = open();
        let generation = restarted.configure_folder_index(config).unwrap().generation;
        restarted.refresh_content_index(generation).unwrap();
        let session = restarted.open_session();
        let concept = FileSearchConcept { terms: vec!["合同".into()], scope: FileSearchConceptScope::NameOrDirectory, required: true };
        restarted.search_files_with_criteria(session, 1, FileSearchCriteria { concepts: vec![concept], ..Default::default() }).unwrap();
        restarted.search_index(session, 1);
        let hits = restarted.get_file_search_results(session, 1, 0, 10).rows;
        restarted.reset_content_index(true).unwrap();
        assert_eq!(restarted.content_index_bytes(), 0);
        fs::remove_dir_all(root).unwrap();
        assert_eq!(hits.first().and_then(|row| row.content_snippet.as_deref()), Some("合同已盖章"));
    }

    #[test]
    fn structured_content_respects_name_scope_and_replacement() {
        let root = std::env::temp_dir().join(format!("content-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        let path = root.join("aa098.md");
        fs::write(&path, "营业执照 甲公司").unwrap();
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let config = FolderIndexConfig { enabled: true, roots: vec![FolderIndexRoot {
            path: root.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: vec![] };
        let generation = engine.configure_folder_index(config).unwrap().generation;
        engine.rebuild_folder_index(generation, 1).unwrap();
        engine.refresh_content_index(generation).unwrap();
        let mut tasks = engine.content_tasks(generation);
        for task in &mut tasks { task.excerpt = engine.extract_text(task.clone()); }
        engine.save_content(generation, tasks).unwrap();
        let session = engine.open_session();
        let search = |id, scope| {
            let concept = FileSearchConcept { terms: vec!["营业执照".into()], scope, required: true };
            engine.search_files_with_criteria(session, id, FileSearchCriteria { concepts: vec![concept], ..Default::default() }).unwrap();
            engine.search_index(session, id);
            engine.get_file_search_results(session, id, 0, 10).rows
        };
        let hits = search(1, FileSearchConceptScope::NameOrDirectory);
        assert_eq!(hits[0].content_snippet.as_deref(), Some("营业执照 甲公司"));
        assert!(hits[0].content_matched);
        assert!(search(2, FileSearchConceptScope::Name).is_empty());
        let restricted = engine.open_session();
        let concept = FileSearchConcept { terms: vec!["营业执照".into()], scope: FileSearchConceptScope::NameOrDirectory, required: true };
        engine.search_files_without_content(restricted, 1, FileSearchCriteria { concepts: vec![concept], ..Default::default() }).unwrap();
        engine.search_index(restricted, 1);
        assert!(engine.get_file_search_results(restricted, 1, 0, 10).rows.is_empty());
        fs::write(&path, "收据").unwrap();
        engine.apply_fs_events(generation, vec![FolderIndexEvent { path: path.to_str().unwrap().into(), flags: 0, event_id: 2 }]).unwrap();
        engine.refresh_content_index(generation).unwrap();
        assert!(search(3, FileSearchConceptScope::NameOrDirectory).is_empty());
        let stale = engine.content_tasks(generation);
        assert_eq!(stale[0].path, path.to_str().unwrap());
        engine.reset_content_index(true).unwrap();
        engine.save_content(generation, stale).unwrap();
        assert_eq!(engine.content_index_bytes(), 0);
        engine.refresh_content_index(generation).unwrap();
        assert_eq!(engine.content_tasks(generation)[0].path, path.to_str().unwrap());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn ocr_spacing_recalls_unknown_names_and_preserves_the_original_evidence() {
        let root = std::env::temp_dir().join(format!("ocr-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        let excerpt = format!("附件目录 {} 浙 江 海 棠 有限公司 营 业\n执 照 统一社会信用代码", "目录 ".repeat(110));
        for (name, text) in [("scan01.md", excerpt.as_str()), ("scan02.md", "海棠 营业、执照"),
                             ("scan03.md", "海棠 营业申请执照"), ("scan04.txt", "海棠 营业执照")] {
            fs::write(root.join(name), text).unwrap();
        }
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let generation = engine.configure_folder_index(FolderIndexConfig { enabled: true, roots: vec![FolderIndexRoot {
            path: root.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: vec![] }).unwrap().generation;
        engine.rebuild_folder_index(generation, 1).unwrap();
        let session = engine.open_session();
        let criteria = FileSearchCriteria {
            directories: vec![root.to_str().unwrap().into()], extensions: vec!["md".into()],
            query_text: Some("海棠公司的营业执照".into()),
            concepts: vec![
                FileSearchConcept { terms: vec!["目录".into(), "海棠".into()], scope: FileSearchConceptScope::NameOrDirectory, required: false },
                FileSearchConcept { terms: vec!["营业执照".into()], scope: FileSearchConceptScope::NameOrDirectory, required: true },
            ], ..Default::default()
        };
        // The folder is small enough for on-demand parsing before the background index catches up.
        engine.search_files_with_criteria(session, 1, criteria.clone()).unwrap();
        let mut tasks = engine.directory_content_tasks(session, 1, String::new(), vec![]);
        for task in &mut tasks { task.excerpt = engine.extract_text(task.clone()); }
        engine.ingest_content(session, 1, tasks);
        let check = |id| {
            let rows = engine.get_file_search_results(session, id, 0, 10).rows;
            assert_eq!(rows.iter().map(|r| r.item.title.as_str()).collect::<Vec<_>>(), ["scan01.md"]);
            let snippet = rows[0].content_snippet.as_deref().unwrap();
            assert!(rows[0].content_matched && snippet.chars().count() <= 180);
            assert!(snippet.chars().take(45).collect::<String>().contains("海 棠 有限公司 营 业 执 照"));
        };
        check(1);
        engine.refresh_content_index(generation).unwrap();
        let mut tasks = engine.content_tasks(generation);
        for task in &mut tasks { task.excerpt = engine.extract_text(task.clone()); }
        engine.save_content(generation, tasks).unwrap();
        engine.search_files_with_criteria(session, 2, criteria.clone()).unwrap();
        engine.search_index(session, 2);
        check(2);
        engine.search_files_without_content(session, 3, criteria).unwrap();
        engine.search_index(session, 3);
        assert!(engine.get_file_search_results(session, 3, 0, 10).rows.is_empty());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn incomplete_names_schedule_extraction_but_only_full_evidence_matches() {
        let root = std::env::temp_dir().join(format!("partial-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        fs::write(root.join("acme采购.md"), "年度采购合同").unwrap();
        fs::write(root.join("采购通知.md"), "本月采购单").unwrap();
        fs::write(root.join("采购附件.txt"), "采购合同").unwrap();
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let generation = engine.configure_folder_index(FolderIndexConfig { enabled: true, roots: vec![FolderIndexRoot {
            path: root.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: vec![] }).unwrap().generation;
        engine.rebuild_folder_index(generation, 1).unwrap();
        let session = engine.open_session();
        let criteria = FileSearchCriteria { extensions: vec!["md".into()], concepts: vec![FileSearchConcept {
            terms: vec!["采购合同".into()], scope: FileSearchConceptScope::NameOrDirectory, required: false }], ..Default::default() };
        engine.search_files_with_criteria(session, 1, criteria).unwrap();
        let mut tasks = engine.directory_content_tasks(session, 1, String::new(), vec![]);
        assert!(tasks.iter().all(|t| t.path.ends_with(".md") && !t.fallback));
        for task in &mut tasks { task.excerpt = engine.extract_text(task.clone()); }
        engine.ingest_content(session, 1, tasks);
        let rows = engine.get_file_search_results(session, 1, 0, 10).rows;
        assert_eq!(rows.iter().map(|r| (r.item.title.as_str(), r.content_matched)).collect::<Vec<_>>(), [("acme采购.md", true)]);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn small_directory_relaxes_only_optional_concepts() {
        let root = std::env::temp_dir().join(format!("handoff-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        fs::write(root.join("random.md"), "CoreML 讨论").unwrap();
        fs::write(root.join("random.txt"), "另一份讨论").unwrap();
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let session = engine.open_session();
        let criteria = FileSearchCriteria { directories: vec![root.to_str().unwrap().into()], extensions: vec!["md".into()],
            concepts: vec![FileSearchConcept { terms: vec!["向量".into()], scope: FileSearchConceptScope::NameOrDirectory, required: false }],
            ..Default::default() };
        engine.search_files_with_criteria(session, 1, criteria).unwrap();
        let mut tasks = engine.directory_content_tasks(session, 1, String::new(), vec![]);
        for task in &mut tasks { task.excerpt = engine.extract_text(task.clone()); }
        engine.ingest_content(session, 1, tasks);
        let rows = engine.get_file_search_results(session, 1, 0, 10).rows;
        assert_eq!(rows.iter().map(|row| row.item.title.as_str()).collect::<Vec<_>>(), ["random.md"]);
        assert!(!rows[0].content_matched);
        fs::remove_dir_all(root).unwrap();
    }
}
