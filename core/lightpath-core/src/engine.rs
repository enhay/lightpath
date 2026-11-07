use crate::folder_index::FolderIndex;
use crate::{FolderIndexConfig, FolderIndexEvent, FolderIndexStatus};
use crate::files::{file_item, merge_candidate, normalize_path, FileConfig, IndexedMatch};
use crate::history::{Execution, History, PathHistory};
use crate::matcher::fuzzy_match;
use crate::{FileSearchOptions, FileSearchSort, FileSearchRow, FileSearchResults, AppEntry, Candidate, HistoryKey, KeywordEntry, PathHistoryEntry, Results, SearchConfig, SearchContext, SearchError, SearchItem, SearchItemKind};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone)]
struct Session {
    query_id: Option<u64>,
    results: Vec<SearchItem>,
    total: u64,
    query: String,
    context: SearchContext,
    candidates: HashMap<String, Candidate>,
    cancelled: Arc<AtomicBool>,
    file_options: Option<FileSearchOptions>,
    indexed_matches: HashMap<String, IndexedMatch>,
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
}

#[uniffi::export]
impl SearchEngine {
    #[uniffi::constructor]
    pub fn new(history_dir: String) -> Result<Self, SearchError> {
        Ok(Self { folder_index: FolderIndex::new(&history_dir), state: Mutex::new(State {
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
        self.search_request(session, query_id, query, context, options);
    }

    pub fn search_files(&self, session: u64, query_id: u64, query: String, options: FileSearchOptions) {
        self.search_request(session, query_id, query, SearchContext::FileSearch, Some(options));
    }

    pub fn get_file_search_results(&self, session: u64, query_id: u64, offset: u32, limit: u32) -> FileSearchResults {
        let state = self.state.lock().expect("search state");
        let Some(request) = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire)) else {
            return FileSearchResults { query_id, rows: Vec::new(), total: 0 };
        };
        let rows = request.results.iter().skip(offset as usize).take(limit as usize).map(|item| FileSearchRow {
            modified_at: request.candidates.get(&item.target).and_then(|candidate| candidate.modified_at), item: item.clone(),
        }).collect();
        FileSearchResults { query_id, rows, total: request.total }
    }

    pub fn get_spotlight_query(&self, session: u64, query_id: u64) -> Option<String> {
        let state = self.state.lock().expect("search state");
        let request = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id) && !request.cancelled.load(Ordering::Acquire))?;
        state.files.spotlight_query(&state.files.prepare(&effective_query(request)), request.file_options.as_ref(),
            matches!(request.context, SearchContext::FileSearch))
    }

