use crate::folder_index::FolderIndex;
use crate::content_index::{ContentIndex, ContentTask, Evidence};
use crate::{FileProjection, IndexDiagnosis, FolderIndexConfig, FolderIndexEvent, FolderIndexStatus};
use crate::files::{file_item, merge_candidate, normalize_path, within, FileConfig, FileOrder, IndexedMatch, IndexedNameMatcher};
use crate::history::{Execution, History, PathHistory};
use crate::matcher::PreparedFuzzy;
use crate::{FileSearchOptions, FileSearchSort, FileSearchRow, FileSearchResults, AppEntry, Candidate, HistoryKey, KeywordEntry, PathHistoryEntry, Results, SearchConfig, SearchContext, SearchError, SearchItem, SearchItemKind};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

// Spotlight time grows with the number of scopes; 716 scopes once took 154 seconds on the development machine.
const MAX_SPOTLIGHT_BRANCH_ROOTS: usize = 40;

#[derive(Clone)]
struct Session {
    query_id: Option<u64>,
    results: Vec<SearchItem>,
    total: u64,
    filter_counts: HashMap<String, u64>,
    date_counts: HashMap<u32, u64>,
    query: String,
    context: SearchContext,
    candidates: HashMap<String, Candidate>,
    cancelled: Arc<AtomicBool>,
    merging: Arc<Mutex<()>>,
    index_generation: Option<u64>,
    file_options: Option<FileSearchOptions>,
    indexed_matches: HashMap<String, IndexedMatch>,
    content: Option<HashMap<String, Evidence>>,
    /// Folders the user recently opened through the app, most recent first; structured queries rank files in them higher.
    recent_folders: Vec<String>,
}

struct State {
    apps: Vec<AppEntry>,
    keywords: Vec<KeywordEntry>,
    history: History,
    path_history: PathHistory,
    files: Arc<FileConfig>,
    sessions: HashMap<u64, Arc<Session>>,
    next_session: u64,
    config_fingerprint: String,
}

struct SearchSources {
    apps: Vec<AppEntry>, keywords: Vec<KeywordEntry>, history: Vec<Execution>, files: Arc<FileConfig>,
}

impl State {
    fn sources(&self) -> SearchSources {
        SearchSources { apps: self.apps.clone(), keywords: self.keywords.clone(), history: self.history.entries.clone(), files: self.files.clone() }
    }
}

#[derive(uniffi::Object)]
pub struct SearchEngine {
    // UniFFI exposes shared objects across Swift tasks; state must satisfy Send + Sync.
    state: Mutex<State>,
    folder_index: FolderIndex,
    content_index: ContentIndex,
}

#[uniffi::export]
impl SearchEngine {
    #[uniffi::constructor]
    pub fn new(history_dir: String) -> Result<Self, SearchError> {
        Ok(Self { content_index: ContentIndex::new(&history_dir), folder_index: FolderIndex::new(&history_dir), state: Mutex::new(State {
            apps: Vec::new(), keywords: Vec::new(), path_history: PathHistory::load(&history_dir)?, history: History::load(history_dir)?, files: Arc::new(FileConfig::empty()),
            sessions: HashMap::new(), next_session: 1, config_fingerprint: String::new(),
        }) })
    }

    pub fn replace_apps(&self, items: Vec<AppEntry>) {
        let mut paths = HashSet::new();
        self.state.lock().expect("search state").apps = items.into_iter().filter_map(|mut item| {
            item.path = normalize_path(&item.path)?;
            paths.insert(item.path.clone()).then_some(item)
        }).collect();
    }

    pub fn set_config(&self, config: SearchConfig) -> Result<(), SearchError> {
        let files = Arc::new(FileConfig::new(&config)?);
        let fingerprint = format!("{config:?}");
        let mut state = self.state.lock().expect("search state");
        if state.config_fingerprint == fingerprint { return Ok(()); }
        state.config_fingerprint = fingerprint;
        state.keywords = config.keywords;
        state.files = files.clone();
        for session in state.sessions.values() { session.cancelled.store(true, Ordering::Release); }
        drop(state);
        self.folder_index.invalidate_rules(files);
        Ok(())
    }

    pub fn open_session(&self) -> u64 {
        let mut state = self.state.lock().expect("search state");
        let session = state.next_session;
        state.next_session += 1;
        state.sessions.insert(session, Arc::new(Session::empty()));
        session
    }

    pub fn search(&self, session: u64, query_id: u64, query: String, context: SearchContext) {
        let options = matches!(context, SearchContext::FileSearch).then(FileSearchOptions::default);
        self.search_request(session, query_id, query, context, options, false);
    }

    pub fn search_files(&self, session: u64, query_id: u64, query: String, options: FileSearchOptions) {
        // The compatibility entry has no error return: invalid structured options execute nothing.
        // AI callers use search_files_with_criteria to receive the validation error.
        let mut options = options;
        if let Some(criteria) = options.criteria.take() {
            if !query.is_empty() || options.filter_keyword.is_some() || !options.filter_keywords.is_empty() || options.modified_within_days.is_some() { return; }
            let Ok(criteria) = criteria.validated() else { return; };
            options.criteria = Some(criteria);
        }
        self.search_request(session, query_id, query, SearchContext::FileSearch, Some(options), false);
    }

    pub fn search_files_with_criteria(&self, session: u64, query_id: u64, criteria: crate::FileSearchCriteria) -> Result<(), SearchError> {
        self.search_structured(session, query_id, criteria, true)
    }

    pub fn search_files_without_content(&self, session: u64, query_id: u64, criteria: crate::FileSearchCriteria) -> Result<(), SearchError> {
        self.search_structured(session, query_id, criteria, false)
    }

