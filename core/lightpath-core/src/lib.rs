uniffi::setup_scaffolding!();

mod content_text;
mod content_index;
mod engine;
mod files;
mod file_metadata;
mod folder_index;
mod history;
mod index_cache;
mod matcher;
mod query;

pub use engine::{FileSearchCursor, FileSearchDelta, SearchEngine};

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
    FolderDialog,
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
    pub search_terms: Vec<String>,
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

#[derive(Clone, Debug, Default, uniffi::Record)]
pub struct Candidate {
    pub path: String,
    pub name: String,
    pub is_folder: bool,
    pub content_types: Vec<String>,
    pub modified_at: Option<i64>,
    pub last_used_at: Option<i64>,
    pub use_count: u64,
    #[uniffi(default = None)]
    pub added_at: Option<i64>,
    #[uniffi(default = None)]
    pub created_at: Option<i64>,
    #[uniffi(default = None)]
    pub size_bytes: Option<u64>,
    #[uniffi(default = [])]
    pub where_froms: Vec<String>,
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
pub fn validate_search_config(config: SearchConfig) -> Result<(), SearchError> {
    files::FileConfig::new(&config).map(|_| ())
}

#[uniffi::export]
pub fn validate_filename_regex(pattern: String) -> Result<(), SearchError> {
    regex::Regex::new(&pattern).map(|_| ()).map_err(|error| SearchError::Configuration { message: format!("文件名正则无效：{error}") })
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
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
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FileSearchSort { Relevance, Name, Modified, Path, Size }

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FileSearchItemType { Any, File, Folder }

impl Default for FileSearchItemType { fn default() -> Self { Self::Any } }

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum FileSearchConceptScope { Name, Directory, NameOrDirectory }

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchConcept {
    pub terms: Vec<String>,
    pub scope: FileSearchConceptScope,
    /// Every required concept must match. Optional concepts are vague recollections: at least one of them must
    /// match, and each further match only ranks the file higher.
    pub required: bool,
}

/// One Spotlight query limited to directories whose names already satisfy some concepts.
#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchSpotlightBranch {
    pub expression: String,
    pub directories: Vec<String>,
}

#[derive(Clone, Debug, Default, uniffi::Record)]
pub struct FileSearchCriteria {
    pub concepts: Vec<FileSearchConcept>,
    pub exact_filename: Option<String>,
    pub filename_groups: Vec<Vec<String>>,
    pub directories: Vec<String>,
    pub path_fragments: Vec<String>,
    pub extensions: Vec<String>,
    pub item_type: FileSearchItemType,
    /// Unix seconds, inclusive.
    pub modified_after: Option<i64>,
    /// Unix seconds, exclusive.
    pub modified_before: Option<i64>,
    /// A remembered modification range (Unix seconds, inclusive lower, exclusive upper). It ranks files near it first;
    /// it limits recall only when the criteria carry no name condition.
    pub preferred_after: Option<i64>,
    pub preferred_before: Option<i64>,
    /// The user's own wording; terms that appear in it rank above synonyms and translations.
    pub query_text: Option<String>,
    /// Likely extensions guessed from the description. Like the remembered range, they rank matching files first and
    /// limit recall only when the criteria carry no name condition.
    pub preferred_extensions: Vec<String>,
    /// Folders the user vaguely remembers (absolute paths). Files inside rank higher; they limit recall only when
    /// the criteria carry no name condition.
    pub preferred_directories: Vec<String>,
    #[uniffi(default = None)]
    pub added_after: Option<i64>,
    #[uniffi(default = None)]
    pub added_before: Option<i64>,
    #[uniffi(default = None)]
    pub created_after: Option<i64>,
    #[uniffi(default = None)]
    pub created_before: Option<i64>,
    #[uniffi(default = None)]
    pub size_min: Option<u64>,
    #[uniffi(default = None)]
    pub size_max: Option<u64>,
    #[uniffi(default = [])]
    pub source_terms: Vec<String>,
    #[uniffi(default = None)]
    pub preferred_added_after: Option<i64>,
    #[uniffi(default = None)]
    pub preferred_added_before: Option<i64>,
    #[uniffi(default = None)]
    pub preferred_created_after: Option<i64>,
    #[uniffi(default = None)]
    pub preferred_created_before: Option<i64>,
    #[uniffi(default = None)]
    pub preferred_size_min: Option<u64>,
    #[uniffi(default = None)]
    pub preferred_size_max: Option<u64>,
    #[uniffi(default = [])]
    pub preferred_source_terms: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchOptions {
    pub criteria: Option<FileSearchCriteria>,
    pub filter_keyword: Option<String>,
    pub modified_within_days: Option<u32>,
    pub include_uncommon: bool,
    pub sort: FileSearchSort,
    pub ascending: bool,
    #[uniffi(default = [])]
    pub filter_keywords: Vec<String>,
    #[uniffi(default = [])]
    pub removed_paths: Vec<String>,
}

impl Default for FileSearchOptions {
    fn default() -> Self {
        Self { criteria: None, filter_keyword: None, modified_within_days: None, include_uncommon: false,
            sort: FileSearchSort::Relevance, ascending: false, filter_keywords: vec![], removed_paths: vec![] }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchRow {
    pub item: SearchItem,
    pub modified_at: Option<i64>,
    #[uniffi(default = None)]
    pub added_at: Option<i64>,
    #[uniffi(default = None)]
    pub created_at: Option<i64>,
    #[uniffi(default = None)]
    pub size_bytes: Option<u64>,
    #[uniffi(default = false)]
    pub source_matched: bool,
    #[uniffi(default = false)]
    pub content_matched: bool,
    #[uniffi(default = None)]
    pub content_snippet: Option<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FileSearchResults {
    pub query_id: u64,
    pub rows: Vec<FileSearchRow>,
    pub total: u64,
    pub filter_counts: std::collections::HashMap<String, u64>,
    pub date_counts: std::collections::HashMap<u32, u64>,
}

#[derive(Default, uniffi::Record)]
pub struct FileProjection {
    pub indices: Vec<u32>,
    pub filter_counts: std::collections::HashMap<String, u64>,
    pub date_counts: std::collections::HashMap<u32, u64>,
}

#[derive(uniffi::Enum, PartialEq, Debug)]
pub enum IndexDiagnosis { Missing, Ignored, Excluded, Disabled, OutsideRoots, Preparing, NotIndexed, LowPriority, Indexed }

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
