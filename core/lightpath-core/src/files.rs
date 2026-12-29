use crate::FileSearchConceptScope;
use crate::matcher::{fuzzy_match, keyword_matches, Match, PreparedFuzzy};
use crate::query::ParsedQuery;
use crate::{Candidate, HistoryKey, PriorityLevel, SearchConfig, SearchError, SearchFilter, SearchItem, SearchItemKind};
use regex::Regex;
use std::collections::HashSet;
use std::path::{Component, Path};
use unicode_normalization::UnicodeNormalization;

const HIGH_PRIORITY_BOOST: i32 = 10000;
const LOW_PRIORITY_PENALTY: i32 = 10000;
const RECENT_USE_DAYS: i64 = 30;
const RECENT_USE_DAILY_BOOST: i32 = 20;
const PATH_DEPTH_PENALTY: i32 = 20;

pub(crate) fn normalize_path(path: &str) -> Option<String> {
    if !Path::new(path).is_absolute() || path.contains('\0') { return None; }
    let mut parts = Vec::new();
    for part in Path::new(path).components() {
        match part {
            Component::Normal(part) => parts.push(part.to_str()?),
            Component::ParentDir => { parts.pop(); },
            _ => {},
        }
    }
    let path = format!("/{}", parts.join("/"));
    Some(if path.is_ascii() { path } else { path.nfc().collect() })
}

pub(crate) fn within(path: &str, folder: &str) -> bool {
    path == folder || folder == "/" || path.strip_prefix(folder).is_some_and(|suffix| suffix.starts_with('/'))
}

fn upper<T: Ord>(left: Option<T>, right: Option<T>) -> Option<T> {
    match (left, right) { (Some(left), Some(right)) => Some(left.min(right)), (left, right) => left.or(right) }
}
fn date_accepts(value: Option<i64>, after: Option<i64>, before: Option<i64>) -> bool {
    (after.is_none() && before.is_none()) || value.is_some_and(|value| after.is_none_or(|after| value >= after) && before.is_none_or(|before| value < before))
}
fn size_accepts(value: Option<u64>, min: Option<u64>, max: Option<u64>) -> bool {
    value.is_some_and(|value| min.is_none_or(|min| value >= min) && max.is_none_or(|max| value <= max))
}
fn source_matches(terms: &[String], sources: &[String]) -> bool {
    terms.iter().any(|term| sources.iter().any(|source| source.to_lowercase().contains(term)))
}

impl crate::FileSearchCriteria {
    pub(crate) fn validated(mut self) -> Result<Self, SearchError> {
        if self.filename_groups.iter().any(|group| group.is_empty() || group.iter().any(|word| word.trim().is_empty() || word.contains('\0'))) {
            return Err(invalid("文件名关键词组不能为空"));
        }
        for group in &mut self.filename_groups {
            for word in group { *word = word.nfc().collect(); }
        }
        for concept in &mut self.concepts {
            if concept.terms.is_empty() || concept.terms.iter().any(|term| term.trim().is_empty() || term.chars().any(char::is_control)) {
                return Err(invalid("概念关键词不能为空或包含控制字符"));
            }
            for term in &mut concept.terms { *term = term.nfc().collect(); }
            // Generic terms (one Chinese character, fewer than three Latin letters) recall thousands of unrelated files.
            concept.terms.retain(|term| specific(term));
        }
        self.concepts.retain(|concept| !concept.terms.is_empty());
        if self.preferred_after.is_some_and(|after| self.preferred_before.is_some_and(|before| after >= before)) {
            return Err(invalid("修改时间区间无效"));
        }
        for term in self.source_terms.iter_mut().chain(self.preferred_source_terms.iter_mut()) {
            if term.trim().is_empty() || term.chars().any(char::is_control) { return Err(invalid("来源关键词无效")); }
            *term = term.nfc().collect::<String>().to_lowercase();
        }
        // Without a name condition a remembered time is what narrows recall; with one, it only ranks.
        if self.exact_filename.is_none() && self.filename_groups.is_empty() && self.concepts.is_empty() {
            if self.extensions.is_empty() && self.item_type != crate::FileSearchItemType::Folder { self.extensions = self.preferred_extensions.clone(); }
            if self.directories.is_empty() { self.directories = self.preferred_directories.clone(); }
            self.added_after = self.added_after.max(self.preferred_added_after);
            self.added_before = upper(self.added_before, self.preferred_added_before);
            self.created_after = self.created_after.max(self.preferred_created_after);
            self.created_before = upper(self.created_before, self.preferred_created_before);
            self.size_min = self.size_min.max(self.preferred_size_min);
            self.size_max = upper(self.size_max, self.preferred_size_max);
            if self.source_terms.is_empty() { self.source_terms = self.preferred_source_terms.clone(); }
            self.modified_after = self.modified_after.max(self.preferred_after);
            self.modified_before = match (self.modified_before, self.preferred_before) {
                (Some(left), Some(right)) => Some(left.min(right)), (left, right) => left.or(right),
            };
        }
        for (after, before) in [(self.added_after, self.added_before), (self.created_after, self.created_before),
            (self.preferred_added_after, self.preferred_added_before), (self.preferred_created_after, self.preferred_created_before)] {
            if after.is_some_and(|after| before.is_some_and(|before| after >= before)) { return Err(invalid("日期区间无效")); }
        }
        for (min, max) in [(self.size_min, self.size_max), (self.preferred_size_min, self.preferred_size_max)] {
            if min.is_some_and(|min| max.is_some_and(|max| min > max)) { return Err(invalid("文件大小区间无效")); }
        }
        if let Some(name) = &mut self.exact_filename {
            *name = name.nfc().collect();
            if name.trim().is_empty() || name.contains(['/', '\0']) { return Err(invalid("准确文件名无效")); }
        }
        for fragment in &mut self.path_fragments { *fragment = fragment.nfc().collect(); }
        for directory in self.directories.iter_mut().chain(self.preferred_directories.iter_mut()) {
            *directory = normalize_path(directory).ok_or_else(|| invalid("搜索根目录必须为绝对路径"))?;
        }
        if self.path_fragments.iter().any(|part| part.trim().is_empty() || part.contains('\0')) {
            return Err(invalid("路径片段不能为空"));
        }
        for extension in self.extensions.iter_mut().chain(self.preferred_extensions.iter_mut()) {
            *extension = extension.trim_start_matches('.').to_lowercase();
            if extension.is_empty() || extension.chars().any(|c| c.is_whitespace() || matches!(c, '/' | '\\' | '*' | '?' | '\0' | '.')) {
                return Err(invalid("扩展名无效"));
            }
        }
        if self.item_type == crate::FileSearchItemType::Folder && !self.extensions.is_empty() {
            return Err(invalid("目录类型不能限定文件扩展名"));
        }
        if self.modified_after.is_some_and(|after| self.modified_before.is_some_and(|before| after >= before)) {
            return Err(invalid("修改时间区间无效"));
        }
        if self.directories.is_empty() && self.exact_filename.is_none() && self.filename_groups.is_empty() && self.concepts.is_empty() && self.extensions.is_empty()
            && self.modified_after.is_none() && self.modified_before.is_none() && !self.needs_metadata() {
            return Err(invalid("全盘搜索需要文件名、扩展名或修改日期"));
        }
        Ok(self)
    }