    pub fn get_spotlight_directories(&self, session: u64, query_id: u64) -> Vec<String> {
        let state = self.state.lock().expect("search state");
        state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire))
            .and_then(|request| request.file_options.as_ref()).and_then(|options| options.criteria.as_ref())
            .map(|criteria| criteria.directories.clone()).unwrap_or_default()
    }

    pub fn get_file_search_results(&self, session: u64, query_id: u64, offset: u32, limit: u32) -> FileSearchResults {
        let Some(request) = self.file_snapshot(session, query_id) else {
            return FileSearchResults { query_id, rows: Vec::new(), total: 0, filter_counts: HashMap::new(), date_counts: HashMap::new() };
        };
        let rows = request.results.iter().skip(offset as usize).take(limit as usize)
            .map(|item| request.file_row(item).into_owned()).collect();
        FileSearchResults { query_id, rows, total: request.total,
            filter_counts: request.filter_counts.clone(), date_counts: request.date_counts.clone() }
    }

    pub fn project_file_rows(&self, mut rows: Vec<FileSearchRow>, mut options: FileSearchOptions) -> FileProjection {
        let files = self.state.lock().expect("search state").files.clone();
        options.removed_paths.retain(|path| matches!(std::path::Path::new(path).try_exists(), Ok(false)));
        if options.sort == FileSearchSort::Size || files.filters.iter().any(|f| files.prepare(&format!("{}:", f.keyword)).needs_size()) {
            for row in &mut rows {
                if row.size_bytes.is_none() && row.item.kind == SearchItemKind::File {
                    row.size_bytes = std::fs::metadata(&row.item.target).ok().map(|m| m.len());
                }
            }
        }
        project(&files, &options, rows.iter().map(|r| (&r.item, r.modified_at, r.size_bytes)))
    }

    pub fn diagnose_index(&self, path: String) -> IndexDiagnosis {
        let Some(path) = normalize_path(&path) else { return IndexDiagnosis::Missing; };
        self.folder_index.diagnose(&path)
    }

    pub fn get_spotlight_query(&self, session: u64, query_id: u64) -> Option<String> {
        let state = self.state.lock().expect("search state");
        let request = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire))?;
        let query = state.files.prepare(&effective_query(request));
        state.files.spotlight_query(&query, request.recall_options(&state.files, &query).as_ref(),
            matches!(request.context, SearchContext::FileSearch))
    }

    /// Spotlight query for folders whose names satisfy a concept; their contents are searched with `spotlight_branches`.
    pub fn get_spotlight_directory_query(&self, session: u64, query_id: u64) -> Option<String> {
        let state = self.state.lock().expect("search state");
        state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire))
            .and_then(|request| request.file_options.as_ref()).and_then(|options| options.criteria.as_ref())
            .and_then(|criteria| criteria.directory_query())
    }

    /// Chooses which discovered folders to search inside. Each Spotlight scope costs time, so ignored and uncommon
    /// locations are dropped, nested folders collapse into their outermost match, and at most
    /// `MAX_SPOTLIGHT_BRANCH_ROOTS` folders are kept, most recently modified first.
    pub fn spotlight_branches(&self, session: u64, query_id: u64, folders: Vec<Candidate>) -> Vec<crate::FileSearchSpotlightBranch> {
        let state = self.state.lock().expect("search state");
        let Some(criteria) = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire))
            .and_then(|request| request.file_options.as_ref()).and_then(|options| options.criteria.as_ref()) else { return Vec::new(); };
        let mut folders: Vec<_> = folders.into_iter().filter(|folder| folder.is_folder).filter_map(|mut folder| {
            folder.path = normalize_path(&folder.path)?;
            let level = state.files.priority(&folder);
            let allowed = !matches!(level, crate::PriorityLevel::Ignore | crate::PriorityLevel::NoIndex | crate::PriorityLevel::Low)
                || state.files.explicitly_includes_uncommon(&folder, criteria);
            (allowed && (criteria.directories.is_empty() || criteria.directories.iter().any(|root| within(&folder.path, root)))).then_some(folder)
        }).collect();
        folders.sort_by(|left, right| right.modified_at.cmp(&left.modified_at).then_with(|| left.path.cmp(&right.path)));
        let mut roots: Vec<String> = Vec::new();
        for folder in folders {
            if roots.len() == MAX_SPOTLIGHT_BRANCH_ROOTS { break; }
            if roots.iter().any(|root| within(&folder.path, root)) { continue; }
            roots.retain(|root| !within(root, &folder.path));
            roots.push(folder.path);
        }
        let mut branches: Vec<crate::FileSearchSpotlightBranch> = Vec::new();
        for root in roots {
            let expression = criteria.scoped_expression(&root);
            if expression.is_empty() { continue; }
            match branches.iter_mut().find(|branch| branch.expression == expression) {
                Some(branch) => branch.directories.push(root),
                None => branches.push(crate::FileSearchSpotlightBranch { expression, directories: vec![root] }),
            }
        }
        branches
    }

    pub fn ingest_candidates(&self, session: u64, query_id: u64, items: Vec<Candidate>) {
        self.merge_into(session, query_id, |request| {
            for mut item in items {
                if request.cancelled.load(Ordering::Relaxed) { return; }
                let Some(path) = normalize_path(&item.path) else { continue; };
                item.path = path.clone();
                match request.candidates.get_mut(&path) {
                    Some(existing) => merge_candidate(existing, item),
                    None => { request.candidates.insert(path, item); },
                }
            }
        });
    }

    /// Merges enhanced-index matches into a search already started with `search` or
    /// `search_files`, so its other results never wait for the index scan. Returns
    /// whether the published results changed.
    pub fn search_index(&self, session: u64, query_id: u64) -> bool {
        let (current, sources) = {
            let state = self.state.lock().expect("search state");
            let Some(current) = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id)
                && !request.cancelled.load(Ordering::Acquire)) else { return false; };
            (current.clone(), state.sources())
        };
        let parsed = sources.files.prepare(&effective_query(&current));
        let history: HashSet<String> = sources.history.iter()
            .filter(|entry| matches!(entry.key.kind, SearchItemKind::File | SearchItemKind::Folder))
            .map(|entry| entry.key.id.clone()).collect();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).expect("clock after Unix epoch").as_secs() as i64;
        let options = current.recall_options(&sources.files, &parsed);
        let (index_generation, indexed) = self.folder_index.query(&parsed, &sources.files, options.as_ref(),
            current.context.dialog_prefers_folders(), &history, now, &current.cancelled);
        let hits = current.content_criteria()
            .map(|criteria| self.content_index.search(index_generation, criteria, &indexed, &current.cancelled)).unwrap_or_default();
        if (indexed.is_empty() && hits.is_empty()) || self.folder_index.generation() != index_generation { return false; }
        self.merge_into(session, query_id, |request| {
            request.index_generation = Some(index_generation);
            request.add_content(hits);
            for (candidate, matched) in indexed {
                if request.cancelled.load(Ordering::Relaxed) { return; }
                request.indexed_matches.insert(candidate.path.clone(), matched);
                match request.candidates.get_mut(&candidate.path) {
                    Some(existing) => merge_candidate(existing, candidate),
                    None => { request.candidates.insert(candidate.path.clone(), candidate); },
                }
            }
        })
    }

    pub fn get_search_results(&self, session: u64, query_id: u64, offset: u32, limit: u32) -> Results {
        let state = self.state.lock().expect("search state");
        match state.sessions.get(&session).filter(|session| session.query_id == Some(query_id) && !session.cancelled.load(Ordering::Acquire)) {
            Some(session) => Results { query_id, items: session.results.iter().skip(offset as usize).take(limit as usize).cloned().collect(), total: session.total.min(u64::from(u32::MAX)) as u32 },
            None => Results { query_id, items: Vec::new(), total: 0 },
        }
    }

    pub fn cancel_request(&self, session: u64, query_id: u64) {
        let state = self.state.lock().expect("search state");
        if let Some(current) = state.sessions.get(&session).filter(|current| current.query_id == Some(query_id)) {
            current.cancelled.store(true, Ordering::Release);
        }
    }

    pub fn release_session(&self, session: u64) {
        let current = self.state.lock().expect("search state").sessions.remove(&session);
        if let Some(current) = current { current.cancelled.store(true, Ordering::Release); }
    }

    pub fn configure_folder_index(&self, config: FolderIndexConfig) -> Result<FolderIndexStatus, SearchError> {
        let files = self.state.lock().expect("search state").files.clone();
        let enabled = config.enabled;
        let status = self.folder_index.configure(config, files)?;
        if !enabled { self.reset_content_index(true)?; }
        Ok(status)
    }

    pub fn reset_content_index(&self, remove_files: bool) -> Result<(), SearchError> {
        self.content_index.reset(&self.folder_index, remove_files)
    }

    pub fn content_index_bytes(&self) -> i64 { self.content_index.bytes() }

    pub fn refresh_content_index(&self, generation: u64) -> Result<(), SearchError> {
        self.content_index.refresh(&self.folder_index, generation)
    }

    pub fn content_tasks(&self, generation: u64) -> Vec<ContentTask> {
        if self.folder_index.generation() != generation { return vec![]; }
        self.content_index.tasks(generation)
    }

    pub fn extract_text(&self, task: ContentTask) -> Option<String> { task.extract() }

    pub fn save_content(&self, generation: u64, tasks: Vec<ContentTask>) -> Result<(), SearchError> {
        if self.folder_index.generation() != generation { return Ok(()); }
        self.content_index.save(generation, tasks)
    }

    pub fn directory_content_tasks(&self, session: u64, query_id: u64, home: String, terms: Vec<String>) -> Vec<ContentTask> {
        let (current, files) = {
            let state = self.state.lock().unwrap();
            (state.sessions.get(&session).cloned(), state.files.clone())
        };
        let Some(current) = current.filter(|r| r.query_id == Some(query_id) && !r.cancelled.load(Ordering::Acquire)) else { return vec![]; };
        let Some(criteria) = current.content_criteria() else { return vec![]; };
        let mut roots = criteria.directories.clone();
        if roots.is_empty() && !terms.is_empty() {
            roots = self.folder_index.content_directories(&terms);
            for base in [home.as_str(), "/private/tmp"] {
                if let Ok(entries) = std::fs::read_dir(base) {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().to_lowercase();
                        if terms.iter().any(|term| name.contains(term)) && entry.file_type().is_ok_and(|t| t.is_dir()) {
                            if let Some(path) = entry.path().to_str().and_then(normalize_path) { roots.push(path); }
                        }
                    }
                }
            }
        }
        roots.sort(); roots.dedup();
        roots.retain(|path| path != "/" && path != &home && path != "/private/tmp" && criteria.path_fragments.iter()
            .all(|f| path.to_lowercase().contains(&f.to_lowercase())));
        if roots.is_empty() && (!terms.is_empty() || !criteria.directories.is_empty()) { return vec![]; }
        self.content_index.directory_tasks(&self.folder_index, roots, &files, criteria, &current.cancelled)
    }

    pub fn ingest_content(&self, session: u64, query_id: u64, tasks: Vec<ContentTask>) {
        let current = self.state.lock().unwrap().sessions.get(&session).cloned();
        let Some(current) = current.filter(|r| r.query_id == Some(query_id) && !r.cancelled.load(Ordering::Acquire)) else { return; };
        let Some(criteria) = current.content_criteria() else { return; };
        let hits = self.content_index.immediate(criteria, tasks);
        self.merge_into(session, query_id, |request| request.add_content(hits));
    }

    pub fn rebuild_folder_index(&self, generation: u64, event_id: u64) -> Result<FolderIndexStatus, SearchError> {
        self.folder_index.rebuild(generation, event_id)
    }

    pub fn apply_fs_events(&self, generation: u64, events: Vec<FolderIndexEvent>) -> Result<FolderIndexStatus, SearchError> {
        self.folder_index.apply(generation, events)
    }

    /// Returns false only when a non-waiting shutdown flush finds the writer busy.
    pub fn flush_folder_index(&self, generation: u64, wait_for_writer: bool) -> Result<bool, SearchError> {
        if !self.folder_index.flush(generation, wait_for_writer)? { return Ok(false); }
        if self.folder_index.generation() != generation { return Ok(true); }
        self.content_index.flush(generation, wait_for_writer)
    }

    pub fn folder_index_status(&self) -> FolderIndexStatus { self.folder_index.status() }

    pub fn record_execution(&self, key: HistoryKey, used_query: String, parameters: Option<String>) -> Result<(), SearchError> {
        if matches!(key.kind, SearchItemKind::Filter | SearchItemKind::MoreResults) { return Ok(()); }
        self.state.lock().expect("search state").history.record(key, used_query, parameters)
    }

    pub fn record_path_visit(&self, path: String, is_folder: bool, source_app: String) -> Result<(), SearchError> {
        self.state.lock().expect("search state").path_history.record(path, is_folder, source_app)
    }

    pub fn get_path_history(&self, limit: u32, source_app: Option<String>) -> Vec<PathHistoryEntry> {
        let state = self.state.lock().expect("search state");
        state.path_history.entries.iter()
            .filter(|entry| {
                let candidate = Candidate { path: entry.path.clone(), name: std::path::Path::new(&entry.path).file_name().and_then(|name| name.to_str()).unwrap_or("/").to_owned(),
                    is_folder: entry.is_folder, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() };
                !matches!(state.files.priority(&candidate), crate::PriorityLevel::Ignore | crate::PriorityLevel::NoIndex)
            })
            .filter(|entry| source_app.as_ref().is_none_or(|source| source == &entry.source_app))
            .take(limit as usize)
            .map(|entry| PathHistoryEntry {
                path: entry.path.clone(), is_folder: entry.is_folder,
                last_visit: (entry.visited_at / 1_000_000_000) as i64,
                source_app: entry.source_app.clone(),
            }).collect()
    }

    pub fn remove_path_history(&self, path: String) -> Result<(), SearchError> {
        self.state.lock().expect("search state").path_history.remove(&path)
    }
}

impl SearchEngine {
    fn search_structured(&self, session: u64, query_id: u64, criteria: crate::FileSearchCriteria, include_content: bool) -> Result<(), SearchError> {
        let criteria = criteria.validated()?;
        self.search_request(session, query_id, String::new(), SearchContext::FileSearch,
            Some(FileSearchOptions { criteria: Some(criteria), ..FileSearchOptions::default() }), include_content);
        Ok(())
    }

    fn search_request(&self, session: u64, query_id: u64, query: String, context: SearchContext, options: Option<FileSearchOptions>, include_content: bool) {
        let (mut request, sources, path_history, previous) = {
            let mut state = self.state.lock().expect("search state");
            let Some(current) = state.sessions.get(&session) else { return; };
            if current.query_id.is_some_and(|latest| query_id <= latest) { return; }
            current.cancelled.store(true, Ordering::Release);
            let request = Session { query_id: Some(query_id), query, context, file_options: options, content: include_content.then(HashMap::new), ..Session::empty() };
            let previous = state.sessions.insert(session, Arc::new(request.clone()));
            (request, state.sources(), state.path_history.entries.clone(), previous)
        };
        drop(previous);
        let structured = request.file_options.as_ref().is_some_and(|o| o.criteria.is_some());
        if structured {
            for visit in &path_history {
                let folder = if visit.is_folder { visit.path.clone() } else {
                    std::path::Path::new(&visit.path).parent().and_then(|parent| parent.to_str()).unwrap_or("/").to_owned()
                };
                if folder != "/" && !request.recent_folders.contains(&folder) { request.recent_folders.push(folder); }
                if request.recent_folders.len() == 200 { break; }
            }
        }
        if let Some(options) = request.file_options.as_mut() {
            options.removed_paths.retain(|path| matches!(std::path::Path::new(path).try_exists(), Ok(false)));
        }
        let parsed = sources.files.prepare(&effective_query(&request));
        let matcher = IndexedNameMatcher::new(&parsed);
        for visit in path_history {
            if request.cancelled.load(Ordering::Relaxed) { return; }
            let name = std::path::Path::new(&visit.path).file_name().and_then(|name| name.to_str()).unwrap_or("/");
            // Skip filesystem lookups for unrelated visits, especially paths on slow volumes.
            if !parsed.filename_words.is_empty() && matcher.matched(name, false, || true).is_none() { continue; }
            let Ok(metadata) = std::fs::metadata(&visit.path) else { continue; };
            let mut candidate = Candidate {
                path: visit.path.clone(), name: name.to_owned(), is_folder: visit.is_folder, content_types: Vec::new(),
                modified_at: metadata.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|t| t.as_secs() as i64),
                size_bytes: (!visit.is_folder).then_some(metadata.len()),
                last_used_at: Some((visit.visited_at / 1_000_000_000) as i64), use_count: 0,
                ..Default::default()
            };
            if let Some(criteria) = request.file_options.as_ref().and_then(|options| options.criteria.as_ref()) {
                if criteria.accepts_base(&candidate) && !matches!(sources.files.priority(&candidate), crate::PriorityLevel::Ignore | crate::PriorityLevel::NoIndex) {
                    crate::file_metadata::enrich(&mut candidate, criteria);
                }
            }
            request.candidates.insert(visit.path, candidate);
        }
        update_results(&sources, &mut request);
        self.publish_request(session, request);
    }

    fn file_snapshot(&self, session: u64, query_id: u64) -> Option<Arc<Session>> {
        let state = self.state.lock().expect("search state");
        state.sessions.get(&session).filter(|request| request.query_id == Some(query_id)
            && !request.cancelled.load(Ordering::Acquire)).cloned()
    }

    // Serialize competing sources for one query without blocking typing,
    // cancellation, or reads in other windows behind a large result sort.
    fn merge_into(&self, session: u64, query_id: u64, merge: impl FnOnce(&mut Session)) -> bool {
        let Some(merging) = self.file_snapshot(session, query_id).map(|s| s.merging.clone()) else { return false; };
        let _guard = merging.lock().expect("query merge");
        let (current, sources) = {
            let state = self.state.lock().expect("search state");
            let Some(current) = state.sessions.get(&session).filter(|r| Arc::ptr_eq(&r.merging, &merging)
                && !r.cancelled.load(Ordering::Acquire)) else { return false; };
            (current.clone(), state.sources())
        };
        let mut request = (*current).clone();
        merge(&mut request);
        if request.cancelled.load(Ordering::Acquire) { return false; }
        update_results(&sources, &mut request);
        self.publish_request(session, request)
    }

    fn publish_request(&self, session: u64, request: Session) -> bool {
        let mut state = self.state.lock().expect("search state");
        // An unmount or scope change can invalidate a scan while other sources are merging.
        if request.index_generation.is_some_and(|generation| self.folder_index.generation() != generation) { return false; }
        if !state.sessions.get(&session).is_some_and(|current| current.query_id == request.query_id
            && Arc::ptr_eq(&current.cancelled, &request.cancelled) && !current.cancelled.load(Ordering::Acquire)) {
            return false;
        }
        let previous = state.sessions.insert(session, Arc::new(request));
        drop(state);
        drop(previous);
        true
    }

}

