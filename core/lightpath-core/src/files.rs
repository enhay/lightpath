use crate::matcher::{fuzzy_match, keyword_matches, Match, PreparedFuzzy};
use crate::query::{parse, ParsedQuery};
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
    Some(format!("/{}", parts.join("/")).nfc().collect())
}

pub(crate) fn within(path: &str, folder: &str) -> bool {
    path == folder || folder == "/" || path.strip_prefix(folder).is_some_and(|suffix| suffix.starts_with('/'))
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
    home_path: String,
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
            if filter.keyword.is_empty() || filter.keyword.chars().any(|c| c.is_whitespace() || matches!(c, ':' | '/' | '\\')) {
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
        let index_fingerprint = format!("{:?}", config.priority_rules);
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
            for nested in parse(&filter.extra_query).filters { extras(config, &nested, active, output)?; }
            if !filter.extra_query.is_empty() { output.push(filter.extra_query.clone()); }
            active.remove(&key);
            Ok(())
        }
        let original = parse(query);
        let mut prefixes = Vec::new();
        for keyword in &original.filters { extras(self, keyword, &mut HashSet::new(), &mut prefixes)?; }
        prefixes.push(query.to_owned());
        let mut parsed = parse(&prefixes.join(" "));
        parsed.skip_apps = original.skip_apps;
        parsed.allow_final_pinyin_prefix = original.allow_final_pinyin_prefix;
        Ok(parsed)
    }

    pub fn prepare(&self, query: &str) -> ParsedQuery {
        // Cyclic configuration was rejected before becoming active.
        self.expand(query).expect("validated filter configuration")
    }

    /// Without name words, a file search window browses only by a date or by a category with
    /// extensions; all files or all folders on the volume are too many to recall.
    pub fn browses(&self, query: &ParsedQuery, options: Option<&crate::FileSearchOptions>) -> bool {
        options.and_then(|options| options.modified_within_days).is_some() || query.filters.iter().any(|keyword| self.filters.iter()
            .any(|filter| filter.keyword.eq_ignore_ascii_case(keyword) && (!filter.extensions.is_empty() || filter.modified_within_days.is_some())))
    }

    /// Recall uses the expanded filters; the engine still applies every condition to results.
    /// Only `browse` contexts recall by conditions alone, without a name word.
    pub fn spotlight_query(&self, query: &ParsedQuery, options: Option<&crate::FileSearchOptions>, browse: bool) -> Option<String> {
        fn escaped(value: &str) -> String {
            value.replace('\\', "\\\\").replace('"', "\\\"").replace('*', "\\*").replace('?', "\\?")
        }
        let mut clauses: Vec<String> = query.filename_words.iter().filter(|word| word.chars().count() >= 2)
            .map(|word| format!("kMDItemFSName == \"*{}*\"cd", escaped(word))).collect();
        if clauses.is_empty() && !(browse && self.browses(query, options)) { return None; }
        let mut days = options.and_then(|options| options.modified_within_days);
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
                    format!("kMDItemFSName == \"*.{}\"cd", escaped(extension.trim_start_matches('.')))).collect::<Vec<_>>().join(" || ")));
            }
            // kMDItemPath is not reliably queryable. Keep the existing volume scope and
            // enforce configured directories in matched_source after complete recall.
            if let Some(limit) = filter.modified_within_days { days = Some(days.map_or(limit, |days| days.min(limit))); }
        }
        if let Some(days) = days { clauses.push(format!("kMDItemFSContentChangeDate >= $time.now(-{})", u64::from(days) * 86400)); }
        Some(clauses.join(" && "))
    }

    pub fn priority(&self, candidate: &Candidate) -> PriorityLevel { self.priority_with_hidden(candidate, false) }

    fn priority_with_hidden(&self, candidate: &Candidate, hidden: bool) -> PriorityLevel {
        let noisy = hidden || candidate.path.split('/').any(|part| part == "node_modules" || part.starts_with('.'))
            || (!self.home_path.is_empty() && within(&candidate.path, &format!("{}/Library", self.home_path)));
        let mut level = if noisy { PriorityLevel::Low } else { PriorityLevel::Normal };
        for rule in &self.rules {
            if rule.folder.as_ref().is_some_and(|folder| within(&candidate.path, folder))
                || rule.filename.as_ref().is_some_and(|regex| regex.is_match(&candidate.name)) {
                level = rule.level;
            }
        }
        level
    }

    pub fn matched(&self, candidate: &Candidate, query: &ParsedQuery, now: i64, hide_low: bool) -> Option<FileMatch> {
        self.matched_source(candidate, query, now, hide_low, None)
    }

    pub fn matched_indexed(&self, candidate: &Candidate, query: &ParsedQuery, now: i64, hide_low: bool, indexed: &IndexedMatch) -> Option<FileMatch> {
        self.matched_source(candidate, query, now, hide_low, Some(indexed))
    }

    fn matched_source(&self, candidate: &Candidate, query: &ParsedQuery, now: i64, hide_low: bool, indexed: Option<&IndexedMatch>) -> Option<FileMatch> {
        let priority = self.priority_with_hidden(candidate, indexed.is_some_and(|matched| matched.hidden));
        if matches!(priority, PriorityLevel::Ignore | PriorityLevel::NoIndex) || (hide_low && priority == PriorityLevel::Low) { return None; }
        for keyword in &query.filters {
            let Some(filter) = self.filters.iter().find(|filter| filter.keyword.eq_ignore_ascii_case(keyword)) else { return None; };
            if (candidate.is_folder && !filter.search_for_folders) || (!candidate.is_folder && !filter.search_for_files) { return None; }
            if !filter.extensions.is_empty() {
                let extension = Path::new(&candidate.name).extension().and_then(|s| s.to_str()).unwrap_or("");
                if candidate.is_folder || !filter.extensions.iter().any(|allowed| allowed.trim_start_matches('.').eq_ignore_ascii_case(extension)) { return None; }
            }
            if !filter.search_in_folders.is_empty() && !filter.search_in_folders.iter().any(|folder| within(&candidate.path, folder)) { return None; }
            if let Some(days) = filter.modified_within_days {
                if !candidate.modified_at.is_some_and(|time| time >= now.saturating_sub(i64::from(days) * 86400)) { return None; }
            }
        }
        if indexed.is_none() {
            let mut filename_query = query.filename_words.join(" ");
            if !query.allow_final_pinyin_prefix { filename_query.push(' '); }
            if !keyword_matches(&candidate.name, &filename_query) { return None; }
        }
        let parent = Path::new(&candidate.path).parent().and_then(|parent| parent.to_str()).unwrap_or("/");
        let components: Vec<_> = parent.split('/').filter(|part| !part.is_empty()).collect();
        for group in &query.path_groups {
            let mut next = 0;
            for fragment in group {
                let found = components.iter().enumerate().skip(next).find(|(_, component)| keyword_matches(component, fragment));
                let Some((index, _)) = found else { return None; };
                next = index + 1;
            }
        }
        let (match_score, positions) = if let Some(indexed) = indexed {
            (indexed.filename.score, indexed.filename.positions.clone())
        } else {
            let mut score = 0i32;
            let mut positions = Vec::new();
            for term in &query.filename_words {
                if let Some(matched) = fuzzy_match(&candidate.name, term) {
                    score = score.saturating_add(matched.score);
                    positions.extend(matched.positions);
                }
            }
            positions.sort_unstable(); positions.dedup();
            (score.max(1), positions)
        };
        let usage = candidate.last_used_at.map(|time| {
            let days = now.saturating_sub(time).max(0) / 86400;
            (RECENT_USE_DAYS - days).max(0) as i32 * RECENT_USE_DAILY_BOOST
        }).unwrap_or(0);
        let priority_score = match priority { PriorityLevel::High => HIGH_PRIORITY_BOOST, PriorityLevel::Low => -LOW_PRIORITY_PENALTY, _ => 0 };
        let engine_score = match_score.saturating_add(priority_score).saturating_add(usage).saturating_sub(components.len() as i32 * PATH_DEPTH_PENALTY);
        Some(FileMatch { match_score, engine_score, positions, low: priority == PriorityLevel::Low })
    }
}

