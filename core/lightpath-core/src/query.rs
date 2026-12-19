use std::time::{SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ParsedQuery {
    pub filename_words: Vec<String>,
    pub path_groups: Vec<Vec<String>>,
    pub filters: Vec<String>,
    pub skip_apps: bool,
    pub allow_final_pinyin_prefix: bool,
    pub phrases: Vec<String>,
    pub excluded_words: Vec<String>,
    pub excluded_phrases: Vec<String>,
    pub extensions: Vec<String>,
    pub excluded_extensions: Vec<String>,
    pub modified_after: Option<i64>,
    pub modified_before: Option<i64>,
    pub size_min: Option<u64>,
    pub size_max: Option<u64>,
}

impl ParsedQuery {
    pub fn needs_size(&self) -> bool { self.size_min.is_some() || self.size_max.is_some() }

    fn has_name_conditions(&self) -> bool {
        !self.phrases.is_empty() || !self.excluded_words.is_empty() || !self.excluded_phrases.is_empty()
            || !self.extensions.is_empty() || !self.excluded_extensions.is_empty()
    }

    // An exclusion narrows existing results. On its own it would recall almost the entire volume.
    pub fn has_anchor(&self) -> bool {
        !self.phrases.is_empty() || !self.extensions.is_empty() || self.modified_after.is_some() || self.modified_before.is_some() || self.needs_size()
    }

    pub fn accepts_name(&self, name: &str, is_folder: bool) -> bool {
        if !self.has_name_conditions() { return true; }
        let name = name.to_lowercase();
        let has_extension = |ext: &String| !is_folder && name.strip_suffix(ext).is_some_and(|stem| stem.ends_with('.'));
        (self.extensions.is_empty() || self.extensions.iter().any(has_extension))
            && !self.excluded_extensions.iter().any(has_extension)
            && self.phrases.iter().all(|part| name.contains(part))
            && !self.excluded_phrases.iter().any(|part| name.contains(part))
            && !self.excluded_words.iter().any(|word| {
                if name.is_ascii() && word.is_ascii() { name.contains(word) }
                else { crate::matcher::keyword_matches(&name, &format!("{word} ")) }
            })
    }

    pub fn accepts_metadata(&self, modified: Option<i64>, size: Option<u64>, is_folder: bool) -> bool {
        self.modified_after.is_none_or(|after| modified.is_some_and(|t| t >= after))
            && self.modified_before.is_none_or(|before| modified.is_some_and(|t| t < before))
            && (!self.needs_size() || (!is_folder && size.is_some_and(|n| {
                self.size_min.is_none_or(|min| n >= min) && self.size_max.is_none_or(|max| n <= max)
            })))
    }

    fn add_extensions(&mut self, value: &str, exclude: bool) {
        let target = if exclude { &mut self.excluded_extensions } else { &mut self.extensions };
        for part in value.split([';', ',']) {
            let ext = part.strip_prefix('.').unwrap_or(part);
            if ext.split('.').any(str::is_empty) || ext.contains(['/', '\\', '*', '?', ':', '：']) { continue; }
            target.push(ext.to_lowercase());
        }
    }
}

pub(crate) fn parse(query: &str) -> ParsedQuery { parse_with_filters(query, &[]) }

pub(crate) fn parse_with_filters(query: &str, filters: &[crate::SearchFilter]) -> ParsedQuery {
    let mut parsed = ParsedQuery {
        skip_apps: query.starts_with(' '),
        allow_final_pinyin_prefix: !query.ends_with([' ', '\t']),
        ..Default::default()
    };
    let mut rest = query;
    let mut last_path_has_leaf = false;
    while !rest.is_empty() {
        rest = rest.trim_start_matches([' ', '\t']);
        let exclude = rest.starts_with('-');
        if let Some(quoted) = rest.strip_prefix(if exclude { "-\"" } else { "\"" }) {
            let (phrase, after) = quoted.split_once('"').unwrap_or((quoted, ""));
            if !phrase.is_empty() {
                let target = if exclude { &mut parsed.excluded_phrases } else { &mut parsed.phrases };
                target.push(phrase.nfc().collect::<String>().to_lowercase());
            }
            rest = after;
            continue;
        }
        let end = rest.find([' ', '\t', '"']).unwrap_or(rest.len());
        let (mut word, after) = rest.split_at(end);
        rest = after;
        while let Some((key, value)) = word.split_once([':', '：']) {
            // An existing custom keyword keeps its configured scope, including a pre-v7 "ext:".
            if filters.iter().any(|f| f.keyword.eq_ignore_ascii_case(key)) {
                parsed.filters.push(key.to_lowercase());
                word = value;
                continue;
            }
            match key.to_ascii_lowercase().as_str() {
                "ext" | "-ext" => parsed.add_extensions(value, key.starts_with('-')),
                "date" => intersect(&mut parsed.modified_after, &mut parsed.modified_before, date_range(&value.to_ascii_lowercase())),
                "size" => intersect(&mut parsed.size_min, &mut parsed.size_max, size_range(&value.to_ascii_lowercase())),
                "-size" | "-date" => {},
                _ => {
                    if !key.is_empty() { parsed.filters.push(key.to_lowercase()); }
                    word = value;
                    continue;
                }
            }
            word = "";
        }
        if word.is_empty() { continue; }
        if let Some(ext) = word.strip_prefix("*.") { parsed.add_extensions(ext, false); }
        else if let Some(ext) = word.strip_prefix("-*.") { parsed.add_extensions(ext, true); }
        else if let Some(excluded) = word.strip_prefix('-').filter(|s| !s.is_empty()) {
            parsed.excluded_words.push(excluded.to_lowercase());
        } else if word.contains(['/', '\\']) {
            let parts: Vec<_> = word.split(['/', '\\']).filter(|s| !s.is_empty()).map(str::to_owned).collect();
            if !parts.is_empty() {
                parsed.path_groups.push(parts);
                last_path_has_leaf = !word.ends_with(['/', '\\']);
            }
        } else {
            parsed.filename_words.push(word.to_owned());
        }
    }
    // "proj/src 报告" scopes an independent name, while "proj/src/报告" supplies its own name.
    if last_path_has_leaf && parsed.filename_words.is_empty() && parsed.phrases.is_empty() {
        let group = parsed.path_groups.last_mut().unwrap();
        parsed.filename_words.push(group.pop().unwrap());
        if group.is_empty() { parsed.path_groups.pop(); }
    }
    parsed
}

type Bounds<T> = (Option<T>, Option<T>);

fn intersect<T: Ord + Copy>(min: &mut Option<T>, max: &mut Option<T>, bounds: Option<Bounds<T>>) {
    let Some((lower, upper)) = bounds else { return; };
    *min = (*min).max(lower);
    if let Some(upper) = upper { *max = Some(max.map_or(upper, |old| old.min(upper))); }
}

fn comparison(value: &str) -> (&str, &str) {
    for operator in [">=", "<=", ">", "<"] {
        if let Some(rest) = value.strip_prefix(operator) { return (operator, rest); }
    }
    ("", value)
}

// Dates use a half-open interval, so the upper endpoint of a month includes its entire last day.
fn date_range(value: &str) -> Option<Bounds<i64>> {
    if matches!(value, "today" | "yesterday" | "week" | "month" | "year") {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs() as libc::time_t;
        let days = match value { "week" => 7, "month" => 30, "year" => 365, _ => 0 };
        if days > 0 { return Some((Some(now - days * 86400), None)); }
        let mut local: libc::tm = unsafe { std::mem::zeroed() };
        if unsafe { libc::localtime_r(&now, &mut local) }.is_null() { return None; }
        let today = midnight(local.tm_year, local.tm_mon, local.tm_mday).0;
        return if value == "today" { Some((Some(today), None)) }
            else { Some((Some(midnight(local.tm_year, local.tm_mon, local.tm_mday - 1).0), Some(today))) };
    }
    if let Some((start, end)) = value.split_once("..") {
        return Some((Some(calendar_period(start)?.0), Some(calendar_period(end)?.1)));
    }
    let (op, period) = comparison(value);
    let (start, end) = calendar_period(period)?;
    Some(match op {
        ">" => (Some(end), None),
        ">=" => (Some(start), None),
        "<" => (None, Some(start)),
        "<=" => (None, Some(end)),
        _ => (Some(start), Some(end)),
    })
}

// mktime normalizes month/year boundaries in the local timezone, including daylight saving changes.
fn midnight(year: i32, month: i32, day: i32) -> (i64, libc::tm) {
    let mut local: libc::tm = unsafe { std::mem::zeroed() };
    local.tm_year = year;
    local.tm_mon = month;
    local.tm_mday = day;
    local.tm_isdst = -1;
    (unsafe { libc::mktime(&mut local) }, local)
}

fn calendar_period(value: &str) -> Option<(i64, i64)> {
    let mut parts = value.split('-');
    let number = |s: &str, width| (s.len() == width && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse::<i32>().ok()).flatten();
    let year = number(parts.next()?, 4)? - 1900;
    let month = parts.next();
    let day = parts.next();
    if parts.next().is_some() || year == -1900 { return None; }
    let m = number(month.unwrap_or("01"), 2)? - 1;
    let d = number(day.unwrap_or("01"), 2)?;
    let (start, local) = midnight(year, m, d);
    if (local.tm_year, local.tm_mon, local.tm_mday) != (year, m, d) { return None; }
    let end = if day.is_some() { midnight(year, m, d + 1) }
        else if month.is_some() { midnight(year, m + 1, 1) }
        else { midnight(year + 1, 0, 1) };
    Some((start, end.0))
}

fn size_range(value: &str) -> Option<Bounds<u64>> {
    let empty = (Some(1), Some(0));
    if let Some((start, end)) = value.split_once("..") {
        return Some((Some(bytes(start)?.ceil() as u64), Some(bytes(end)?.floor() as u64)));
    }
    let (op, value) = comparison(value);
    let n = bytes(value)?;
    Some(match op {
        ">" => (Some(n.floor() as u64 + 1), None),
        "<" if n == 0.0 => empty,
        "<" => (None, Some(n.ceil() as u64 - 1)),
        "<=" => (None, Some(n.floor() as u64)),
        _ => (Some(n.ceil() as u64), None),
    })
}

fn bytes(value: &str) -> Option<f64> {
    let (number, unit) = value.split_at(value.find(|c: char| !c.is_ascii_digit() && c != '.').unwrap_or(value.len()));
    let factor = match unit {
        "b" => 1, "kb" => 1 << 10, "" | "mb" => 1 << 20, "gb" => 1 << 30, "tb" => 1u64 << 40, _ => return None,
    };
    let n = number.parse::<f64>().ok()? * factor as f64;
    (n < u64::MAX as f64).then_some(n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_phrases_and_exclusions_narrow_the_union_of_extensions() {
        let query = parse(r#"ext：pdf;.docx *.tar.gz "年度 报告" -草稿 -"旧 版本"#);
        assert!(query.accepts_name("年度 报告.TAR.GZ", false));
        assert!(query.accepts_name("年度 报告.docx", false));
        assert!(!query.accepts_name("年度 2026 报告.pdf", false));
        assert!(!query.accepts_name("年度 报告-旧 版本.pdf", false));
        assert!(!query.accepts_name("年度 报告草稿.pdf", false));
        assert!(!query.accepts_name("年度 报告.pdf.bak", false));
    }

    #[test]
    fn date_and_size_bounds_intersect_at_calendar_and_byte_boundaries() {
        let query = parse("date:2024-01..2024-03 date:>2024-02 size:>1.5kb size:1kb..2kb");
        // UTC noon on dates in the same month across all local time zones.
        let (feb27, mar15, apr2) = (Some(1_709_035_200), Some(1_710_504_000), Some(1_712_059_200));
        assert!(query.accepts_metadata(mar15, Some(2048), false));
        assert!(!query.accepts_metadata(mar15, Some(1536), false));
        assert!(!query.accepts_metadata(mar15, Some(2049), false));
        assert!(!query.accepts_metadata(feb27, Some(2048), false));
        assert!(!query.accepts_metadata(apr2, Some(2048), false));
    }

    // Spotlight query generation must not accidentally send path/filter tokens as filenames.
    #[test]
    fn separates_path_groups_filters_and_filename_words_without_losing_space_semantics() {
        assert_eq!(parse(" doc: proj/src main 报告 "), ParsedQuery {
            filename_words: vec!["main".into(), "报告".into()],
            path_groups: vec![vec!["proj".into(), "src".into()]],
            filters: vec!["doc".into()],
            skip_apps: true,
            allow_final_pinyin_prefix: false,
            ..Default::default()
        });
    }
}