/// Apply order to the concatenation of the last ranked snapshot and rows.
#[derive(uniffi::Record)]
pub struct FileSearchDelta {
    pub rows: Vec<FileSearchRow>,
    pub order: Vec<u64>,
}

/// Each consumer keeps its own snapshot for the lifetime of a single query.
#[derive(Default, uniffi::Object)]
pub struct FileSearchCursor {
    previous: Mutex<Option<Arc<Session>>>,
}

#[uniffi::export]
impl FileSearchCursor {
    #[uniffi::constructor]
    pub fn new() -> Self { Self::default() }

    pub fn read(&self, engine: &SearchEngine, session: u64, query_id: u64) -> Option<FileSearchDelta> {
        let mut previous = self.previous.lock().expect("file search cursor");
        let current = engine.file_snapshot(session, query_id)?;
        if previous.as_ref().is_some_and(|old| Arc::ptr_eq(old, &current)) { return None; }
        let old = previous.replace(current.clone());
        let old_items = old.as_ref().map_or(&[][..], |snapshot| snapshot.results.as_slice());
        let positions: HashMap<_, _> = old_items.iter().enumerate().map(|(i, item)| (&item.target, i)).collect();
        let mut rows = Vec::new();
        let mut order = Vec::with_capacity(current.results.len());
        for item in &current.results {
            let row = current.file_row(item);
            if let (Some(snapshot), Some(&i)) = (&old, positions.get(&item.target)) {
                if row == snapshot.file_row(&old_items[i]) {
                    order.push(i as u64);
                    continue;
                }
            }
            order.push((old_items.len() + rows.len()) as u64);
            rows.push(row.into_owned());
        }
        if order.iter().copied().eq(0..old_items.len() as u64) { return None; }
        Some(FileSearchDelta { rows, order })
    }
}

// Compare exactly the fields visible across UniFFI without copying unchanged paths and excerpts.
#[derive(PartialEq)]
struct FileRowRef<'a> {
    item: &'a SearchItem,
    content_matched: bool,
    content_snippet: Option<&'a str>,
    modified_at: Option<i64>,
    added_at: Option<i64>,
    created_at: Option<i64>,
    size_bytes: Option<u64>,
    source_matched: bool,
}

impl FileRowRef<'_> {
    fn into_owned(self) -> FileSearchRow {
        FileSearchRow { item: self.item.clone(), content_matched: self.content_matched,
            content_snippet: self.content_snippet.map(str::to_owned), modified_at: self.modified_at,
            added_at: self.added_at, created_at: self.created_at, size_bytes: self.size_bytes,
            source_matched: self.source_matched }
    }
}

impl Session {
    // When the text itself anchors recall, retain other categories and dates for the sidebar.
    fn recall_options(&self, files: &FileConfig, query: &crate::query::ParsedQuery) -> Option<FileSearchOptions> {
        let mut options = self.file_options.clone()?;
        if options.criteria.is_none() && (query.filename_words.iter().any(|word| word.chars().count() >= 2) || files.browses(query, None)) {
            options.modified_within_days = None;
            options.filter_keywords.clear();
        }
        Some(options)
    }

    fn file_row<'a>(&'a self, item: &'a SearchItem) -> FileRowRef<'a> {
        let criteria = self.file_options.as_ref().and_then(|options| options.criteria.as_ref());
        let candidate = self.candidates.get(&item.target);
        let evidence = self.content.as_ref().and_then(|hits| hits.get(&item.target));
        FileRowRef { item,
            content_matched: evidence.is_some_and(|hit| !hit.terms.is_empty()),
            content_snippet: evidence.map(|hit| hit.snippet.as_str()),
            modified_at: candidate.and_then(|candidate| candidate.modified_at),
            added_at: candidate.and_then(|candidate| candidate.added_at),
            created_at: candidate.and_then(|candidate| candidate.created_at),
            size_bytes: candidate.and_then(|candidate| candidate.size_bytes),
            source_matched: candidate.is_some_and(|candidate| criteria.is_some_and(|criteria| criteria.source_matches(candidate))),
        }
    }

    fn content_criteria(&self) -> Option<&crate::FileSearchCriteria> {
        self.content.as_ref()?;
        self.file_options.as_ref()?.criteria.as_ref()
    }

    fn add_content(&mut self, hits: Vec<(Candidate, Evidence)>) {
        let Some(content) = &mut self.content else { return; };
        for (item, evidence) in hits {
            content.insert(item.path.clone(), evidence);
            if let Some(existing) = self.candidates.get_mut(&item.path) { merge_candidate(existing, item); }
            else { self.candidates.insert(item.path.clone(), item); }
        }
    }
    fn empty() -> Self {
        Self { query_id: None, results: Vec::new(), total: 0, filter_counts: HashMap::new(), date_counts: HashMap::new(), query: String::new(), context: SearchContext::Launcher,
            candidates: HashMap::new(), cancelled: Arc::new(AtomicBool::new(false)), merging: Arc::default(), index_generation: None,
            file_options: None, indexed_matches: HashMap::new(),
            content: None, recent_folders: Vec::new() }
    }
}

fn path_kind(kind: &SearchItemKind) -> bool {
    matches!(kind, SearchItemKind::Application | SearchItemKind::File | SearchItemKind::Folder | SearchItemKind::FilterFolder)
}

fn identity(item: &SearchItem) -> String {
    // Paths are deduplicated case-insensitively, as the original does.
    if path_kind(&item.kind) { format!("path:{}", item.target.to_lowercase()) } else { format!("{:?}:{}", item.kind, item.id) }
}

type HistoryById<'a> = HashMap<&'a str, Vec<&'a Execution>>;

fn history_by_id(entries: &[Execution]) -> HistoryById<'_> {
    let mut by_id = HistoryById::new();
    for entry in entries {
        by_id.entry(&entry.key.id).or_default().push(entry);
    }
    by_id
}

fn collect_ranked(state: &SearchSources, request: &Session) -> Vec<RankedItem> {
    let history = history_by_id(&state.history);
    let mut candidates = match request.context {
        SearchContext::Launcher => launch_candidates(&state.apps, &state.keywords, &history, &request.query),
        SearchContext::FileManager => keyword_candidates(
            state.keywords.iter().filter(|keyword| keyword.kind == SearchItemKind::Command),
            &history, &request.query,
        ),
        _ => Vec::new(),
    };
    let parsed = state.files.prepare(&effective_query(request));
    if matches!(request.context, SearchContext::FileSearch) && parsed.filename_words.is_empty() && parsed.path_groups.is_empty()
        && !state.files.browses(&parsed, request.file_options.as_ref()) { return candidates; }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).expect("clock after Unix epoch").as_secs() as i64;
    let matcher = IndexedNameMatcher::new(&parsed);
    let mut paths: Vec<_> = request.candidates.values().collect();
    paths.sort_by(|left, right| left.path.cmp(&right.path));
    for (index, candidate) in paths.into_iter().enumerate() {
        if index % 64 == 0 && request.cancelled.load(Ordering::Acquire) { return Vec::new(); }
        let options = request.file_options.as_ref();
        let criteria = options.and_then(|options| options.criteria.as_ref());
        let evidence = request.content.as_ref().and_then(|hits| hits.get(&candidate.path));
        if criteria.is_some_and(|criteria| !criteria.accepts(candidate, evidence)) { continue; }
        let hide_low = options.is_some_and(|options| !options.include_uncommon)
            && !criteria.is_some_and(|criteria| state.files.explicitly_includes_uncommon(candidate, criteria));
        let path_history = history.get(candidate.path.as_str());
        let previously_selected = path_history.is_some_and(|entries| entries.iter().any(|entry|
            matches!(entry.key.kind, SearchItemKind::File | SearchItemKind::Folder)));
        let indexed = request.indexed_matches.get(&candidate.path);
        if let Some((order, mut matched)) = state.files.matched(candidate, &matcher, now, hide_low, previously_selected, indexed) {
            if let Some(criteria) = criteria {
                let Some(filename) = criteria.filename_match(&candidate.name) else { continue; };
                matched = filename;
                matched.score = matched.score.saturating_add(criteria.relevance(candidate, &request.recent_folders, now, evidence));
            }
            let history = path_history.into_iter().flatten().copied();
            let mut ranked = RankedItem::from_history(file_item(candidate, matched.positions), matched.score, history, &request.query);
            if let Some(criteria) = criteria {
                let mut priority = order.priority;
                if priority < 0 && state.files.explicitly_includes_uncommon(candidate, criteria) { priority = 0; }
                ranked.score = crate::files::structured_score(candidate, priority, matched.score, ranked.recent, now);
                ranked.order.priority = priority.min(0);
            } else {
                ranked.order = order;
                ranked.selections = ranked.selections.max(candidate.use_count);
                ranked.modified_at = candidate.modified_at;
                if let Some(used) = candidate.last_used_at {
                    ranked.recent = ranked.recent.max(Some((used.max(0) as u64).saturating_mul(1_000_000_000)));
                }
            }
            candidates.push(ranked);
        }
    }
    if matches!(request.context, SearchContext::Launcher) && !request.query.is_empty() {
        for filter in &state.files.filters {
            if !filter.keyword.to_lowercase().starts_with(&request.query.to_lowercase()) { continue; }
            let completion = format!("{}: ", filter.keyword);
            let key = HistoryKey { kind: SearchItemKind::Filter, id: filter.keyword.clone() };
            let item = SearchItem {
                kind: SearchItemKind::Filter, id: filter.keyword.clone(), title: filter.title.clone(), subtitle: completion.clone(),
                target: completion, keyword: Some(format!("{}:", filter.keyword)), parameters: None,
                highlight_positions: Vec::new(), hotkey: None, history_key: key,
            };
            candidates.push(RankedItem::new(item, 1, &history, &request.query));
            for path in &filter.search_in_folders {
                let candidate = Candidate { path: path.clone(), name: std::path::Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or("/").to_owned(),
                    is_folder: true, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() };
                if matches!(state.files.priority(&candidate), crate::PriorityLevel::Ignore | crate::PriorityLevel::NoIndex) { continue; }
                let mut item = file_item(&candidate, Vec::new());
                item.kind = SearchItemKind::FilterFolder;
                item.keyword = Some(format!("{}:", filter.keyword));
                candidates.push(RankedItem::new(item, 1, &history, &request.query));
            }
        }
    }
    let mut unique: Vec<RankedItem> = Vec::new();
    let mut indexes: HashMap<String, usize> = HashMap::new();
    for candidate in candidates {
        let key = identity(&candidate.item);
        if let Some(index) = indexes.get(&key).copied() {
            let existing = &mut unique[index];
            existing.score = existing.score.max(candidate.score);
            existing.modified_at = existing.modified_at.max(candidate.modified_at);
            existing.exact = existing.exact.max(candidate.exact);
            existing.exact_count = existing.exact_count.max(candidate.exact_count);
            existing.selections = existing.selections.max(candidate.selections);
            existing.prefix = existing.prefix.max(candidate.prefix);
            existing.recent = existing.recent.max(candidate.recent);
            existing.order = existing.order.max(candidate.order);
            if candidate.item.kind == SearchItemKind::FilterFolder && existing.item.kind != SearchItemKind::Application {
                existing.item = candidate.item;
            }
        } else {
            indexes.insert(key, unique.len());
            unique.push(candidate);
        }
    }
    unique
}

fn more_item(query: &str, tail: bool) -> SearchItem {
    let id = format!("{}:{}", if tail { "more-tail" } else { "more" }, query);
    SearchItem {
        kind: SearchItemKind::MoreResults, id: id.clone(), title: format!("展示更多“{query}”的文件搜索结果"), subtitle: String::new(),
        target: query.to_owned(), keyword: None, parameters: None, highlight_positions: Vec::new(), hotkey: None,
        history_key: HistoryKey { kind: SearchItemKind::MoreResults, id },
    }
}

/// The original inserts "more" at index 8 before truncating, so that row takes one of the 50 slots,
/// and appends a second one when the list was cut.
struct ResultShape {
    more: bool,
    tail: bool,
    kept: usize,
}

impl ResultShape {
    fn new(total: usize, launcher: bool, limit: usize) -> Self {
        let more = launcher && total > 9;
        let entries = total + usize::from(more);
        Self { more, tail: launcher && entries > limit, kept: if more { limit - 1 } else { limit } }
    }

    fn apply(&self, ordered: Vec<SearchItem>, query: &str) -> Vec<SearchItem> {
        let mut results: Vec<_> = ordered.into_iter().take(self.kept).collect();
        if self.more { results.insert(8, more_item(query, false)); }
        if self.tail { results.push(more_item(query, true)); }
        results
    }
}