    pub(crate) fn has_index_anchor(&self) -> bool {
        self.exact_filename.is_some() || !self.filename_groups.is_empty() || !self.concepts.is_empty()
            || !self.extensions.is_empty() || !self.directories.is_empty()
    }
    pub(crate) fn needs_added(&self) -> bool { self.added_after.is_some() || self.added_before.is_some() || self.preferred_added_after.is_some() || self.preferred_added_before.is_some() }
    pub(crate) fn needs_created(&self) -> bool { self.created_after.is_some() || self.created_before.is_some() || self.preferred_created_after.is_some() || self.preferred_created_before.is_some() }
    pub(crate) fn needs_size(&self) -> bool { self.size_min.is_some() || self.size_max.is_some() || self.preferred_size_min.is_some() || self.preferred_size_max.is_some() }
    pub(crate) fn needs_metadata(&self) -> bool { self.needs_added() || self.needs_created() || self.needs_size() || !self.source_terms.is_empty() || !self.preferred_source_terms.is_empty() }
    pub(crate) fn source_matches(&self, candidate: &Candidate) -> bool {
        source_matches(&self.source_terms, &candidate.where_froms) || source_matches(&self.preferred_source_terms, &candidate.where_froms)
    }
    pub(crate) fn accepts(&self, candidate: &Candidate, content: Option<&crate::content_index::Evidence>) -> bool {
        self.accepts_content(candidate, content)
            && date_accepts(candidate.added_at, self.added_after, self.added_before)
            && date_accepts(candidate.created_at, self.created_after, self.created_before)
            && (!(self.size_min.is_some() || self.size_max.is_some()) || (!candidate.is_folder && size_accepts(candidate.size_bytes, self.size_min, self.size_max)))
            && (self.source_terms.is_empty() || source_matches(&self.source_terms, &candidate.where_froms))
    }
    pub(crate) fn accepts_base(&self, candidate: &Candidate) -> bool {
        self.accepts_content(candidate, None)
    }
    pub(crate) fn accepts_content(&self, candidate: &Candidate, content: Option<&crate::content_index::Evidence>) -> bool {
        if !self.directories.is_empty() && !self.directories.iter().any(|root| candidate.path != *root && within(&candidate.path, root)) { return false; }
        if matches!(self.item_type, crate::FileSearchItemType::File) && candidate.is_folder
            || matches!(self.item_type, crate::FileSearchItemType::Folder) && !candidate.is_folder { return false; }
        if !self.extensions.is_empty() {
            let extension = Path::new(&candidate.name).extension().and_then(|value| value.to_str()).unwrap_or("");
            if candidate.is_folder || !self.extensions.iter().any(|allowed| allowed.eq_ignore_ascii_case(extension)) { return false; }
        }
        if self.modified_after.is_some_and(|after| !candidate.modified_at.is_some_and(|time| time >= after))
            || self.modified_before.is_some_and(|before| !candidate.modified_at.is_some_and(|time| time < before)) { return false; }
        let parent = Path::new(&candidate.path).parent().and_then(|value| value.to_str()).unwrap_or("/").to_lowercase();
        if !self.path_fragments.iter().all(|fragment| parent.contains(&fragment.to_lowercase())) { return false; }
        // A partial hit in a shared ancestor alone would admit a whole project.
        let mut optional_hit = content.is_some_and(|hit| hit.fallback);
        let mut all_optional_in_path = true;
        for concept in &self.concepts {
            if !concept.required && optional_hit { continue; }
            let direct = concept.scope != FileSearchConceptScope::Directory && concept.terms.iter().any(|term| {
                keyword_matches(&candidate.name, &format!("{term} ")) || (concept.scope == FileSearchConceptScope::NameOrDirectory
                    && content.is_some_and(|hit| hit.terms.contains(term)))
            });
            let directory = !direct && concept.scope != FileSearchConceptScope::Name && concept.terms.iter().any(|term| {
                term.to_lowercase().split_whitespace().all(|word| parent.contains(word))
            });
            if concept.required {
                if !direct && !directory { return false; }
            } else {
                optional_hit = direct || (directory && concept.scope == FileSearchConceptScope::Directory);
                all_optional_in_path &= directory;
            }
        }
        if !optional_hit && !all_optional_in_path { return false; }
        self.filename_match(&candidate.name).is_some()
    }