#[derive(Clone)]
pub(crate) struct IndexedMatch {
    pub filename: Match,
    pub hidden: bool,
}

pub(crate) struct IndexedNameMatcher { terms: Vec<PreparedFuzzy> }

impl IndexedNameMatcher {
    pub fn new(query: &ParsedQuery) -> Self {
        Self { terms: query.filename_words.iter().enumerate().map(|(index, word)| {
            PreparedFuzzy::new(word, query.allow_final_pinyin_prefix && index + 1 == query.filename_words.len())
        }).collect() }
    }

    pub fn matched(&self, name: &str) -> Option<Match> {
        let mut score = 0i32;
        let mut positions = Vec::new();
        for term in &self.terms {
            let matched = term.matched(name)?;
            score = score.saturating_add(matched.score);
            positions.extend(matched.positions);
        }
        positions.sort_unstable(); positions.dedup();
        Some(Match { score: score.max(1), positions })
    }
}

pub(crate) struct FileMatch {
    pub match_score: i32,
    pub engine_score: i32,
    pub positions: Vec<u32>,
    pub low: bool,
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
        Candidate { path: path.into(), name: name.into(), is_folder: false, content_types: vec!["public.text".into()], modified_at: Some(1000), last_used_at: None, use_count: 0 }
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
        let accepted = config.matched(&candidate("/Users/test/proj/src/final-报告.md", "final-报告.md"), &query, 1000, false);
        assert_eq!(accepted.map(|matched| matched.positions), Some(vec![0, 1, 2, 3, 4, 6, 7]));
        assert!(config.matched(&candidate("/Users/test/src/proj/final-报告.md", "final-报告.md"), &query, 1000, false).is_none());
        assert!(config.matched(&candidate("/Users/test/proj/src/final-报告.png", "final-报告.png"), &query, 1000, false).is_none());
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
