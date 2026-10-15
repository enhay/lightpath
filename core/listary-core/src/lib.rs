uniffi::setup_scaffolding!();

mod engine;
mod files;
mod folder_index;
mod history;
mod matcher;
mod query;

pub use engine::SearchEngine;

#[derive(Clone, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum SearchItemKind {
    Application,
    WebSearch,
    Command,
    Url,
    MoreResults,
    File,
    Folder,
    FilterFolder,
    Filter,
}

#[derive(Clone, Debug, uniffi::Enum)]
pub enum SearchContext {
    Launcher,
    Dialog,
    FileManager,
    FileSearch,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct HistoryKey {
    pub kind: SearchItemKind,
    pub id: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct AppEntry {
    pub path: String,
    pub display_name: String,
    pub alternate_name: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct KeywordEntry {
    pub id: String,
    pub title: String,
    pub keyword: String,
    pub kind: SearchItemKind,
    pub target: String,
    pub hotkey: Option<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct SearchConfig {
    pub keywords: Vec<KeywordEntry>,
    pub filters: Vec<SearchFilter>,
    pub priority_rules: Vec<PriorityRule>,
    pub home_path: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct Candidate {
    pub path: String,
    pub name: String,
    pub is_folder: bool,
    pub content_types: Vec<String>,
    pub modified_at: Option<i64>,
    pub last_used_at: Option<i64>,
    pub use_count: u64,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PathHistoryEntry {
    pub path: String,
    pub is_folder: bool,
    /// Unix seconds, consistent with Candidate.last_used_at.
    pub last_visit: i64,
    pub source_app: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct SearchFilter {
    pub keyword: String,
    pub title: String,
    pub search_for_files: bool,
    pub search_for_folders: bool,
    pub extensions: Vec<String>,
    pub search_in_folders: Vec<String>,
    pub extra_query: String,
    pub modified_within_days: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PriorityLevel { High, Normal, Low, Ignore, NoIndex }

#[derive(Clone, Debug, uniffi::Record)]
pub struct PriorityRule {
    pub folder: Option<String>,
    pub filename_regex: Option<String>,
    pub level: PriorityLevel,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct TextMatch {
    pub score: i32,
    pub positions: Vec<u32>,
}

#[uniffi::export]
pub fn match_text(text: String, query: String) -> Option<TextMatch> {
    matcher::fuzzy_match(&text, &query).map(|matched| TextMatch { score: matched.score, positions: matched.positions })
}

#[uniffi::export]
pub fn validate_filename_regex(pattern: String) -> Result<(), SearchError> {
    regex::Regex::new(&pattern).map(|_| ()).map_err(|error| SearchError::Configuration { message: format!("文件名正则无效：{error}") })
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct SearchItem {
    pub kind: SearchItemKind,
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub target: String,
    pub keyword: Option<String>,
    pub parameters: Option<String>,
    pub highlight_positions: Vec<u32>,
    pub hotkey: Option<String>,
    pub history_key: HistoryKey,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct Results {
    pub query_id: u64,
    pub items: Vec<SearchItem>,
    pub total: u32,
    pub append_only: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FileSearchSort { Relevance, Name, Modified }

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchOptions {
    pub filter_keyword: Option<String>,
    pub modified_within_days: Option<u32>,
    pub include_uncommon: bool,
    pub sort: FileSearchSort,
    pub ascending: bool,
}

impl Default for FileSearchOptions {
    fn default() -> Self {
        Self { filter_keyword: None, modified_within_days: None, include_uncommon: false,
            sort: FileSearchSort::Relevance, ascending: false }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchRow {
    pub item: SearchItem,
    pub modified_at: Option<i64>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchResults {
    pub query_id: u64,
    pub rows: Vec<FileSearchRow>,
    pub total: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FolderIndexRoot { pub path: String, pub volume_id: String }

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FolderIndexConfig {
    pub enabled: bool,
    pub roots: Vec<FolderIndexRoot>,
    pub excluded_directory_names: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FolderIndexEvent { pub path: String, pub event_id: u64, pub flags: u32 }

#[derive(Clone, Debug, uniffi::Record)]
pub struct FolderIndexStatus {
    pub generation: u64,
    pub event_id: u64,
    pub entry_count: u64,
    pub ready: bool,
    pub needs_rebuild: bool,
}

#[derive(Debug, uniffi::Error)]
pub enum SearchError {
    History { message: String },
    Configuration { message: String },
    Index { message: String },
}

impl std::fmt::Display for SearchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::History { message } | Self::Configuration { message } | Self::Index { message } => write!(f, "{message}"),
        }
    }
}

impl std::error::Error for SearchError {}

#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_owned()
}