    /// Relevance of an accepted candidate, added to the engine score: concept hits in the name outweigh hits in the
    /// parent directory, specific terms and the user's own words weigh more, then the remembered time, folders the
    /// user recently opened and recent modification.
    pub(crate) fn relevance(&self, candidate: &Candidate, recent_folders: &[String], now: i64, content: Option<&crate::content_index::Evidence>) -> i32 {
        let name = candidate.name.to_lowercase();
        let parent = Path::new(&candidate.path).parent().and_then(|value| value.to_str()).unwrap_or("/").to_lowercase();
        let text = self.query_text.as_deref().unwrap_or("").to_lowercase();
        let mut used = HashSet::new();
        let mut total = 0;
        for concept in &self.concepts {
            let mut best = (0, None);
            for term in &concept.terms {
                let in_content = concept.scope == FileSearchConceptScope::NameOrDirectory
                    && content.is_some_and(|hit| hit.terms.contains(term));
                let term = term.to_lowercase();
                // A term repeated across concepts must not satisfy two of them with one word.
                if used.contains(&term) { continue; }
                let own = text.contains(&term);
                let weight = term.chars().map(|c| if c.is_ascii() { 1 } else { 2 }).sum::<i32>().min(8) + if own { 4 } else { 0 };
                let words: Vec<_> = term.split_whitespace().collect();
                let value = if concept.scope != FileSearchConceptScope::Directory && words.iter().all(|word| name.contains(word)) { 10 + weight }
                    else if in_content { 7 + weight * 3 / 4 }
                    else if concept.scope != FileSearchConceptScope::Name && words.iter().all(|word| parent.contains(word)) { 4 + weight / 2 }
                    else { 0 };
                if value > best.0 { best = (value, Some(term)); }
            }
            if let Some(term) = best.1 { used.insert(term); }
            total += best.0;
        }
        if self.preferred_after.is_some() || self.preferred_before.is_some() {
            const DAY: i64 = 86400;
            let distance = |time: i64| {
                let early = self.preferred_after.map_or(0, |after| after - time);
                let late = self.preferred_before.map_or(0, |before| time - before + 1);
                early.max(late).max(0)
            };
            // Files are often modified after they were written; a date in the name counts like the modification time.
            let nearest = candidate.modified_at.into_iter().chain(filename_date(&candidate.name)).map(distance).min();
            if let Some(nearest) = nearest { total += (6 - nearest / (7 * DAY)).max(0) as i32; }
        }
        for (value, after, before) in [(candidate.added_at, self.preferred_added_after, self.preferred_added_before),
            (candidate.created_at, self.preferred_created_after, self.preferred_created_before)] {
            if after.is_some() || before.is_some() {
                if let Some(value) = value {
                    let distance = after.map_or(0, |after| after - value).max(before.map_or(0, |before| value - before + 1)).max(0);
                    total += (6 - distance / (7 * 86400)).max(0) as i32;
                }
            }
        }
        if !candidate.is_folder && (self.preferred_size_min.is_some() || self.preferred_size_max.is_some())
            && size_accepts(candidate.size_bytes, self.preferred_size_min, self.preferred_size_max) { total += 6; }
        if source_matches(&self.preferred_source_terms, &candidate.where_froms) { total += 6; }
        if !candidate.is_folder && !self.preferred_extensions.is_empty() {
            let extension = Path::new(&candidate.name).extension().and_then(|value| value.to_str()).unwrap_or("");
            if self.preferred_extensions.iter().any(|preferred| preferred.eq_ignore_ascii_case(extension)) { total += 5; }
        }
        if self.preferred_directories.iter().any(|folder| within(&candidate.path, folder)) { total += 6; }
        if recent_folders.iter().any(|folder| within(&candidate.path, folder)) { total += 3; }
        if candidate.modified_at.is_some_and(|time| now - time < 30 * 86400) { total += 1; }
        total * 20
    }

    pub(crate) fn filename_match(&self, name: &str) -> Option<Match> {
        if self.exact_filename.as_ref().is_some_and(|exact| exact.to_lowercase() != name.nfc().collect::<String>().to_lowercase()) { return None; }
        if self.filename_groups.is_empty() { return Some(Match { score: 1, positions: Vec::new() }); }
        self.filename_groups.iter().filter_map(|group| {
            if !group.iter().all(|word| keyword_matches(name, &format!("{word} "))) { return None; }
            let mut score = 0i32;
            let mut positions = Vec::new();
            for word in group {
                if let Some(matched) = fuzzy_match(name, word) {
                    score = score.saturating_add(matched.score);
                    positions.extend(matched.positions);
                }
            }
            positions.sort_unstable(); positions.dedup();
            Some(Match { score: score.max(1), positions })
        }).max_by_key(|matched| matched.score)
    }

    /// The Spotlight expression inside `directory`: concepts its path already satisfies are dropped.
    pub(crate) fn scoped_expression(&self, directory: &str) -> String {
        let directory = directory.to_lowercase();
        let mut scoped = self.clone();
        scoped.concepts.retain(|concept| concept.scope == FileSearchConceptScope::Name
            || !concept.terms.iter().any(|term| term.to_lowercase().split_whitespace().all(|word| directory.contains(word))));
        scoped.spotlight_expression()
    }