fn effective_query(request: &Session) -> String {
    match request.file_options.as_ref().and_then(|options| options.filter_keyword.as_ref()) {
        Some(keyword) => format!("{}: {}", keyword.trim_end_matches(':'), request.query),
        None => request.query.clone(),
    }
}

// Facets count distinct ranked rows before paging. Each dimension keeps the other one's selection.
fn project<'a>(files: &FileConfig, options: &FileSearchOptions,
    rows: impl Iterator<Item = (&'a SearchItem, Option<i64>, Option<u64>)>) -> FileProjection {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    let mut result = FileProjection::default();
    let filters: Vec<_> = files.filters.iter().map(|f| {
        let query = files.prepare(&format!("{}:", f.keyword));
        (f.keyword.as_str(), options.filter_keywords.contains(&f.keyword), query)
    }).collect();
    let mut keys = Vec::new();
    let mut candidate = Candidate::default();
    let mut counts = vec![0u64; filters.len()];
    for (i, (item, modified_at, size)) in rows.enumerate() {
        if options.sort != FileSearchSort::Relevance { keys.push((item, modified_at, size)); }
        if options.removed_paths.iter().any(|path| within(&item.target, path)) { continue; }
        let recent = |days: u32| modified_at.is_some_and(|t| t >= now - i64::from(days) * 86400);
        let in_range = options.modified_within_days.is_none_or(recent);
        let mut selected = options.filter_keywords.is_empty();
        candidate.path.clone_from(&item.target);
        candidate.name.clone_from(&item.title);
        candidate.is_folder = item.kind == SearchItemKind::Folder;
        candidate.modified_at = modified_at;
        candidate.size_bytes = size;
        if in_range { *result.filter_counts.entry(String::new()).or_default() += 1; }
        for ((_, active, query), count) in filters.iter().zip(&mut counts) {
            if (in_range || *active) && files.matches_filter(&candidate, query, now) {
                selected |= active;
                if in_range { *count += 1; }
            }
        }
        if selected {
            for days in [0, 1, 7, 30, 90] {
                if days == 0 || recent(days) { *result.date_counts.entry(days).or_default() += 1; }
            }
        }
        if in_range && selected { result.indices.push(i as u32); }
    }
    for ((keyword, _, _), count) in filters.iter().zip(counts) {
        if count != 0 { result.filter_counts.insert((*keyword).to_owned(), count); }
    }
    if options.sort != FileSearchSort::Relevance {
        result.indices.sort_by(|&a, &b| {
            let (a, at, az) = keys[a as usize];
            let (b, bt, bz) = keys[b as usize];
            let order = match options.sort {
                FileSearchSort::Name => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
                FileSearchSort::Path => a.target.to_lowercase().cmp(&b.target.to_lowercase()),
                FileSearchSort::Modified if at.is_some() != bt.is_some() => return bt.is_some().cmp(&at.is_some()),
                FileSearchSort::Size if az.is_some() != bz.is_some() => return bz.is_some().cmp(&az.is_some()),
                FileSearchSort::Modified => at.cmp(&bt),
                FileSearchSort::Size => az.cmp(&bz),
                FileSearchSort::Relevance => unreachable!(),
            };
            (if options.ascending { order } else { order.reverse() }).then_with(|| a.target.cmp(&b.target))
        });
    }
    result
}

impl SearchContext {
    fn dialog_prefers_folders(&self) -> Option<bool> {
        match self {
            Self::Dialog => Some(false),
            Self::FolderDialog => Some(true),
            _ => None,
        }
    }
}

fn update_results(state: &SearchSources, request: &mut Session) {
    let launcher = matches!(request.context, SearchContext::Launcher);
    let mut ordered = merge(collect_ranked(state, request), launcher);
    // Keep relevance within each type, including after a later source supplies more matches.
    if let Some(folders) = request.context.dialog_prefers_folders() {
        let preferred = if folders { SearchItemKind::Folder } else { SearchItemKind::File };
        ordered.sort_by_key(|item| item.kind != preferred);
    }
    if let Some(options) = request.file_options.as_ref().filter(|o| o.criteria.is_none() || o.sort != FileSearchSort::Relevance) {
        let projection = project(&state.files, options, ordered.iter().map(|item| {
            let candidate = &request.candidates[&item.target];
            (item, candidate.modified_at, candidate.size_bytes)
        }));
        request.filter_counts = projection.filter_counts;
        request.date_counts = projection.date_counts;
        // If the sidebar itself scoped recall, there is no count for the omitted dates or types.
        if options.criteria.is_none() && (!options.filter_keywords.is_empty() || options.modified_within_days.is_some()) {
            let query = state.files.prepare(&effective_query(request));
            let recall = request.recall_options(&state.files, &query).unwrap();
            if recall.modified_within_days.is_some() { request.date_counts.clear(); }
            else if !recall.filter_keywords.is_empty() { request.filter_counts.clear(); }
        }
        if options.sort != FileSearchSort::Relevance {
            let mut items: Vec<_> = ordered.into_iter().map(Some).collect();
            ordered = projection.indices.into_iter().map(|i| items[i as usize].take().unwrap()).collect();
        } else if projection.indices.len() != ordered.len() {
            let mut keep = projection.indices.into_iter().peekable();
            let mut index = 0;
            ordered.retain(|_| {
                let retained = keep.next_if_eq(&index).is_some();
                index += 1;
                retained
            });
        }
    }
    let total = ordered.len();
    let limit = if launcher { 50 } else if matches!(request.context, SearchContext::FileSearch) { usize::MAX } else { 300 };
    let shape = ResultShape::new(total, launcher, limit);
    request.results = shape.apply(ordered, &request.query);
    request.total = total as u64;
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum RankGroup {
    ExactQuery,
    Keyword,
    AppName,
    Ordinary,
    SupplementalExact,
    Supplemental,
    WeakApp,
}

struct RankedItem {
    item: SearchItem,
    score: i32,
    modified_at: Option<i64>,
    exact: Option<u64>,
    exact_count: usize,
    selections: u64,
    prefix: Option<u64>,
    recent: Option<u64>,
    order: FileOrder,
}

impl RankedItem {
    fn new(item: SearchItem, score: i32, history: &HistoryById<'_>, query: &str) -> Self {
        let entries = history.get(item.history_key.id.as_str()).into_iter().flatten().copied();
        Self::from_history(item, score, entries, query)
    }

    fn from_history<'a>(item: SearchItem, score: i32, entries: impl Iterator<Item = &'a Execution>, query: &str) -> Self {
        let mut ranked = Self { item, score, modified_at: None, exact: None, exact_count: 0, selections: 0, prefix: None, recent: None, order: FileOrder::default() };
        // History::organize returns newest first. Limit learned spellings, not the
        // execution log: repeat selections for the same spelling still count.
        let mut spellings = Vec::new();
        let mut normalized = None;
        for entry in entries.filter(|entry| entry.key == ranked.item.history_key) {
            ranked.selections += 1;
            ranked.recent = ranked.recent.max(Some(entry.timestamp));
            if query.trim().is_empty() { continue; }
            let input = normalized.get_or_insert_with(|| query.to_lowercase());
            let used = entry.used_query.to_lowercase();
            let exact = used == *input;
            let prefix = ranked.item.keyword.is_some() && used.starts_with(input.as_str());
            if !spellings.contains(&used) {
                if spellings.len() == 8 { continue; }
                spellings.push(used);
            }
            if exact {
                ranked.exact_count += 1;
                ranked.exact = ranked.exact.max(Some(entry.timestamp));
            } else if prefix {
                ranked.prefix = ranked.prefix.max(Some(entry.timestamp));
            }
        }
        ranked
    }

    fn group(&self) -> RankGroup {
        if self.order.supplemental.0 {
            if self.exact.is_some() { RankGroup::SupplementalExact } else { RankGroup::Supplemental }
        }
        else if self.exact.is_some() { RankGroup::ExactQuery }
        else if self.item.keyword.is_some() { RankGroup::Keyword }
        else if self.item.kind != SearchItemKind::Application { RankGroup::Ordinary }
        // The matcher reserves 1 for fallback subsequences and 0 for purpose-only hits.
        else if self.score > 1 { RankGroup::AppName }
        else { RankGroup::WeakApp }
    }
}

fn merge(mut candidates: Vec<RankedItem>, launcher: bool) -> Vec<SearchItem> {
    use RankGroup::*;
    candidates.sort_by(|left, right| {
        let group = left.group();
        group.cmp(&right.group()).then_with(|| match group {
            ExactQuery | SupplementalExact => right.exact_count.cmp(&left.exact_count).then_with(|| right.exact.cmp(&left.exact)),
            Keyword => right.prefix.cmp(&left.prefix),
            AppName | WeakApp => right.score.cmp(&left.score).then_with(|| right.recent.cmp(&left.recent)),
            Ordinary | Supplemental if launcher => right.order.cmp(&left.order)
                .then_with(|| right.score.cmp(&left.score))
                .then_with(|| right.modified_at.cmp(&left.modified_at))
                .then_with(|| right.recent.cmp(&left.recent)),
            Ordinary | Supplemental => right.order.cmp(&left.order)
                .then_with(|| right.score.cmp(&left.score))
                .then_with(|| right.selections.cmp(&left.selections))
                .then_with(|| right.recent.cmp(&left.recent))
                .then_with(|| right.modified_at.cmp(&left.modified_at)),
        })
    });
    // Only ordinary results consume the ten slots before weak apps. More rows are added later.
    if candidates.last().is_some_and(|item| item.group() == WeakApp) {
        let ordinary = candidates.partition_point(|item| item.group() < Ordinary);
        let weak = candidates.partition_point(|item| item.group() < WeakApp);
        let split = ordinary + 10;
        if split < weak { candidates[split..].rotate_left(weak - split); }
    }
    candidates.into_iter().map(|candidate| candidate.item).collect()
}

fn launch_candidates(apps: &[AppEntry], keywords: &[KeywordEntry], history: &HistoryById<'_>, query: &str) -> Vec<RankedItem> {
    let mut candidates = Vec::new();
    let parsed = crate::query::parse(query);
    if !parsed.skip_apps {
        let matcher = PreparedFuzzy::new(query, true);
        for app in apps {
            let display_match = matcher.matched(&app.display_name);
            let alternate_match = if app.alternate_name == app.display_name { None } else { matcher.matched(&app.alternate_name) };
            let (score, positions) = match (display_match, alternate_match) {
                (Some(display), Some(alternate)) if alternate.score > display.score => (alternate.score, Vec::new()),
                (Some(display), _) => (display.score, display.positions),
                (None, Some(alternate)) => (alternate.score, Vec::new()),
                (None, None) if !query.trim().is_empty() && app.search_terms.iter()
                    .any(|term| crate::matcher::keyword_matches(term, query)) => (0, Vec::new()),
                (None, None) => continue,
            };
            let key = HistoryKey { kind: SearchItemKind::Application, id: app.path.clone() };
            let item = SearchItem {
                kind: key.kind.clone(), id: key.id.clone(), title: app.display_name.clone(), subtitle: app.path.clone(),
                target: app.path.clone(), keyword: None, parameters: None, highlight_positions: positions,
                hotkey: None, history_key: key,
            };
            candidates.push(RankedItem::new(item, score, history, query));
        }
    }
    candidates.extend(keyword_candidates(keywords.iter(), history, query));
    if let Some(target) = url_target(query) {
        let key = HistoryKey { kind: SearchItemKind::Url, id: target.clone() };
        let item = SearchItem {
            kind: SearchItemKind::Url, id: target.clone(), title: query.to_owned(), subtitle: "在浏览器中打开".into(),
            target, keyword: None, parameters: None, highlight_positions: Vec::new(), hotkey: None, history_key: key,
        };
        candidates.push(RankedItem::new(item, 1, history, query));
    }
    candidates
}