    pub fn ingest_candidates(&self, session: u64, query_id: u64, items: Vec<Candidate>) {
        self.merge_into(session, query_id, |request| {
            for mut item in items {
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
        let (index_generation, indexed) = self.folder_index.query(&parsed, &sources.files, current.file_options.as_ref(), &history, now, &current.cancelled);
        if indexed.is_empty() || self.folder_index.generation() != index_generation { return false; }
        self.merge_into(session, query_id, |request| {
            for (candidate, matched) in indexed {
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
        self.folder_index.configure(config, files)
    }

    pub fn rebuild_folder_index(&self, generation: u64, event_id: u64) -> Result<FolderIndexStatus, SearchError> {
        self.folder_index.rebuild(generation, event_id)
    }

    pub fn apply_fs_events(&self, generation: u64, events: Vec<FolderIndexEvent>) -> Result<FolderIndexStatus, SearchError> {
        self.folder_index.apply(generation, events)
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
                    is_folder: entry.is_folder, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 };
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
    fn search_request(&self, session: u64, query_id: u64, query: String, context: SearchContext, options: Option<FileSearchOptions>) {
        let (mut request, sources, path_history, previous) = {
            let mut state = self.state.lock().expect("search state");
            let Some(current) = state.sessions.get(&session) else { return; };
            if current.query_id.is_some_and(|latest| query_id <= latest) { return; }
            current.cancelled.store(true, Ordering::Release);
            let request = Session { query_id: Some(query_id), query, context, file_options: options, ..Session::empty() };
            let previous = state.sessions.insert(session, Arc::new(request.clone()));
            (request, state.sources(), state.path_history.entries.clone(), previous)
        };
        drop(previous);
        for visit in path_history {
            // Visits outlive their files; only existing paths can be recalled as search results.
            if !std::path::Path::new(&visit.path).exists() { continue; }
            let name = std::path::Path::new(&visit.path).file_name().and_then(|name| name.to_str()).unwrap_or("/").to_owned();
            request.candidates.insert(visit.path.clone(), Candidate {
                path: visit.path, name, is_folder: visit.is_folder, content_types: Vec::new(),
                modified_at: None, last_used_at: Some((visit.visited_at / 1_000_000_000) as i64), use_count: 0,
            });
        }
        update_results(&sources, &mut request);
        self.publish_request(session, request);
    }

    // Spotlight and the index merge into the same request from separate tasks. Holding the
    // lock from read to publish keeps one merge from dropping the other's candidates.
    fn merge_into(&self, session: u64, query_id: u64, merge: impl FnOnce(&mut Session)) -> bool {
        let mut state = self.state.lock().expect("search state");
        let Some(current) = state.sessions.get(&session).filter(|request| request.query_id == Some(query_id)
            && !request.cancelled.load(Ordering::Acquire)) else { return false; };
        let mut request = (**current).clone();
        let sources = state.sources();
        merge(&mut request);
        update_results(&sources, &mut request);
        if request.cancelled.load(Ordering::Acquire) { return false; }
        let previous = state.sessions.insert(session, Arc::new(request));
        drop(state);
        drop(previous);
        true
    }

    fn publish_request(&self, session: u64, request: Session) {
        if request.cancelled.load(Ordering::Acquire) { return; }
        let mut state = self.state.lock().expect("search state");
        if state.sessions.get(&session).is_some_and(|current| current.query_id == request.query_id
            && Arc::ptr_eq(&current.cancelled, &request.cancelled) && !current.cancelled.load(Ordering::Acquire)) {
            let previous = state.sessions.insert(session, Arc::new(request));
            drop(state);
            drop(previous);
        }
    }

}

impl Session {
    fn empty() -> Self {
        Self { query_id: None, results: Vec::new(), total: 0, query: String::new(), context: SearchContext::Launcher,
            candidates: HashMap::new(), cancelled: Arc::new(AtomicBool::new(false)), file_options: None, indexed_matches: HashMap::new() }
    }
}

fn path_kind(kind: &SearchItemKind) -> bool {
    matches!(kind, SearchItemKind::Application | SearchItemKind::File | SearchItemKind::Folder | SearchItemKind::FilterFolder)
}

fn identity(item: &SearchItem) -> String {
    // Paths are deduplicated case-insensitively, as the original does.
    if path_kind(&item.kind) { format!("path:{}", item.target.to_lowercase()) } else { format!("{:?}:{}", item.kind, item.id) }
}

fn collect_ranked(state: &SearchSources, request: &Session) -> Vec<RankedItem> {
    let mut candidates = match request.context {
        SearchContext::Launcher => launch_candidates(&state.apps, &state.keywords, &state.history, &request.query),
        SearchContext::FileManager => keyword_candidates(
            state.keywords.iter().filter(|keyword| keyword.kind == SearchItemKind::Command),
            &state.history, &request.query,
        ),
        _ => Vec::new(),
    };
    let parsed = state.files.prepare(&effective_query(request));
    if matches!(request.context, SearchContext::FileSearch) && parsed.filename_words.is_empty() && parsed.path_groups.is_empty()
        && !state.files.browses(&parsed, request.file_options.as_ref()) { return candidates; }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).expect("clock after Unix epoch").as_secs() as i64;
    let mut paths: Vec<_> = request.candidates.values().collect();
    paths.sort_by(|left, right| left.path.cmp(&right.path));
    for (index, candidate) in paths.into_iter().enumerate() {
        if index % 64 == 0 && request.cancelled.load(Ordering::Acquire) { return Vec::new(); }
        let options = request.file_options.as_ref();
        if options.and_then(|options| options.modified_within_days).is_some_and(|days| {
            !candidate.modified_at.is_some_and(|time| time >= now.saturating_sub(i64::from(days) * 86400))
        }) { continue; }
        let hide_low = options.is_some_and(|options| !options.include_uncommon);
        let matched = if let Some(indexed) = request.indexed_matches.get(&candidate.path) {
            state.files.matched_indexed(candidate, &parsed, now, hide_low, indexed)
        } else { state.files.matched(candidate, &parsed, now, hide_low) };
        if let Some(matched) = matched {
            let mut ranked = RankedItem::new(file_item(candidate, matched.positions), matched.match_score, &state.history, &request.query);
            ranked.engine_score = Some(matched.engine_score);
            ranked.low = matched.low;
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
            candidates.push(RankedItem::new(item, 1, &state.history, &request.query));
            for path in &filter.search_in_folders {
                let candidate = Candidate { path: path.clone(), name: std::path::Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or("/").to_owned(),
                    is_folder: true, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 };
                if matches!(state.files.priority(&candidate), crate::PriorityLevel::Ignore | crate::PriorityLevel::NoIndex) { continue; }
                let mut item = file_item(&candidate, Vec::new());
                item.kind = SearchItemKind::FilterFolder;
                item.keyword = Some(format!("{}:", filter.keyword));
                candidates.push(RankedItem::new(item, 1, &state.history, &request.query));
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
            existing.engine_score = existing.engine_score.max(candidate.engine_score);
            existing.exact = existing.exact.max(candidate.exact);
            existing.prefix = existing.prefix.max(candidate.prefix);
            existing.recent = existing.recent.max(candidate.recent);
            existing.low &= candidate.low;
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

fn update_results(state: &SearchSources, request: &mut Session) {
    let mut ordered = merge(collect_ranked(state, request));
    let explicit_sort = request.file_options.as_ref().filter(|options| options.sort != FileSearchSort::Relevance);
    if let Some(options) = explicit_sort {
        ordered.sort_by(|left, right| {
            let order = match options.sort {
                FileSearchSort::Name => left.title.to_lowercase().cmp(&right.title.to_lowercase()),
                FileSearchSort::Modified => {
                    let left = request.candidates.get(&left.target).and_then(|candidate| candidate.modified_at);
                    let right = request.candidates.get(&right.target).and_then(|candidate| candidate.modified_at);
                    match (left, right) {
                        (Some(left), Some(right)) => left.cmp(&right),
                        (None, Some(_)) => return std::cmp::Ordering::Greater,
                        (Some(_), None) => return std::cmp::Ordering::Less,
                        (None, None) => std::cmp::Ordering::Equal,
                    }
                },
                FileSearchSort::Relevance => std::cmp::Ordering::Equal,
            };
            (if options.ascending { order } else { order.reverse() }).then_with(|| left.target.cmp(&right.target))
        });
    }
    let total = ordered.len();
    let launcher = matches!(request.context, SearchContext::Launcher);
    let limit = if launcher { 50 } else if matches!(request.context, SearchContext::FileSearch) { usize::MAX } else { 300 };
    let shape = ResultShape::new(total, launcher, limit);
    request.results = shape.apply(ordered, &request.query);
    request.total = total as u64;
}

struct RankedItem {
    item: SearchItem,
    score: i32,
    engine_score: Option<i32>,
    exact: Option<u64>,
    prefix: Option<u64>,
    recent: Option<u64>,
    low: bool,
}

impl RankedItem {
    fn new(item: SearchItem, score: i32, entries: &[Execution], query: &str) -> Self {
        let mut ranked = Self { item, score, engine_score: None, exact: None, prefix: None, recent: None, low: false };
        for entry in entries.iter().filter(|entry| entry.key == ranked.item.history_key) {
            ranked.recent = ranked.recent.max(Some(entry.timestamp));
            if !query.trim().is_empty() && entry.used_query == query { ranked.exact = ranked.exact.max(Some(entry.timestamp)); }
            if matches!(ranked.item.kind, SearchItemKind::Command | SearchItemKind::WebSearch) && entry.used_query.starts_with(query) {
                ranked.prefix = ranked.prefix.max(Some(entry.timestamp));
            }
        }
        if ranked.item.keyword.is_some() { ranked.prefix = ranked.prefix.or(Some(0)); }
        ranked
    }

    fn bucket(&self) -> usize {
        if self.exact.is_some() { 0 }
        else if self.prefix.is_some() { 1 }
        else { 2 }
    }

    /// Without learning for this query, applications precede files and low-priority files follow the rest.
    fn tier(&self) -> u8 {
        if self.item.kind == SearchItemKind::Application { 0 } else if self.low { 2 } else { 1 }
    }
}

fn merge(mut candidates: Vec<RankedItem>) -> Vec<SearchItem> {
    candidates.sort_by(|left, right| {
        left.bucket().cmp(&right.bucket()).then_with(|| match left.bucket() {
            0 => right.exact.cmp(&left.exact),
            1 => right.prefix.cmp(&left.prefix),
            _ => left.tier().cmp(&right.tier())
                .then_with(|| right.score.cmp(&left.score))
                .then_with(|| right.engine_score.unwrap_or(right.score).cmp(&left.engine_score.unwrap_or(left.score)))
                .then_with(|| right.recent.cmp(&left.recent)),
        })
    });
    candidates.into_iter().map(|candidate| candidate.item).collect()
}

fn launch_candidates(apps: &[AppEntry], keywords: &[KeywordEntry], history: &[Execution], query: &str) -> Vec<RankedItem> {
    let mut candidates = Vec::new();
    let parsed = crate::query::parse(query);
    if !parsed.skip_apps {
        for app in apps {
            let display_match = fuzzy_match(&app.display_name, query);
            let alternate_match = fuzzy_match(&app.alternate_name, query);
            let (score, positions) = match (display_match, alternate_match) {
                (Some(display), Some(alternate)) if alternate.score > display.score => (alternate.score, Vec::new()),
                (Some(display), _) => (display.score, display.positions),
                (None, Some(alternate)) => (alternate.score, Vec::new()),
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

fn keyword_candidates<'a>(keywords: impl Iterator<Item = &'a KeywordEntry>, history: &[Execution], query: &str) -> Vec<RankedItem> {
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
    merge(launch_candidates(apps, keywords, history, query))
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
            AppEntry { path: "/Applications/Report.app".into(), display_name: "Report".into(), alternate_name: "Report".into() },
            AppEntry { path: "/Applications/My Report Archive.app".into(), display_name: "My Report Archive".into(), alternate_name: "My Report Archive".into() },
        ];
        let mut history = vec![Execution { timestamp: 1, key: HistoryKey { kind: SearchItemKind::Application, id: apps[1].path.clone() }, used_query: "report archive".into(), parameters: None }];
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[0].path);
        history[0].used_query = "report".into();
        assert_eq!(collect_results(&apps, &[], &history, "report")[0].target, apps[1].path);
    }

    // A better-named file must not bury an application, and low-priority files follow normal ones.
    #[test]
    fn applications_precede_files_and_low_priority_files_follow() {
        let apps = vec![AppEntry { path: "/Applications/Google Chrome.app".into(), display_name: "Google Chrome".into(), alternate_name: "Google Chrome".into() }];
        let files = crate::files::FileConfig::new(&SearchConfig { keywords: Vec::new(), filters: Vec::new(), priority_rules: Vec::new(), home_path: "/Users/test".into() }).unwrap();
        let parsed = files.prepare("chrome");
        let mut candidates = launch_candidates(&apps, &[], &[], "chrome");
        for path in ["/Users/test/Library/Chrome", "/Library/Google/Chrome"] {
            let candidate = Candidate { path: path.into(), name: "Chrome".into(), is_folder: true, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 };
            let matched = files.matched(&candidate, &parsed, 0, false).unwrap();
            let mut ranked = RankedItem::new(file_item(&candidate, matched.positions), matched.match_score, &[], "chrome");
            ranked.engine_score = Some(matched.engine_score);
            ranked.low = matched.low;
            candidates.push(ranked);
        }
        assert_eq!(merge(candidates).iter().map(|item| item.target.as_str()).collect::<Vec<_>>(),
            vec!["/Applications/Google Chrome.app", "/Library/Google/Chrome", "/Users/test/Library/Chrome"]);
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
            AppEntry { path: "/Applications/Safari.app".into(), display_name: "Safari".into(), alternate_name: "Safari".into() },
            AppEntry { path: "/Applications/Visual Studio Code.app".into(), display_name: "Visual Studio Code".into(), alternate_name: "Visual Studio Code".into() },
        ];
        let keyword = KeywordEntry { id: "search".into(), title: "Search".into(), keyword: "s".into(), kind: SearchItemKind::WebSearch, target: "https://example.com?q={query}".into(), hotkey: None };
        let history = vec![Execution { timestamp: 1, key: HistoryKey { kind: SearchItemKind::Application, id: apps[1].path.clone() }, used_query: "s".into(), parameters: None }];
        let results = collect_results(&apps, &[keyword], &history, "s");
        assert_eq!(results.iter().map(|item| item.id.as_str()).collect::<Vec<_>>(), vec!["/Applications/Visual Studio Code.app", "search", "/Applications/Safari.app"]);
    }

    // Combining providers must retain engine scores as a tiebreaker for equally matching names.
    #[test]
    fn file_engine_score_breaks_equal_name_match_ties() {
        let mut candidates = Vec::new();
        for (path, engine_score) in [("/tmp/first", -100), ("/tmp/second", 100)] {
            let candidate = Candidate { path: path.into(), name: "report".into(), is_folder: false, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 };
            let match_score = fuzzy_match(&candidate.name, "report").unwrap().score;
            let mut ranked = RankedItem::new(file_item(&candidate, Vec::new()), match_score, &[], "report");
            ranked.engine_score = Some(engine_score);
            candidates.push(ranked);
        }
        assert_eq!(merge(candidates).iter().map(|item| item.id.as_str()).collect::<Vec<_>>(), vec!["/tmp/second", "/tmp/first"]);
    }

    // The "more" row counts toward the launcher's 50 rows, so exactly 50 matches are already truncated.
    #[test]
    fn more_row_takes_a_launcher_slot_before_truncation() {
        let ordered: Vec<_> = (0..50).map(|index| {
            let candidate = Candidate { path: format!("/tmp/{index}"), name: index.to_string(), is_folder: false, content_types: Vec::new(), modified_at: None, last_used_at: None, use_count: 0 };
            file_item(&candidate, Vec::new())
        }).collect();
        let results = ResultShape::new(ordered.len(), true, 50).apply(ordered, "q");
        let kinds: Vec<_> = results.iter().map(|item| item.kind == SearchItemKind::MoreResults).collect();
        assert_eq!(results.len(), 51);
        assert!(kinds[8] && kinds[50]);
        assert_eq!(kinds.iter().filter(|more| **more).count(), 2);
        assert_eq!(results[49].id, "/tmp/48");
    }
}