    pub(crate) fn directory_query(&self) -> Option<String> {
        let terms: Vec<_> = self.concepts.iter().filter(|concept| concept.scope != FileSearchConceptScope::Name)
            .flat_map(|concept| concept.terms.iter()).collect();
        if terms.is_empty() { return None; }
        Some(format!("kMDItemContentTypeTree == \"public.folder\" && ({})", terms.iter()
            .map(|term| format!("kMDItemFSName == \"*{}*\"cd", spotlight_words(term))).collect::<Vec<_>>().join(" || ")))
    }

    pub(crate) fn spotlight_expression(&self) -> String {
        let mut clauses = Vec::new();
        if !self.concepts.is_empty() && self.concepts.iter().all(|concept| concept.scope == FileSearchConceptScope::Directory) {
            return String::new();
        }
        if let Some(name) = &self.exact_filename { clauses.push(format!("kMDItemFSName == \"{}\"cd", spotlight_escape(name))); }
        if !self.filename_groups.is_empty() {
            clauses.push(format!("({})", self.filename_groups.iter().map(|group| format!("({})", group.iter().map(|word|
                format!("kMDItemFSName == \"*{}*\"cd", spotlight_escape(word))).collect::<Vec<_>>().join(" && "))).collect::<Vec<_>>().join(" || ")));
        }
        if !self.concepts.is_empty() {
            // Parent-only matches are gathered separately by directory discovery. This branch
            // is a necessary superset for candidates with at least one concept in their name.
            let terms: Vec<_> = self.concepts.iter().filter(|concept| concept.scope != FileSearchConceptScope::Directory)
                .flat_map(|concept| concept.terms.iter()).collect();
            if !terms.is_empty() {
                clauses.push(format!("({})", terms.iter().map(|term| format!("kMDItemFSName == \"*{}*\"cd", spotlight_words(term)))
                    .collect::<Vec<_>>().join(" || ")));
            }
        }
        if !self.extensions.is_empty() {
            clauses.push(format!("({})", self.extensions.iter().map(|extension| format!("kMDItemFSName == \"*.{}\"cd", spotlight_escape(extension))).collect::<Vec<_>>().join(" || ")));
        }
        match self.item_type {
            crate::FileSearchItemType::File => clauses.push("kMDItemContentTypeTree != \"public.folder\"".into()),
            crate::FileSearchItemType::Folder => clauses.push("kMDItemContentTypeTree == \"public.folder\"".into()),
            _ => {},
        }
        // Spotlight dates use seconds since the Cocoa epoch (2001-01-01).
        if let Some(after) = self.modified_after { clauses.push(format!("kMDItemFSContentChangeDate >= $time.absolute({})", after as i128 - 978307200)); }
        if let Some(before) = self.modified_before { clauses.push(format!("kMDItemFSContentChangeDate < $time.absolute({})", before as i128 - 978307200)); }
        // Spotlight's indexed compound predicates can miss a file whose retrieved attributes
        // satisfy the limits. With an existing recall anchor, filter those actual values locally.
        if !self.has_index_anchor() {
            for (attribute, after, before) in [("kMDItemDateAdded", self.added_after, self.added_before),
                ("kMDItemFSCreationDate", self.created_after, self.created_before)] {
                if let Some(after) = after { clauses.push(format!("{attribute} >= $time.absolute({})", after as i128 - 978307200)); }
                if let Some(before) = before { clauses.push(format!("{attribute} < $time.absolute({})", before as i128 - 978307200)); }
            }
            if let Some(min) = self.size_min { clauses.push(format!("kMDItemFSSize >= {min}")); }
            if let Some(max) = self.size_max { clauses.push(format!("kMDItemFSSize <= {max}")); }
            if !self.source_terms.is_empty() {
                clauses.push(format!("({})", self.source_terms.iter().map(|term| format!("kMDItemWhereFroms == \"*{}*\"cd", spotlight_escape(term))).collect::<Vec<_>>().join(" || ")));
            }
        }
        // A directory-scoped browse still needs a predicate; never use a filename wildcard.
        if clauses.is_empty() { clauses.push("kMDItemContentTypeTree == \"public.item\"".into()); }
        clauses.join(" && ")
    }
}

pub(crate) fn specific(term: &str) -> bool {
    let term = term.trim();
    if term.is_ascii() { term.chars().count() >= 3 } else { term.chars().count() >= 2 }
}

/// A leading-style date such as 2026-10-09 or 20261009 in a filename, at UTC midnight.
fn filename_date(name: &str) -> Option<i64> {
    static PATTERN: std::sync::OnceLock<Regex> = std::sync::OnceLock::new();
    let pattern = PATTERN.get_or_init(|| Regex::new(r"(20\d{2})[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12]\d|3[01])").expect("valid date pattern"));
    let captures = pattern.captures(name)?;
    let (year, month, day): (i64, i64, i64) = (captures[1].parse().ok()?, captures[2].parse().ok()?, captures[3].parse().ok()?);
    // Days from civil date (proleptic Gregorian), see Howard Hinnant's algorithm.
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some((era * 146097 + doe - 719468) * 86400)
}

/// A multi-word term matches its words in order with any separator (file search → ai-file-search), as the local matcher does.
fn spotlight_words(term: &str) -> String {
    term.split_whitespace().map(spotlight_escape).collect::<Vec<_>>().join("*")
}

pub(crate) fn han_word(word: &str) -> bool {
    static HAN: std::sync::LazyLock<Regex> = std::sync::LazyLock::new(|| Regex::new(r"^\p{Han}+$").unwrap());
    !word.is_ascii() && HAN.is_match(word)
}