fn keyword_candidates<'a>(keywords: impl Iterator<Item = &'a KeywordEntry>, history: &HistoryById<'_>, query: &str) -> Vec<RankedItem> {
    let mut candidates = Vec::new();
    let normalized_query = query.to_lowercase();
    for keyword in keywords {
        if keyword.keyword.is_empty() { continue; }
        let normalized_keyword = keyword.keyword.to_lowercase();
        let parameters = if normalized_keyword.starts_with(&normalized_query) {
            None
        } else if let Some((input_keyword, parameters)) = query.split_once(' ') {
            if input_keyword.to_lowercase() != normalized_keyword { continue; }
            Some(parameters.to_owned())
        } else { continue; };
        let key = HistoryKey { kind: keyword.kind.clone(), id: keyword.id.clone() };
        let item = SearchItem {
            kind: keyword.kind.clone(), id: keyword.id.clone(), title: keyword.title.clone(),
            subtitle: parameters.clone().unwrap_or_else(|| keyword.keyword.clone()),
            target: keyword.target.clone(), keyword: Some(keyword.keyword.clone()), parameters,
            highlight_positions: Vec::new(), hotkey: keyword.hotkey.clone(), history_key: key,
        };
        candidates.push(RankedItem::new(item, 1, history, query));
    }
    candidates
}

#[cfg(test)]
fn collect_results(apps: &[AppEntry], keywords: &[KeywordEntry], history: &[Execution], query: &str) -> Vec<SearchItem> {
    merge(launch_candidates(apps, keywords, &history_by_id(history), query), true)
}