fn spotlight_escape(value: &str) -> String {
    value.replace('\\', "\\\\").replace('"', "\\\"").replace('*', "\\*").replace('?', "\\?")
}

#[derive(Clone)]
struct Rule {
    folder: Option<String>,
    filename: Option<Regex>,
    level: PriorityLevel,
}

#[derive(Clone)]
pub(crate) struct FileConfig {
    pub filters: Vec<SearchFilter>,
    rules: Vec<Rule>,
    pub(crate) home_path: String,
    pub index_fingerprint: String,
}

fn invalid(message: impl ToString) -> SearchError {
    SearchError::Configuration { message: message.to_string() }
}

impl FileConfig {
    pub fn empty() -> Self { Self { filters: Vec::new(), rules: Vec::new(), home_path: String::new(), index_fingerprint: String::new() } }

    pub fn new(config: &SearchConfig) -> Result<Self, SearchError> {
        let home_path = normalize_path(&config.home_path).ok_or_else(|| invalid("个人目录必须为绝对路径"))?;
        let mut keywords = HashSet::new();
        let mut filters = config.filters.clone();
        for filter in &mut filters {
            if filter.keyword.is_empty() || filter.keyword.chars().any(|c| c.is_whitespace() || matches!(c, ':' | '：' | '/' | '\\')) {
                return Err(invalid("过滤器关键字不能为空或包含分隔符"));
            }
            if !keywords.insert(filter.keyword.to_lowercase()) { return Err(invalid(format!("过滤器关键字重复：{}", filter.keyword))); }
            for folder in &mut filter.search_in_folders {
                *folder = normalize_path(folder).ok_or_else(|| invalid("过滤器搜索目录必须为绝对路径"))?;
            }
        }
        let mut rules = Vec::new();
        for rule in &config.priority_rules {
            if rule.folder.is_some() == rule.filename_regex.is_some() { return Err(invalid("优先级规则需要且只能指定文件夹或文件名正则")); }
            let folder = rule.folder.as_ref().map(|folder| normalize_path(folder).ok_or_else(|| invalid("优先级文件夹必须为绝对路径"))).transpose()?;
            let filename = rule.filename_regex.as_ref().map(|pattern| Regex::new(pattern).map_err(|error| invalid(format!("文件名正则无效：{error}")))).transpose()?;
            rules.push(Rule { folder, filename, level: rule.level });
        }
        let index_fingerprint = format!("{home_path:?}\n{:?}", config.priority_rules);
        let prepared = Self { filters, rules, home_path, index_fingerprint };
        for filter in &prepared.filters {
            prepared.expand(&format!("{}:", filter.keyword))?;
        }
        Ok(prepared)
    }

    fn expand(&self, query: &str) -> Result<ParsedQuery, SearchError> {
        fn extras(config: &FileConfig, keyword: &str, active: &mut HashSet<String>, output: &mut Vec<String>) -> Result<(), SearchError> {
            let Some(filter) = config.filters.iter().find(|filter| filter.keyword.eq_ignore_ascii_case(keyword)) else { return Ok(()); };
            let key = filter.keyword.to_lowercase();
            if !active.insert(key.clone()) { return Err(invalid(format!("过滤器附加查询循环引用：{}", filter.keyword))); }
            for nested in crate::query::parse_with_filters(&filter.extra_query, &config.filters).filters { extras(config, &nested, active, output)?; }
            if !filter.extra_query.is_empty() { output.push(filter.extra_query.clone()); }
            active.remove(&key);
            Ok(())
        }
        let original = crate::query::parse_with_filters(query, &self.filters);
        let mut prefixes = Vec::new();
        for keyword in &original.filters { extras(self, keyword, &mut HashSet::new(), &mut prefixes)?; }
        prefixes.push(query.to_owned());
        if prefixes.len() == 1 { return Ok(original); }
        let mut parsed = crate::query::parse_with_filters(&prefixes.join(" "), &self.filters);
        parsed.skip_apps = original.skip_apps;
        parsed.allow_final_pinyin_prefix = original.allow_final_pinyin_prefix;
        Ok(parsed)
    }

    pub fn prepare(&self, query: &str) -> ParsedQuery {
        // Cyclic configuration was rejected before becoming active.
        self.expand(query).expect("validated filter configuration")
    }

    /// Legacy windows browse by date or extension category. Structured requests have already
    /// validated that an unrestricted volume recall has a name, extension, or date condition.
    pub fn browses(&self, query: &ParsedQuery, options: Option<&crate::FileSearchOptions>) -> bool {
        query.has_anchor() || options.is_some_and(|options| options.criteria.is_some()
            || self.sidebar_queries(options).iter().any(|q| self.browses(q, None) || !q.filename_words.is_empty()))
            || options.and_then(|options| options.modified_within_days).is_some() || query.filters.iter().any(|keyword| self.filters.iter()
            .any(|filter| filter.keyword.eq_ignore_ascii_case(keyword) && (!filter.extensions.is_empty() || filter.modified_within_days.is_some())))
    }

    pub fn sidebar_queries(&self, options: &crate::FileSearchOptions) -> Vec<ParsedQuery> {
        self.filters.iter().filter(|f| options.filter_keywords.contains(&f.keyword))
            .map(|f| self.prepare(&format!("{}:", f.keyword))).collect()
    }

    pub fn matches_filter(&self, candidate: &Candidate, query: &ParsedQuery, now: i64) -> bool {
        self.matches_constraints(candidate, query, now) &&
            (query.filename_words.is_empty() || keyword_matches(&candidate.name, &query.filename_words.join(" ")))
    }

    /// Recall uses the expanded filters; the engine still applies every condition to results.
    /// Only `browse` contexts recall by conditions alone, without a name word.
    pub fn spotlight_query(&self, query: &ParsedQuery, options: Option<&crate::FileSearchOptions>, browse: bool) -> Option<String> {
        if let Some(criteria) = options.and_then(|options| options.criteria.as_ref()) { return Some(criteria.spotlight_expression()); }
        let mut clauses = Vec::new();
        let mut characters = HashSet::new();
        for word in query.filename_words.iter().filter(|word| word.chars().count() >= 2) {
            if han_word(word) {
                // Spotlight does not reliably match internal wildcards. Require
                // each character here, then verify order and repetitions locally.
                for c in word.chars().filter(|c| characters.insert(*c)) {
                    clauses.push(format!("kMDItemFSName == \"*{c}*\"cd"));
                }
            } else {
                clauses.push(format!("kMDItemFSName == \"*{}*\"cd", spotlight_escape(word)));
            }
        }
        for phrase in &query.phrases {
            clauses.push(format!("kMDItemFSName == \"*{}*\"cd", spotlight_escape(phrase)));
        }
        if !query.extensions.is_empty() {
            clauses.push(format!("({})", query.extensions.iter().map(|ext|
                format!("kMDItemFSName == \"*.{}\"cd", spotlight_escape(ext))).collect::<Vec<_>>().join(" || ")));
        }
        if let Some(time) = query.modified_after { clauses.push(format!("kMDItemFSContentChangeDate >= $time.absolute({})", i128::from(time) - 978307200)); }
        if let Some(time) = query.modified_before { clauses.push(format!("kMDItemFSContentChangeDate < $time.absolute({})", i128::from(time) - 978307200)); }
        if let Some(size) = query.size_min { clauses.push(format!("kMDItemFSSize >= {size}")); }
        if let Some(size) = query.size_max { clauses.push(format!("kMDItemFSSize <= {size}")); }
        let mut days = None;
        if clauses.is_empty() {
            if !(browse && self.browses(query, options)) { return None; }
            if let Some(options) = options {
                days = options.modified_within_days;
                if days.is_none() && query.filters.is_empty() {
                    let branches = self.sidebar_queries(options).into_iter().filter_map(|q|
                        self.spotlight_query(&q, None, true).map(|s| format!("({s})"))).collect::<Vec<_>>();
                    if !branches.is_empty() { return Some(branches.join(" || ")); }
                }
            }
        }
        for keyword in &query.filters {
            let filter = self.filters.iter().find(|filter| filter.keyword.eq_ignore_ascii_case(keyword))?;
            match (filter.search_for_files, filter.search_for_folders) {
                (false, false) => return None,
                (false, true) => clauses.push("kMDItemContentTypeTree == \"public.folder\"".into()),
                (true, false) => clauses.push("kMDItemContentTypeTree != \"public.folder\"".into()),
                _ => {},
            }
            if !filter.extensions.is_empty() {
                clauses.push(format!("({})", filter.extensions.iter().map(|extension|
                    format!("kMDItemFSName == \"*.{}\"cd", spotlight_escape(extension.trim_start_matches('.')))).collect::<Vec<_>>().join(" || ")));
            }
            // kMDItemPath is not reliably queryable. Keep the existing volume scope and
            // enforce configured directories in matched_source after complete recall.
            if let Some(limit) = filter.modified_within_days { days = Some(days.map_or(limit, |days| days.min(limit))); }
        }
        if let Some(days) = days { clauses.push(format!("kMDItemFSContentChangeDate >= $time.now(-{})", u64::from(days) * 86400)); }
        (!clauses.is_empty()).then(|| clauses.join(" && "))
    }

    pub fn explicitly_includes_uncommon(&self, candidate: &Candidate, criteria: &crate::FileSearchCriteria) -> bool {
        // A whole-home/volume scope is broad recall, not a request to expose noisy subtrees.
        criteria.directories.iter().chain(&criteria.preferred_directories).any(|root|
            within(&candidate.path, root) && root != "/" && (self.home_path.is_empty() || !within(&self.home_path, root)))
    }

    pub fn priority(&self, candidate: &Candidate) -> PriorityLevel { self.priority_with_hidden(candidate, false) }

    pub(crate) fn priority_with_hidden(&self, candidate: &Candidate, hidden: bool) -> PriorityLevel {
        if let Some(level) = self.rule_priority(&candidate.path, &candidate.name) { return level; }
        let noisy = hidden || candidate.path.split('/').any(|part| part == "node_modules" || part.starts_with('.'))
            || (!self.home_path.is_empty() && candidate.path.strip_prefix(&self.home_path).is_some_and(|rest| within(rest, "/Library")));
        if noisy { PriorityLevel::Low } else { PriorityLevel::Normal }
    }

    // Directory traversal only needs explicit exclusions, not a candidate or a default search priority.
    pub(crate) fn rule_priority(&self, path: &str, name: &str) -> Option<PriorityLevel> {
        let mut level = None;
        let mut specificity = 0;
        for rule in &self.rules {
            if let Some(folder) = &rule.folder {
                if folder.len() >= specificity && within(path, folder) {
                    specificity = folder.len();
                    level = Some(rule.level);
                }
            } else if rule.filename.as_ref().is_some_and(|regex| regex.is_match(name)) {
                level = Some(rule.level);
            }
        }
        level
    }