fn url_target(query: &str) -> Option<String> {
    if query.is_empty() || query.chars().any(char::is_whitespace) { return None; }
    let lowercase = query.to_ascii_lowercase();
    let explicit = lowercase.starts_with("https://") || lowercase.starts_with("http://");
    let authority = if explicit { query.split_once("://")?.1 } else { query };
    let host = authority.split(['/', '?', '#']).next()?.split(':').next()?;
    if host.is_empty() { return None; }
    if explicit { return Some(query.to_owned()); }
    let labels: Vec<_> = host.split('.').collect();
    if labels.len() < 2 || !labels.last()?.chars().all(|c| c.is_ascii_alphabetic()) || labels.last()?.len() < 2 { return None; }
    if !labels.iter().all(|label| !label.is_empty() && !label.starts_with('-') && !label.ends_with('-') && label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')) { return None; }
    Some(format!("https://{query}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    // A loose Chinese hit from one source must not displace a contiguous name from another.
    #[test]
    fn missing_han_characters_supplement_contiguous_file_matches() {
        let root = std::env::temp_dir().join(format!("lightpath-han-{}", std::process::id()));
        let files = root.join("files");
        std::fs::create_dir_all(&files).unwrap();
        let loose = files.join("抽屉化对比.md");
        std::fs::write(&loose, b"").unwrap();
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let status = engine.configure_folder_index(FolderIndexConfig { enabled: true,
            roots: vec![crate::FolderIndexRoot { path: files.to_str().unwrap().into(), volume_id: "test".into() }],
            excluded_directory_names: vec![] }).unwrap();
        engine.rebuild_folder_index(status.generation, 1).unwrap();
        let session = engine.open_session();
        engine.search(session, 1, "抽屉对比".into(), SearchContext::Launcher);
        engine.search_index(session, 1);
        let candidate = |name: &str| Candidate { path: format!("/work/{name}"), name: name.into(), ..Default::default() };
        engine.ingest_candidates(session, 1, vec![candidate("项目抽屉对比.md"), candidate("对比抽屉.md")]);
        let rows = engine.get_search_results(session, 1, 0, 10).items;
        assert_eq!(rows.iter().map(|item| item.target.as_str()).collect::<Vec<_>>(),
            ["/work/项目抽屉对比.md", loose.to_str().unwrap()]);
        assert_eq!(rows[1].highlight_positions, [0, 1, 3, 4]);
        engine.record_execution(rows[1].history_key.clone(), "抽屉对比".into(), None).unwrap();
        engine.search(session, 2, "抽屉对比".into(), SearchContext::Launcher);
        engine.search_index(session, 2);
        engine.ingest_candidates(session, 2, vec![candidate("项目抽屉对比.md")]);
        assert_eq!(engine.get_search_results(session, 2, 0, 1).items[0].target, "/work/项目抽屉对比.md");
        std::fs::remove_dir_all(root).unwrap();
    }

    // A second source must not reintroduce unrelated subsequences or discard a learned abbreviation.
    #[test]
    fn only_opened_files_allow_gapped_abbreviations() {
        let root = std::env::temp_dir().join(format!("lightpath-abbreviation-{}", std::process::id()));
        let files = root.join("files");
        std::fs::create_dir_all(&files).unwrap();
        let opened = files.join("Visual Studio.pdf");
        std::fs::write(&opened, b"opened").unwrap();
        std::fs::write(files.join("Video Summary.pdf"), b"other").unwrap();
        let engine = SearchEngine::new(root.join("state").to_string_lossy().into_owned()).unwrap();
        let status = engine.configure_folder_index(FolderIndexConfig { enabled: true,
            roots: vec![crate::FolderIndexRoot { path: files.to_string_lossy().into_owned(), volume_id: "test".into() }],
            excluded_directory_names: vec![] }).unwrap();
        engine.rebuild_folder_index(status.generation, 0).unwrap();
        let path = opened.to_string_lossy().into_owned();
        engine.record_path_visit(path.clone(), false, "finder".into()).unwrap();
        let session = engine.open_session();
        engine.search(session, 1, "vs".into(), SearchContext::Launcher);
        let results = || engine.get_search_results(session, 1, 0, 20).items.into_iter().map(|i| i.target).collect::<Vec<_>>();
        assert_eq!(results(), [path.clone()]);
        engine.search_index(session, 1);
        assert_eq!(results(), [path]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn facets_count_unpaged_matches_and_combine_categories_before_date() {
        let root = std::env::temp_dir().join(format!("lightpath-facets-{}", std::process::id()));
        let engine = SearchEngine::new(root.to_string_lossy().into_owned()).unwrap();
        let filters = ["pdf", "png", "md"].map(|ext| crate::SearchFilter { keyword: ext.into(), title: ext.into(),
            extensions: vec![ext.into()], search_for_files: true, search_for_folders: false, search_in_folders: vec![],
            extra_query: String::new(), modified_within_days: None });
        engine.set_config(SearchConfig { keywords: vec![], filters: filters.into(), priority_rules: vec![], home_path: "/Users/test".into() }).unwrap();
        let session = engine.open_session();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
        engine.search_files(session, 1, "report".into(), FileSearchOptions { filter_keywords: vec!["pdf".into(), "png".into()],
            modified_within_days: Some(7), sort: FileSearchSort::Size, ascending: false, ..Default::default() });
        let file = |name: &str, time, size| Candidate { name: name.into(), path: format!("/work/{name}"),
            modified_at: Some(time), size_bytes: Some(size), ..Default::default() };
        engine.ingest_candidates(session, 1, vec![file("report.pdf", now, 10), file("report.png", now, 20),
            file("report-old.pdf", 1, 30), file("report.md", now, 40)]);
        let page = engine.get_file_search_results(session, 1, 0, 1);
        assert_eq!(page.rows[0].item.target, "/work/report.png");
        assert_eq!(page.total, 2);
        assert_eq!(page.filter_counts["md"], 1);
        assert_eq!(page.date_counts[&0], 3);
    }

    // A later index batch must bring the preferred type onto the first page.
    #[test]
    fn dialog_ranks_by_purpose_before_paging() {
        let root = std::env::temp_dir().join(format!("lightpath-dialog-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let engine = SearchEngine::new(root.to_string_lossy().into_owned()).unwrap();
        let session = engine.open_session();
        let candidate = |name: &str, is_folder| Candidate {
            path: format!("/Users/test/{name}"), name: name.into(), is_folder, ..Default::default()
        };
        for (id, context, folders_first) in [(1, SearchContext::Dialog, false), (2, SearchContext::FolderDialog, true)] {
            engine.search(session, id, "report".into(), context);
            engine.ingest_candidates(session, id, vec![candidate("report", !folders_first)]);
            engine.ingest_candidates(session, id, vec![candidate("annual-report", folders_first)]);
            let first = engine.get_search_results(session, id, 0, 1);
            assert_eq!(first.items[0].target, "/Users/test/annual-report");
            assert_eq!(engine.get_search_results(session, id, 1, 1).items[0].target, "/Users/test/report");
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    // A later source can reorder existing files and supply metadata without changing their paths.
    #[test]
    fn file_cursor_preserves_rank_and_replaces_enriched_rows() {
        let root = std::env::temp_dir().join(format!("lightpath-cursor-{}-{}", std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&root).unwrap();
        let engine = SearchEngine::new(root.to_string_lossy().into_owned()).unwrap();
        let session = engine.open_session();
        let cursor = FileSearchCursor::new();
        let file = |name: &str, modified_at, size_bytes| Candidate {
            path: format!("/Users/test/{name}"), name: name.into(), modified_at: Some(modified_at), size_bytes, ..Default::default()
        };
        engine.search_files(session, 1, "report".into(), FileSearchOptions {
            sort: FileSearchSort::Modified, ascending: false, ..Default::default()
        });
        engine.ingest_candidates(session, 1, vec![file("report-a.pdf", 30, None), file("report-b.pdf", 10, None)]);
        let first = cursor.read(&engine, session, 1).unwrap();
        assert_eq!(first.order, [0, 1]);
        engine.ingest_candidates(session, 1, vec![file("report-b.pdf", 40, Some(512))]);
        let delta = cursor.read(&engine, session, 1).unwrap();
        assert_eq!(delta.order, [2, 0]);
        let rows: Vec<_> = first.rows.into_iter().chain(delta.rows).collect();
        let ranked: Vec<_> = delta.order.iter().map(|&i| {
            let row = &rows[i as usize];
            (row.item.title.as_str(), row.size_bytes)
        }).collect();
        assert_eq!(ranked, [("report-b.pdf", Some(512)), ("report-a.pdf", None)]);
        assert!(cursor.read(&engine, session, 1).is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    // Name-only recall after an index refactor must not silently drop purpose-based app searches.
    #[test]
    fn application_purposes_recall_installed_apps_after_name_matches() {
        let root = std::env::temp_dir().join(format!("lightpath-app-purpose-{}-{}", std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&root).unwrap();
        let engine = SearchEngine::new(root.to_str().unwrap().into()).unwrap();
        engine.replace_apps(vec![
            AppEntry { path: "/Applications/Safari.app".into(), display_name: "Safari".into(), alternate_name: "Safari".into(),
                search_terms: vec!["浏览器".into(), "网页浏览".into(), "browser".into()] },
            AppEntry { path: "/Applications/Browser Notes.app".into(), display_name: "浏览器笔记".into(), alternate_name: "Browser Notes".into(),
                search_terms: vec!["笔记".into()] },
            AppEntry { path: "/Applications/Capture.app".into(), display_name: "Capture".into(), alternate_name: "Capture".into(),
                search_terms: vec!["截图标注".into()] },
        ]);
        let session = engine.open_session();
        engine.search(session, 1, "浏览器".into(), SearchContext::Launcher);
        let results = engine.get_search_results(session, 1, 0, 50);
        assert_eq!(results.items.iter().map(|item| item.target.as_str()).collect::<Vec<_>>(),
            ["/Applications/Browser Notes.app", "/Applications/Safari.app"]);
        assert!(results.items[1].highlight_positions.is_empty());
        engine.search(session, 2, "截图标注".into(), SearchContext::Launcher);
        let results = engine.get_search_results(session, 2, 0, 50);
        assert_eq!(results.items.iter().map(|item| item.target.as_str()).collect::<Vec<_>>(), ["/Applications/Capture.app"]);
        std::fs::remove_dir_all(root).unwrap();
    }

    // Recalling Finder/dialog history must not resurrect deleted paths after a new search.
    #[test]
    fn path_history_search_skips_deleted_files_and_folders() {
        let directory = std::env::temp_dir().join(format!("lightpath-history-{}-{}", std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        let file = directory.join("license.jpeg");
        let folder = directory.join("license-folder");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(&file, b"license").unwrap();
        let engine = SearchEngine::new(directory.to_str().unwrap().to_owned()).unwrap();
        for (path, is_folder) in [(&file, false), (&folder, true)] {
            engine.record_path_visit(path.to_str().unwrap().to_owned(), is_folder, "com.apple.finder".into()).unwrap();
        }
        let contexts = [SearchContext::Launcher, SearchContext::FileSearch, SearchContext::Dialog, SearchContext::FileManager];
        let session = engine.open_session();
        let mut query_id = 0;
        for expected in [2, 0, 2] {
            for context in &contexts {
                query_id += 1;
                engine.search(session, query_id, "license".into(), context.clone());
                let results = engine.get_search_results(session, query_id, 0, 50);
                assert_eq!(results.total, expected);
                let paths: HashSet<_> = results.items.iter().map(|item| item.target.as_str()).collect();
                let expected_paths: HashSet<_> = if expected == 0 { HashSet::new() }
                    else { [file.to_str().unwrap(), folder.to_str().unwrap()].into_iter().collect() };
                assert_eq!(paths, expected_paths);
                if matches!(context, SearchContext::FileSearch) {
                    let results = engine.get_file_search_results(session, query_id, 0, 50);
                    assert_eq!(results.total, u64::from(expected));
                    assert_eq!(results.rows.iter().map(|row| row.item.target.as_str()).collect::<HashSet<_>>(), expected_paths);
                }
            }
            if expected == 0 {
                std::fs::create_dir(&folder).unwrap();
                std::fs::write(&file, b"license").unwrap();
            } else {
                std::fs::remove_file(&file).unwrap();
                std::fs::remove_dir(&folder).unwrap();
            }
        }
        std::fs::remove_dir_all(directory).unwrap();
    }

    // Corrupt learning data must not prevent callers from opening a search session.
    #[test]
    fn corrupt_history_is_preserved_and_search_can_restart() {
        let directory = std::env::temp_dir().join(format!("lightpath-corrupt-{}-{}", std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir(&directory).unwrap();
        for name in ["SearchHistory.json", "PathHistory.json"] {
            std::fs::write(directory.join(name), b"{broken").unwrap();
        }
        let engine = SearchEngine::new(directory.to_string_lossy().into_owned()).unwrap();
        let session = engine.open_session();
        engine.release_session(session);
        for name in ["SearchHistory.json", "PathHistory.json"] {
            assert_eq!(std::fs::read(directory.join(name)).unwrap(), b"[]");
            let backups: Vec<_> = std::fs::read_dir(&directory).unwrap().map(|entry| entry.unwrap().path())
                .filter(|path| path.file_name().unwrap().to_string_lossy().starts_with(&format!("{name}.corrupt-"))).collect();
            assert_eq!(backups.len(), 1);
            assert_eq!(std::fs::read(&backups[0]).unwrap(), b"{broken");
        }
        SearchEngine::new(directory.to_string_lossy().into_owned()).unwrap();
        std::fs::remove_dir_all(directory).unwrap();
    }

    // Prefix learning must not override better names; choosing that exact query still does.
    #[test]
    fn name_quality_precedes_general_history_but_exact_query_learning_wins() {
        let apps = vec![
            AppEntry { path: "/Applications/Report.app".into(), display_name: "Report".into(), alternate_name: "Report".into(), search_terms: Vec::new() },
            AppEntry { path: "/Applications/My Report Archive.app".into(), display_name: "My Report Archive".into(), alternate_name: "My Report Archive".into(), search_terms: Vec::new() },
        ];
        let mut history = vec![Execution { timestamp: 1, key: HistoryKey { kind: SearchItemKind::Application, id: apps[1].path.clone() }, used_query: "report archive".into(), parameters: None }];
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[0].path);
        history[0].used_query = "report".into();
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[1].path);
    }

    // Mixing a recency bonus into the filename score can reverse this order on a later source update.
    #[test]
    fn ordinary_file_search_keeps_name_quality_ahead_of_general_usage() {
        let root = std::env::temp_dir().join(format!("lightpath-file-rank-{}", std::process::id()));
        let engine = SearchEngine::new(root.to_string_lossy().into_owned()).unwrap();
        let session = engine.open_session();
        engine.search_files(session, 1, "report".into(), FileSearchOptions::default());
        let file = |name: &str| Candidate { path: format!("/work/{name}"), name: name.into(), ..Default::default() };
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
        engine.ingest_candidates(session, 1, vec![file("Report.pdf"),
            Candidate { last_used_at: Some(now), use_count: 5, ..file("My Report Archive.pdf") }]);
        assert_eq!(engine.get_file_search_results(session, 1, 0, 1).rows[0].item.target, "/work/Report.pdf");
    }

    // Repeating a spelling refreshes its place without evicting a different query.
    #[test]
    fn a_selection_remembers_the_eight_latest_distinct_queries_for_that_item() {
        let apps = ["Report", "My Report Archive"].map(|name| AppEntry {
            path: format!("/Applications/{name}.app"), display_name: name.into(), alternate_name: name.into(), search_terms: vec![],
        });
        let history = ["my", "rep", "my", "repo", "report a", "report ar", "archive", "arc", "report", "re"]
            .into_iter().enumerate().map(|(i, query)| Execution {
                timestamp: 10 - i as u64, key: HistoryKey { kind: SearchItemKind::Application, id: apps[1].path.clone() },
                used_query: query.into(), parameters: None,
            }).collect::<Vec<_>>();
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[1].path);
        assert_eq!(collect_results(&apps, &[], &history, "re")[0].target, apps[0].path);
    }

    #[test]
    fn frequent_choice_for_the_same_query_beats_a_more_recent_one_off() {
        let apps = ["Report", "Report Archive"].map(|name| AppEntry {
            path: format!("/Applications/{name}.app"), display_name: name.into(), alternate_name: name.into(), search_terms: vec![],
        });
        let history = [1, 1, 0].into_iter().enumerate().map(|(i, index)| Execution {
            timestamp: i as u64, key: HistoryKey { kind: SearchItemKind::Application, id: apps[index].path.clone() },
            used_query: "report".into(), parameters: None,
        }).collect::<Vec<_>>();
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[1].path);
    }

    // A better-named file must not bury an application, and low-priority files follow normal ones.
    #[test]
    fn applications_precede_files_and_low_priority_files_follow() {
        let apps = vec![AppEntry { path: "/Applications/Google Chrome.app".into(), display_name: "Google Chrome".into(), alternate_name: "Google Chrome".into(), search_terms: Vec::new() }];
        let files = crate::files::FileConfig::new(&SearchConfig { keywords: Vec::new(), filters: Vec::new(), priority_rules: Vec::new(), home_path: "/Users/test".into() }).unwrap();
        let parsed = files.prepare("chrome");
        let mut candidates = launch_candidates(&apps, &[], &HistoryById::new(), "chrome");
        for path in ["/Users/test/Library/Chrome", "/Library/Google/Chrome"] {
            let candidate = Candidate { path: path.into(), name: "Chrome".into(), is_folder: true, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() };
            let (order, matched) = files.matched(&candidate, &IndexedNameMatcher::new(&parsed), 0, false, false, None).unwrap();
            let mut ranked = RankedItem::new(file_item(&candidate, matched.positions), matched.score, &HistoryById::new(), "chrome");
            ranked.order = order;
            candidates.push(ranked);
        }
        assert_eq!(merge(candidates, true).iter().map(|item| item.target.as_str()).collect::<Vec<_>>(),
            vec!["/Applications/Google Chrome.app", "/Library/Google/Chrome", "/Users/test/Library/Chrome"]);
    }

    // Sorting every application ahead of paths would bury the first ten files under purpose-only hits.
    #[test]
    fn launcher_inserts_weak_apps_after_the_first_ten_paths() {
        let root = std::env::temp_dir().join(format!("lightpath-weak-apps-{}", std::process::id()));
        let engine = SearchEngine::new(root.to_str().unwrap().into()).unwrap();
        engine.replace_apps(["Safari", "Browser Notes"].map(|name| AppEntry {
            path: format!("/Applications/{name}.app"), display_name: name.into(), alternate_name: name.into(),
            search_terms: vec!["browser".into()],
        }).into());
        let session = engine.open_session();
        engine.search(session, 1, "browser".into(), SearchContext::Launcher);
        engine.ingest_candidates(session, 1, (0..11).map(|i| Candidate {
            path: format!("/work/{i}/browser.txt"), name: "browser.txt".into(), modified_at: Some(i),
            last_used_at: (i == 0).then_some(100), ..Default::default()
        }).collect());
        let paths: Vec<_> = engine.get_search_results(session, 1, 0, 50).items.into_iter()
            .filter(|item| item.kind != SearchItemKind::MoreResults).map(|item| item.target).collect();
        let mut expected = vec!["/Applications/Browser Notes.app".to_owned()];
        expected.extend((1..=10).rev().map(|i| format!("/work/{i}/browser.txt")));
        expected.extend(["/Applications/Safari.app".into(), "/work/0/browser.txt".into()]);
        assert_eq!(paths, expected);
    }

    // Name-only prefilters must not lose concepts carried by parent directories in either source.
    #[test]
    fn concepts_match_across_name_and_directory_in_both_sources() {
        use crate::{FileSearchCriteria, FileSearchConcept, FileSearchConceptScope, FileSearchItemType, FolderIndexRoot};
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("lightpath-concepts-{nonce}"));
        let mut candidates = Vec::new();
        for (relative, time) in [("plans/门店.md", 1500), ("门店/plans/工作台.md", 1500),
            ("other/门店.md", 1500), ("plans/其他.md", 1500), ("plans/门店-old.md", 999)] {
            let path = root.join(relative);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            let file = std::fs::File::create(&path).unwrap();
            file.set_times(std::fs::FileTimes::new().set_modified(UNIX_EPOCH + std::time::Duration::from_secs(time))).unwrap();
            candidates.push(Candidate { path: path.to_str().unwrap().into(), name: path.file_name().unwrap().to_str().unwrap().into(),
                is_folder: false, content_types: Vec::new(), modified_at: Some(time as i64), last_used_at: None, use_count: 0 , ..Default::default() });
        }
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let status = engine.configure_folder_index(FolderIndexConfig { enabled: true,
            roots: vec![FolderIndexRoot { path: root.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: Vec::new() }).unwrap();
        engine.rebuild_folder_index(status.generation, 0).unwrap();
        let criteria = FileSearchCriteria { concepts: vec![
            FileSearchConcept { terms: vec!["门店".into(), "店铺".into()], scope: FileSearchConceptScope::NameOrDirectory, required: true },
            FileSearchConcept { terms: vec!["plan".into()], scope: FileSearchConceptScope::NameOrDirectory, required: true }],
            exact_filename: None, filename_groups: Vec::new(), directories: vec![root.to_str().unwrap().into()], path_fragments: Vec::new(),
            extensions: vec!["md".into()], item_type: FileSearchItemType::File, modified_after: Some(1000), modified_before: Some(2000), preferred_after: None, preferred_before: None, query_text: None, preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() };
        let expected: HashSet<_> = ["plans/门店.md", "门店/plans/工作台.md"].map(|p| root.join(p).to_str().unwrap().to_owned()).into_iter().collect();
        let session = engine.open_session();
        for query in [1, 2] {
            engine.search_files_with_criteria(session, query, criteria.clone()).unwrap();
            if query == 1 { engine.ingest_candidates(session, query, candidates.clone()); }
            else { engine.search_index(session, query); }
            let paths: HashSet<_> = engine.get_file_search_results(session, query, 0, 100).rows.into_iter().map(|r| r.item.target).collect();
            assert_eq!(paths, expected);
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    // Optional concepts are recollections: any one recalls a file, a fuller match outranks a closer remembered time,
    // and a file matching none is not recalled.
    #[test]
    fn structured_file_search_ranks_fuller_optional_matches_first() {
        use crate::{FileSearchConcept, FileSearchConceptScope, FileSearchCriteria, FileSearchItemType};
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("lightpath-ranking-{nonce}"));
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let (week_start, week_end) = (1_792_944_000, 1_793_548_800);
        let file = |path: &str, modified: i64| Candidate { path: path.into(), name: path.rsplit('/').next().unwrap().into(), is_folder: false,
            content_types: Vec::new(), modified_at: Some(modified), last_used_at: None, use_count: 0 , ..Default::default() };
        let criteria = FileSearchCriteria { concepts: vec![
            FileSearchConcept { terms: vec!["门店".into(), "店铺".into()], scope: FileSearchConceptScope::NameOrDirectory, required: false },
            FileSearchConcept { terms: vec!["plan".into()], scope: FileSearchConceptScope::NameOrDirectory, required: false }],
            exact_filename: None, filename_groups: Vec::new(), directories: Vec::new(), path_fragments: Vec::new(), extensions: Vec::new(),
            item_type: FileSearchItemType::Any, modified_after: None, modified_before: None,
            preferred_after: Some(week_start), preferred_before: Some(week_end), query_text: Some("上周关于门店的 plan".into()), preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() };
        let session = engine.open_session();
        engine.search_files_with_criteria(session, 1, criteria).unwrap();
        engine.ingest_candidates(session, 1, vec![
            file("/work/notes/plan.md", week_start + 86400),
            file("/work/src/main.rs", week_start + 86400),
            file("/work/门店/src/main.rs", week_start + 86400),
            file("/work/docs/plans/门店工作台.md", week_end + 3 * 86400)]);
        let paths: Vec<_> = engine.get_file_search_results(session, 1, 0, 10).rows.into_iter().map(|row| row.item.target).collect();
        assert_eq!(paths, ["/work/docs/plans/门店工作台.md", "/work/notes/plan.md"]);
        std::fs::remove_dir_all(root).ok();
    }

    // In a structured search recent use can outweigh a slightly more specific semantic match.
    #[test]
    fn structured_file_search_keeps_recent_use_in_the_ranking() {
        use crate::{FileSearchConcept, FileSearchConceptScope, FileSearchCriteria, FileSearchItemType};
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("lightpath-recent-{nonce}"));
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
        let file = |path: &str, used: Option<i64>| Candidate { path: path.into(), name: path.rsplit('/').next().unwrap().into(), is_folder: false,
            content_types: Vec::new(), modified_at: None, last_used_at: used, use_count: 0 , ..Default::default() };
        let criteria = FileSearchCriteria { concepts: vec![FileSearchConcept { terms: vec!["门店工作台".into(), "门店".into()],
                scope: FileSearchConceptScope::NameOrDirectory, required: false }],
            exact_filename: None, filename_groups: Vec::new(), directories: Vec::new(), path_fragments: Vec::new(), extensions: Vec::new(),
            item_type: FileSearchItemType::Any, modified_after: None, modified_before: None, preferred_after: None, preferred_before: None,
            query_text: None, preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() };
        let session = engine.open_session();
        engine.search_files_with_criteria(session, 1, criteria).unwrap();
        engine.ingest_candidates(session, 1, vec![file("/work/a/门店工作台说明.md", None), file("/work/b/门店资料.md", Some(now - 86400))]);
        let paths: Vec<_> = engine.get_file_search_results(session, 1, 0, 10).rows.into_iter().map(|row| row.item.target).collect();
        assert_eq!(paths, ["/work/b/门店资料.md", "/work/a/门店工作台说明.md"]);
        std::fs::remove_dir_all(root).ok();
    }

    // An OR-branch recall optimization must not bypass hard conditions or duplicate merged paths.
    #[test]
    fn structured_file_search_keeps_the_same_hard_conditions_across_sources() {
        use crate::{FileSearchCriteria, FileSearchItemType, FolderIndexRoot};
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("lightpath-structured-{nonce}"));
        let reports = root.join("reports");
        std::fs::create_dir_all(&reports).unwrap();
        let mut injected = Vec::new();
        for (name, time) in [("budget-final.pdf", 1000), ("forecast.pdf", 1500), ("budget-draft.pdf", 1500),
            ("forecast.txt", 1500), ("forecast-old.pdf", 999), ("forecast-later.pdf", 2000), ("copy-forecast.pdf", 2000)] {
            let path = reports.join(name);
            let file = std::fs::File::create(&path).unwrap();
            file.set_times(std::fs::FileTimes::new().set_modified(UNIX_EPOCH + std::time::Duration::from_secs(time))).unwrap();
            injected.push(Candidate { path: path.to_str().unwrap().into(), name: name.into(), is_folder: false,
                content_types: Vec::new(), modified_at: Some(time as i64), last_used_at: None, use_count: 0 , ..Default::default() });
        }
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        let status = engine.configure_folder_index(FolderIndexConfig { enabled: true,
            roots: vec![FolderIndexRoot { path: reports.to_str().unwrap().into(), volume_id: "test".into() }], excluded_directory_names: Vec::new() }).unwrap();
        engine.rebuild_folder_index(status.generation, 0).unwrap();
        let criteria = FileSearchCriteria { concepts: Vec::new(), exact_filename: None, filename_groups: vec![vec!["budget".into(), "final".into()], vec!["forecast".into()]],
            directories: vec![reports.to_str().unwrap().into()], path_fragments: vec!["reports".into()], extensions: vec!["pdf".into()],
            item_type: FileSearchItemType::File, modified_after: Some(1000), modified_before: Some(2000), preferred_after: None, preferred_before: None, query_text: None, preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() };
        let session = engine.open_session();
        let paths = |id| engine.get_file_search_results(session, id, 0, 100).rows.into_iter().map(|row| row.item.target).collect::<HashSet<_>>();
        let expected = ["budget-final.pdf", "forecast.pdf"].map(|name| reports.join(name).to_str().unwrap().to_owned()).into_iter().collect::<HashSet<_>>();
        engine.search_files_with_criteria(session, 1, criteria.clone()).unwrap();
        engine.ingest_candidates(session, 1, injected.clone());
        assert_eq!(paths(1), expected);
        engine.search_files_with_criteria(session, 2, criteria.clone()).unwrap();
        engine.search_index(session, 2);
        assert_eq!(paths(2), expected);
        engine.ingest_candidates(session, 2, injected.clone());
        assert_eq!(paths(2), expected);
        let mut invalid = criteria.clone();
        invalid.modified_before = Some(1000);
        assert!(matches!(engine.search_files_with_criteria(session, 3, invalid), Err(SearchError::Configuration { .. })));
        let mut browse = criteria;
        browse.filename_groups.clear(); browse.extensions.clear(); browse.modified_after = None; browse.modified_before = None;
        engine.search_files_with_criteria(session, 4, browse.clone()).unwrap();
        engine.search_index(session, 4);
        assert_eq!(engine.get_file_search_results(session, 4, 0, 100).total, 7);
        browse.directories.clear();
        assert!(matches!(engine.search_files_with_criteria(session, 5, browse), Err(SearchError::Configuration { .. })));
        let exact = FileSearchCriteria { concepts: Vec::new(), exact_filename: Some("FORECAST.PDF".into()), filename_groups: Vec::new(), directories: Vec::new(),
            path_fragments: Vec::new(), extensions: Vec::new(), item_type: FileSearchItemType::Any, modified_after: None, modified_before: None, preferred_after: None, preferred_before: None, query_text: None, preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() };
        engine.search_files_with_criteria(session, 6, exact.clone()).unwrap();
        engine.search_index(session, 6);
        let exact_expected = HashSet::from([reports.join("forecast.pdf").to_str().unwrap().to_owned()]);
        assert_eq!(paths(6), exact_expected);
        engine.search_files_with_criteria(session, 7, exact).unwrap();
        engine.ingest_candidates(session, 7, injected);
        assert_eq!(paths(7), exact_expected);
        std::fs::remove_dir_all(root).unwrap();
    }

    // D3: all four metadata requirements filter results, including absent attributes.
    #[test]
    fn structured_metadata_filters_missing_and_boundary_values() {
        use crate::FileSearchCriteria;
        let directory = std::env::temp_dir().join(format!("lightpath-metadata-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&directory).unwrap();
        let engine = SearchEngine::new(directory.to_str().unwrap().into()).unwrap();
        let session = engine.open_session();
        engine.search_files_with_criteria(session, 1, FileSearchCriteria {
            filename_groups: vec![vec!["report".into()]], added_after: Some(100), added_before: Some(200),
            created_after: Some(100), created_before: Some(200), size_min: Some(10), size_max: Some(20),
            source_terms: vec!["example.com".into()], ..Default::default()
        }).unwrap();
        let good = Candidate { path: "/tmp/report-good.pdf".into(), name: "report-good.pdf".into(),
            added_at: Some(100), created_at: Some(199), size_bytes: Some(20), where_froms: vec!["https://example.com/file".into()], ..Default::default() };
        let mut candidates = vec![good.clone()];
        for index in 0..8 {
            let mut candidate = good.clone(); candidate.path = format!("/tmp/report-{index}.pdf");
            match index { 0 => candidate.added_at = None, 1 => candidate.created_at = None,
                2 => candidate.size_bytes = None, 3 => candidate.where_froms.clear(),
                4 => candidate.added_at = Some(200), 5 => candidate.created_at = Some(99),
                6 => candidate.size_bytes = Some(21), _ => candidate.is_folder = true }
            candidates.push(candidate);
        }
        engine.ingest_candidates(session, 1, candidates);
        let results = engine.get_file_search_results(session, 1, 0, 100);
        assert_eq!(results.rows.iter().map(|row| row.item.target.as_str()).collect::<Vec<_>>(), vec!["/tmp/report-good.pdf"]);
        let row = &results.rows[0];
        assert_eq!((row.added_at, row.created_at, row.size_bytes, row.source_matched), (Some(100), Some(199), Some(20), true));
        std::fs::remove_dir_all(directory).unwrap();
    }

    // D4: a specific parent location includes low-priority descendants without bypassing exclusions.
    #[test]
    fn location_clues_restore_low_priority_descendants() {
        use crate::{FileSearchCriteria, FileSearchConcept, FileSearchConceptScope, PriorityRule, PriorityLevel};
        let directory = std::env::temp_dir().join(format!("lightpath-location-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&directory).unwrap();
        let engine = SearchEngine::new(directory.to_str().unwrap().into()).unwrap();
        engine.set_config(SearchConfig { keywords: vec![], filters: vec![], home_path: "/Users/test".into(), priority_rules: vec![
            PriorityRule { folder: Some("/Users/test/Downloads/archive".into()), filename_regex: None, level: PriorityLevel::Low },
            PriorityRule { folder: Some("/Users/test/Downloads/blocked".into()), filename_regex: None, level: PriorityLevel::Ignore },
            PriorityRule { folder: Some("/Users/test/Downloads/excluded".into()), filename_regex: None, level: PriorityLevel::NoIndex }] }).unwrap();
        let session = engine.open_session();
        let candidates = ["archive", "blocked", "excluded"].map(|folder| Candidate {
            path: format!("/Users/test/Downloads/{folder}/report.pdf"), name: "report.pdf".into(), ..Default::default()
        }).to_vec();
        let criteria = FileSearchCriteria { concepts: vec![FileSearchConcept { terms: vec!["report".into()], scope: FileSearchConceptScope::Name, required: true }], ..Default::default() };
        engine.search_files_with_criteria(session, 1, criteria.clone()).unwrap();
        engine.ingest_candidates(session, 1, candidates.clone());
        assert!(engine.get_file_search_results(session, 1, 0, 10).rows.is_empty());
        engine.search_files_with_criteria(session, 2, FileSearchCriteria { preferred_directories: vec!["/Users/test/Downloads".into()], ..criteria }).unwrap();
        engine.ingest_candidates(session, 2, candidates);
        assert_eq!(engine.get_file_search_results(session, 2, 0, 10).rows.iter().map(|row| row.item.target.as_str()).collect::<Vec<_>>(), vec!["/Users/test/Downloads/archive/report.pdf"]);
        std::fs::remove_dir_all(directory).unwrap();
    }

    // Broadening a normal root must not silently include noise or bypass configured ignores.
    #[test]
    fn explicit_uncommon_roots_preserve_ignore_rules() {
        use crate::{FileSearchCriteria, FileSearchItemType, PriorityRule, PriorityLevel};
        let directory = std::env::temp_dir().join(format!("lightpath-uncommon-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&directory).unwrap();
        let engine = SearchEngine::new(directory.to_str().unwrap().into()).unwrap();
        engine.set_config(SearchConfig { home_path: "/Users/test".into(), keywords: Vec::new(), filters: Vec::new(),
            priority_rules: vec![PriorityRule { folder: Some("/Users/test/Library/blocked".into()), filename_regex: None, level: PriorityLevel::Ignore }] }).unwrap();
        let candidates = ["/Users/test/report.pdf", "/Users/test/Library/report.pdf", "/Users/test/Library/blocked/report.pdf"]
            .map(|path| Candidate { path: path.into(), name: "report.pdf".into(), is_folder: false, content_types: Vec::new(),
                modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() }).to_vec();
        let session = engine.open_session();
        for (id, root, expected) in [(1, "/Users/test", "/Users/test/report.pdf"), (2, "/Users/test/Library", "/Users/test/Library/report.pdf")] {
            engine.search_files_with_criteria(session, id, FileSearchCriteria { concepts: Vec::new(), exact_filename: None, filename_groups: Vec::new(), directories: vec![root.into()],
                path_fragments: Vec::new(), extensions: Vec::new(), item_type: FileSearchItemType::File, modified_after: None, modified_before: None, preferred_after: None, preferred_before: None, query_text: None, preferred_extensions: Vec::new(), preferred_directories: Vec::new() , ..Default::default() }).unwrap();
            engine.ingest_candidates(session, id, candidates.clone());
            assert_eq!(engine.get_file_search_results(session, id, 0, 10).rows.into_iter().map(|row| row.item.target).collect::<Vec<_>>(), vec![expected]);
        }
        std::fs::remove_dir_all(directory).unwrap();
    }

    // Filtering must precede limiting without deleting records needed after a rule is removed.
    #[test]
    fn path_history_filters_before_limit_without_deleting_records() {
        let directory = std::env::temp_dir().join(format!("lightpath-history-rules-{}", std::process::id()));
        let engine = SearchEngine::new(directory.to_str().unwrap().to_owned()).unwrap();
        engine.record_path_visit("/allowed".into(), true, "finder".into()).unwrap();
        engine.record_path_visit("/blocked".into(), true, "finder".into()).unwrap();
        let config = SearchConfig { keywords: Vec::new(), filters: Vec::new(), home_path: "/Users/test".into(),
            priority_rules: vec![crate::PriorityRule { folder: Some("/blocked".into()), filename_regex: None, level: crate::PriorityLevel::Ignore }] };
        engine.set_config(config).unwrap();
        for source in [None, Some("finder".into())] {
            assert_eq!(engine.get_path_history(1, source)[0].path, "/allowed");
        }
        let reloaded = SearchEngine::new(directory.to_str().unwrap().to_owned()).unwrap();
        assert_eq!(reloaded.get_path_history(10, None).len(), 2);
        std::fs::remove_dir_all(directory).unwrap();
    }

    // App-index refreshes must preserve selection learning over a stronger name score.
    #[test]
    fn exact_execution_promotes_selected_app_above_new_apps_and_keyword_bucket() {
        let apps = vec![
            AppEntry { path: "/Applications/Safari.app".into(), display_name: "Safari".into(), alternate_name: "Safari".into(), search_terms: Vec::new() },
            AppEntry { path: "/Applications/Visual Studio Code.app".into(), display_name: "Visual Studio Code".into(), alternate_name: "Visual Studio Code".into(), search_terms: Vec::new() },
        ];
        let keyword = KeywordEntry { id: "search".into(), title: "Search".into(), keyword: "s".into(), kind: SearchItemKind::WebSearch, target: "https://example.com?q={query}".into(), hotkey: None };
        let history = vec![Execution { timestamp: 1, key: HistoryKey { kind: SearchItemKind::Application, id: apps[1].path.clone() }, used_query: "s".into(), parameters: None }];
        let results = collect_results(&apps, &[keyword], &history, "s");
        assert_eq!(results.iter().map(|item| item.id.as_str()).collect::<Vec<_>>(), vec!["/Applications/Visual Studio Code.app", "search", "/Applications/Safari.app"]);
    }

    // Combining providers must retain modification time as the last file ranking tiebreaker.
    #[test]
    fn file_modification_time_breaks_equal_name_match_ties() {
        let mut candidates = Vec::new();
        for (path, modified_at) in [("/tmp/first", -100), ("/tmp/second", 100)] {
            let candidate = Candidate { path: path.into(), name: "report".into(), is_folder: false, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() };
            let match_score = crate::matcher::fuzzy_match(&candidate.name, "report").unwrap().score;
            let mut ranked = RankedItem::new(file_item(&candidate, Vec::new()), match_score, &HistoryById::new(), "report");
            ranked.modified_at = Some(modified_at);
            candidates.push(ranked);
        }
        assert_eq!(merge(candidates, true).iter().map(|item| item.id.as_str()).collect::<Vec<_>>(), vec!["/tmp/second", "/tmp/first"]);
    }

    // The "more" row counts toward the launcher's 50 rows, so exactly 50 matches are already truncated.
    #[test]
    fn more_row_takes_a_launcher_slot_before_truncation() {
        let ordered: Vec<_> = (0..50).map(|index| {
            let candidate = Candidate { path: format!("/tmp/{index}"), name: index.to_string(), is_folder: false, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 , ..Default::default() };
            file_item(&candidate, Vec::new())
        }).collect();
        let results = ResultShape::new(ordered.len(), true, 50).apply(ordered, "q");
        let kinds: Vec<_> = results.iter().map(|item| item.kind == SearchItemKind::MoreResults).collect();
        assert_eq!(results.len(), 51);
        assert!(kinds[8] && kinds[50]);
        assert_eq!(kinds.iter().filter(|more| **more).count(), 2);
        assert_eq!(results[49].id, "/tmp/48");
    }

    #[test]
    fn only_explicit_roots_reopen_default_exclusions_after_rescans() {
        let root = std::env::temp_dir().join(format!("lightpath-scope-{}", std::process::id()));
        let files = root.join("files");
        let selected = files.join(".chosen");
        let build = files.join("Build");
        let cache = files.join("Library/Caches");
        let picked = cache.join("picked");
        let other = files.join("project/Library/Caches");
        let store = files.join("project/store");
        for dir in [&selected, &build, &files.join(".other"), &selected.join("build"), &cache, &picked,
            &other, &store, &files.join("go/pkg/mod"), &files.join("project/target"), &files.join("DIST"),
            &files.join("Library/pnpm/store"), &files.join("venv/lib/python3.14/site-packages")] {
            std::fs::create_dir_all(dir).unwrap();
            std::fs::write(dir.join("report.md"), b"report").unwrap();
        }
        let engine = SearchEngine::new(root.join("state").to_str().unwrap().into()).unwrap();
        engine.set_config(SearchConfig { home_path: files.to_str().unwrap().into(),
            keywords: vec![], filters: vec![], priority_rules: vec![] }).unwrap();
        let config = FolderIndexConfig { enabled: true, excluded_directory_names: vec![],
            roots: [&files, &selected, &build, &picked].map(|path| crate::FolderIndexRoot {
                path: path.to_str().unwrap().into(), volume_id: "test".into()
            }).to_vec() };
        let generation = engine.configure_folder_index(config).unwrap().generation;
        engine.rebuild_folder_index(generation, 10).unwrap();
        let check = || {
            let session = engine.open_session();
            engine.search(session, 1, "report".into(), SearchContext::Launcher);
            engine.search_index(session, 1);
            let paths: HashSet<_> = engine.get_search_results(session, 1, 0, 10).items.into_iter()
                .map(|item| std::path::PathBuf::from(item.target)).collect();
            assert_eq!(paths, HashSet::from([selected.join("report.md"), build.join("report.md"),
                picked.join("report.md"), other.join("report.md"), store.join("report.md")]));
        };
        check();
        for path in [files.join(".other/report.md"), selected.join("build/report.md"), cache.join("report.md"), files] {
            engine.apply_fs_events(generation, vec![FolderIndexEvent {
                path: path.to_str().unwrap().into(), event_id: 11, flags: 0
            }]).unwrap();
            check();
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    // Parent and child events can arrive together. Neither stale descendants nor
    // duplicate additions may survive publication or a restart from the new checkpoint.
    #[test]
    fn directory_rename_replaces_the_subtree_once_and_keeps_siblings() {
        let root = std::env::temp_dir().join(format!("lightpath-rename-{}", std::process::id()));
        let files = root.join("files");
        let old = files.join("old");
        let new = files.join("new");
        std::fs::create_dir_all(&old).unwrap();
        std::fs::write(old.join("report.md"), b"old").unwrap();
        std::fs::write(files.join("old-report.md"), b"sibling").unwrap();
        std::fs::write(files.join("new-report.md"), b"sibling").unwrap();
        std::fs::write(files.join("other.md"), b"other").unwrap();
        let history = root.join("state").to_str().unwrap().to_owned();
        let config = FolderIndexConfig { enabled: true,
            roots: vec![crate::FolderIndexRoot { path: files.to_str().unwrap().into(), volume_id: "test".into() }],
            excluded_directory_names: vec![] };
        let engine = SearchEngine::new(history.clone()).unwrap();
        let generation = engine.configure_folder_index(config.clone()).unwrap().generation;
        engine.rebuild_folder_index(generation, 10).unwrap();
        std::fs::rename(&old, &new).unwrap();
        let mut events = vec![FolderIndexEvent { path: String::new(), event_id: 11, flags: 16 }];
        for path in [old, new.clone(), new.join("report.md")] {
            events.push(FolderIndexEvent { path: path.to_str().unwrap().into(), event_id: 12, flags: 0 });
        }
        let updated = engine.apply_fs_events(generation, events).unwrap();
        assert_eq!(updated.entry_count, 6);
        let check = |engine: &SearchEngine| {
            let session = engine.open_session();
            engine.search(session, 1, "report".into(), SearchContext::Launcher);
            engine.search_index(session, 1);
            let items = engine.get_search_results(session, 1, 0, 10).items;
            let paths: HashSet<_> = items.into_iter().map(|item| std::path::PathBuf::from(item.target)).collect();
            assert_eq!(paths, HashSet::from([new.join("report.md"), files.join("old-report.md"), files.join("new-report.md")]));
        };
        check(&engine);
        engine.flush_folder_index(generation, true).unwrap();
        let restarted = SearchEngine::new(history).unwrap();
        assert_eq!(restarted.configure_folder_index(config).unwrap().event_id, 12);
        check(&restarted);
        std::fs::remove_dir_all(root).unwrap();
    }

    // A damaged but valid-looking name must not let the checkpoint advance past the lost event.
    #[test]
    fn damaged_delta_replays_from_the_verified_snapshot() {
        let root = std::env::temp_dir().join(format!("lightpath-replay-{}", std::process::id()));
        let files = root.join("files");
        std::fs::create_dir_all(&files).unwrap();
        let history = root.join("state");
        let config = FolderIndexConfig { enabled: true,
            roots: vec![crate::FolderIndexRoot { path: files.to_str().unwrap().into(), volume_id: "test".into() }],
            excluded_directory_names: vec![] };
        let open = || SearchEngine::new(history.to_str().unwrap().into()).unwrap();
        let engine = open();
        let generation = engine.configure_folder_index(config.clone()).unwrap().generation;
        engine.rebuild_folder_index(generation, 10).unwrap();
        let file = files.join("report.md");
        std::fs::write(&file, b"new").unwrap();
        engine.apply_fs_events(generation, vec![
            FolderIndexEvent { path: file.to_str().unwrap().into(), event_id: 11, flags: 0 },
            FolderIndexEvent { path: String::new(), event_id: 12, flags: 16 },
        ]).unwrap();
        engine.flush_folder_index(generation, true).unwrap();
        drop(engine);
        let path = history.join("index/snapshot.delta");
        let mut bytes = std::fs::read(&path).unwrap();
        let name = b"report.md";
        let offset = bytes.windows(name.len()).position(|w| w == name).unwrap();
        bytes[offset] = b's';
        std::fs::write(path, bytes).unwrap();
        let restored = open().configure_folder_index(config).unwrap();
        std::fs::remove_dir_all(root).unwrap();
        assert_eq!(restored.event_id, 10);
    }

    // A future checkpoint-only write must not skip unpersisted file changes on restart.
    #[test]
    fn unpersisted_index_events_keep_the_disk_replay_checkpoint() {
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("lightpath-checkpoint-{nonce}"));
        let files = root.join("files");
        std::fs::create_dir_all(&files).unwrap();
        let history = root.join("state").to_str().unwrap().to_owned();
        let config = FolderIndexConfig { enabled: true,
            roots: vec![crate::FolderIndexRoot { path: files.to_str().unwrap().into(), volume_id: "test".into() }],
            excluded_directory_names: Vec::new() };
        let engine = SearchEngine::new(history.clone()).unwrap();
        let status = engine.configure_folder_index(config.clone()).unwrap();
        engine.rebuild_folder_index(status.generation, 100).unwrap();
        let path = files.join("report.txt");
        std::fs::write(&path, b"report").unwrap();
        let updated = engine.apply_fs_events(status.generation, vec![
            FolderIndexEvent { path: path.to_str().unwrap().into(), event_id: 101, flags: 0 },
            FolderIndexEvent { path: String::new(), event_id: 102, flags: 16 },
        ]).unwrap();
        assert_eq!(updated.event_id, 102);
        drop(engine);
        let restarted = SearchEngine::new(history).unwrap();
        assert_eq!(restarted.configure_folder_index(config).unwrap().event_id, 100);
        std::fs::remove_dir_all(root).unwrap();
    }
}