    pub fn matches_constraints(&self, candidate: &Candidate, query: &ParsedQuery, now: i64) -> bool {
        if !query.accepts_name(&candidate.name, candidate.is_folder)
            || !query.accepts_metadata(candidate.modified_at, candidate.size_bytes, candidate.is_folder) { return false; }
        for keyword in &query.filters {
            let Some(filter) = self.filters.iter().find(|filter| filter.keyword.eq_ignore_ascii_case(keyword)) else { return false; };
            if (candidate.is_folder && !filter.search_for_folders) || (!candidate.is_folder && !filter.search_for_files) { return false; }
            if !filter.extensions.is_empty() {
                let extension = Path::new(&candidate.name).extension().and_then(|s| s.to_str()).unwrap_or("");
                if candidate.is_folder || !filter.extensions.iter().any(|allowed| allowed.trim_start_matches('.').eq_ignore_ascii_case(extension)) { return false; }
            }
            if !filter.search_in_folders.is_empty() && !filter.search_in_folders.iter().any(|folder| within(&candidate.path, folder)) { return false; }
            if let Some(days) = filter.modified_within_days {
                if !candidate.modified_at.is_some_and(|time| time >= now.saturating_sub(i64::from(days) * 86400)) { return false; }
            }
        }
        if query.path_groups.is_empty() { return true; }
        let parent = Path::new(&candidate.path).parent().and_then(|parent| parent.to_str()).unwrap_or("/");
        let components: Vec<_> = parent.split('/').filter(|part| !part.is_empty()).collect();
        for group in &query.path_groups {
            let mut next = 0;
            for fragment in group {
                let found = components.iter().enumerate().skip(next).find(|(_, component)| keyword_matches(component, fragment));
                let Some((index, _)) = found else { return false; };
                next = index + 1;
            }
        }
        true
    }

    pub fn matched(&self, candidate: &Candidate, matcher: &IndexedNameMatcher, now: i64, hide_low: bool,
        previously_selected: bool, indexed: Option<&IndexedMatch>) -> Option<(FileOrder, Match)> {
        let mut order = self.file_order(candidate, matcher.query, now, hide_low, indexed)?;
        let matched = match indexed {
            Some(indexed) => indexed.clone(),
            None => matcher.matched(&candidate.name, false, ||
                previously_selected || candidate.use_count > 0 || candidate.last_used_at.is_some())?,
        };
        order.supplemental = std::cmp::Reverse(matched.supplemental);
        Some((order, matched.filename))
    }

    pub fn file_order(&self, candidate: &Candidate, query: &ParsedQuery, now: i64, hide_low: bool, indexed: Option<&IndexedMatch>) -> Option<FileOrder> {
        let priority = self.priority_with_hidden(candidate, indexed.is_some_and(|matched| matched.hidden));
        if matches!(priority, PriorityLevel::Ignore | PriorityLevel::NoIndex) || (hide_low && priority == PriorityLevel::Low) { return None; }
        if !self.matches_constraints(candidate, query, now) { return None; }
        let proximity = query.filters.iter().filter_map(|key|
            self.filters.iter().find(|filter| filter.keyword.eq_ignore_ascii_case(key)))
            .flat_map(|filter| &filter.search_in_folders)
            .filter(|root| within(&candidate.path, root))
            .map(|root| {
                let relative = candidate.path[root.len()..].trim_start_matches('/');
                10 - relative.bytes().filter(|&b| b == b'/').take(9).count() as u8
            }).max().unwrap_or(0);
        Some(FileOrder { supplemental: std::cmp::Reverse(indexed.is_some_and(|matched| matched.supplemental)), direct: proximity == 10, priority: match priority {
            PriorityLevel::Low => -1, PriorityLevel::High => 1, _ => 0,
        }, proximity })
    }
}

#[derive(Clone)]
pub(crate) struct IndexedMatch {
    pub filename: Match,
    hidden: bool,
    supplemental: bool,
}

pub(crate) struct IndexedNameMatcher<'a> {
    query: &'a ParsedQuery,
    terms: Vec<(PreparedFuzzy, Option<&'a str>)>,
}

impl<'a> IndexedNameMatcher<'a> {
    pub fn new(query: &'a ParsedQuery) -> Self {
        Self { query, terms: query.filename_words.iter().enumerate().map(|(index, word)| {
            let term = PreparedFuzzy::new(word, query.allow_final_pinyin_prefix && index + 1 == query.filename_words.len());
            (term, han_word(word).then_some(word.as_str()))
        }).collect() }
    }

    pub fn matched(&self, name: &str, hidden: bool, mut previously_selected: impl FnMut() -> bool) -> Option<IndexedMatch> {
        let mut score = 0i32;
        let mut positions = Vec::new();
        let mut supplemental = false;
        for (term, han) in &self.terms {
            if let Some(word) = han {
                if name.is_ascii() { return None; }
                if !name.contains(word) {
                    // Only literal Han characters may skip intervening text.
                    // Greedy positions preserve original character offsets.
                    let mut chars = name.chars().enumerate();
                    for c in word.chars() {
                        positions.push(chars.find(|(_, ch)| *ch == c)?.0 as u32);
                    }
                    supplemental = true;
                    continue;
                }
            } else if !term.matches_contiguous(name) && !previously_selected() { return None; }
            let matched = term.matched(name)?;
            score = score.saturating_add(matched.score);
            positions.extend(matched.positions);
        }
        positions.sort_unstable(); positions.dedup();
        Some(IndexedMatch { filename: Match { score: score.max(1), positions }, hidden, supplemental })
    }
}

// A direct child of a scoped folder wins first. Among descendants the configured
// priority precedes relative depth. Unscoped searches have no absolute depth penalty.
#[derive(Clone, Copy, Default, Eq, PartialEq, Ord, PartialOrd)]
pub(crate) struct FileOrder {
    pub supplemental: std::cmp::Reverse<bool>,
    direct: bool,
    pub priority: i8,
    proximity: u8,
}

// Structured AI searches combine semantic evidence with local activity. Ordinary
// file searches compare these signals separately and never add days to name scores.
pub(crate) fn structured_score(candidate: &Candidate, priority: i8, score: i32, opened: Option<u64>, now: i64) -> i32 {
    let usage = |time: i64| {
        let days = now.saturating_sub(time).max(0) / 86400;
        (RECENT_USE_DAYS - days).max(0) as i32 * RECENT_USE_DAILY_BOOST
    };
    let priority_score = match priority { 1 => HIGH_PRIORITY_BOOST, -1 => -LOW_PRIORITY_PENALTY, _ => 0 };
    score.saturating_add(priority_score)
        .saturating_add(candidate.last_used_at.map(usage).unwrap_or(0))
        .saturating_sub(candidate.path.matches('/').count().saturating_sub(1) as i32 * PATH_DEPTH_PENALTY)
        .saturating_add(opened.map(|time| usage((time / 1_000_000_000) as i64)).unwrap_or(0))
}

pub(crate) fn file_item(candidate: &Candidate, positions: Vec<u32>) -> SearchItem {
    let kind = if candidate.is_folder { SearchItemKind::Folder } else { SearchItemKind::File };
    SearchItem {
        kind: kind.clone(), id: candidate.path.clone(), title: candidate.name.clone(), subtitle: candidate.path.clone(), target: candidate.path.clone(),
        keyword: None, parameters: None, highlight_positions: positions, hotkey: None,
        history_key: HistoryKey { kind, id: candidate.path.clone() },
    }
}

pub(crate) fn merge_candidate(existing: &mut Candidate, incoming: Candidate) {
    existing.modified_at = existing.modified_at.max(incoming.modified_at);
    existing.added_at = incoming.added_at.or(existing.added_at);
    existing.created_at = incoming.created_at.or(existing.created_at);
    existing.size_bytes = incoming.size_bytes.or(existing.size_bytes);
    if !incoming.where_froms.is_empty() { existing.where_froms = incoming.where_froms; }
    existing.last_used_at = existing.last_used_at.max(incoming.last_used_at);
    existing.use_count = existing.use_count.max(incoming.use_count);
    existing.is_folder = incoming.is_folder;
    existing.name = incoming.name;
    for content_type in incoming.content_types {
        if !existing.content_types.contains(&content_type) { existing.content_types.push(content_type); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PriorityRule;

    fn candidate(path: &str, name: &str) -> Candidate {
        Candidate { path: path.into(), name: name.into(), is_folder: false, content_types: vec!["public.text".into()], modified_at: Some(1000), last_used_at: None, use_count: 0 , ..Default::default() }
    }

    // Moving filter expansion into Spotlight must not drop path order or filename conjunctions.
    #[test]
    fn filter_extra_query_and_path_groups_constrain_the_same_file() {
        let config = FileConfig::new(&SearchConfig {
            keywords: Vec::new(), priority_rules: Vec::new(), home_path: "/Users/test".into(),
            filters: vec![SearchFilter { keyword: "doc".into(), title: "文档".into(), search_for_files: true, search_for_folders: false,
                extensions: vec!["md".into()], search_in_folders: vec!["/Users/test/proj".into()], extra_query: "final".into(), modified_within_days: Some(1) }],
        }).unwrap();
        let query = config.prepare("doc: proj/src 报告");
        let matcher = IndexedNameMatcher::new(&query);
        let accepted = config.matched(&candidate("/Users/test/proj/src/final-报告.md", "final-报告.md"), &matcher, 1000, false, false, None);
        assert_eq!(accepted.map(|(_, matched)| matched.positions), Some(vec![0, 1, 2, 3, 4, 6, 7]));
        assert!(config.matched(&candidate("/Users/test/src/proj/final-报告.md", "final-报告.md"), &matcher, 1000, false, false, None).is_none());
        assert!(config.matched(&candidate("/Users/test/proj/src/final-报告.png", "final-报告.png"), &matcher, 1000, false, false, None).is_none());
    }

    #[test]
    fn a_broad_priority_cannot_reveal_an_ignored_subfolder() {
        let config = FileConfig::new(&SearchConfig { keywords: vec![], filters: vec![], home_path: "/Users/test".into(),
            priority_rules: vec![
                PriorityRule { folder: Some("/work/private".into()), filename_regex: None, level: PriorityLevel::Ignore },
                PriorityRule { folder: Some("/work".into()), filename_regex: None, level: PriorityLevel::High },
            ] }).unwrap();
        assert_eq!(config.priority(&candidate("/work/private/report.md", "report.md")), PriorityLevel::Ignore);
    }

    // A noise-filter rewrite must not reinterpret configured filename regexes as path regexes.
    #[test]
    fn filename_priority_ignores_matching_parent_names() {
        let config = FileConfig::new(&SearchConfig {
            keywords: Vec::new(), filters: Vec::new(), home_path: "/Users/test".into(),
            priority_rules: vec![PriorityRule { folder: None, filename_regex: Some("secret".into()), level: PriorityLevel::Ignore }],
        }).unwrap();
        assert_eq!(config.priority(&candidate("/Users/test/secret/report.md", "report.md")), PriorityLevel::Normal);
        assert_eq!(config.priority(&candidate("/Users/test/secret.md", "secret.md")), PriorityLevel::Ignore);
    }
}
