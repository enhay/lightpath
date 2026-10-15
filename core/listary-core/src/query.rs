#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ParsedQuery {
    pub filename_words: Vec<String>,
    pub path_groups: Vec<Vec<String>>,
    pub filters: Vec<String>,
    pub skip_apps: bool,
    pub allow_final_pinyin_prefix: bool,
}

pub(crate) fn parse(query: &str) -> ParsedQuery {
    let mut parsed = ParsedQuery {
        filename_words: Vec::new(),
        path_groups: Vec::new(),
        filters: Vec::new(),
        skip_apps: query.starts_with(' '),
        allow_final_pinyin_prefix: !query.ends_with([' ', '\t']),
    };
    for chunk in query.split([' ', '\t']).filter(|s| !s.is_empty()) {
        let mut remainder = chunk;
        while let Some((filter, after)) = remainder.split_once(':') {
            if !filter.is_empty() {
                parsed.filters.push(filter.to_lowercase());
            }
            remainder = after;
        }
        let parts: Vec<String> = remainder.split(['/', '\\']).filter(|s| !s.is_empty()).map(str::to_owned).collect();
        if remainder.contains(['/', '\\']) {
            if !parts.is_empty() {
                parsed.path_groups.push(parts);
            }
        } else {
            parsed.filename_words.extend(parts);
        }
    }
    parsed
}

#[cfg(test)]
mod tests {
    use super::*;

    // Spotlight query generation must not accidentally send path/filter tokens as filenames.
    #[test]
    fn separates_path_groups_filters_and_filename_words_without_losing_space_semantics() {
        assert_eq!(parse(" doc: proj/src main 报告 "), ParsedQuery {
            filename_words: vec!["main".into(), "报告".into()],
            path_groups: vec![vec!["proj".into(), "src".into()]],
            filters: vec!["doc".into()],
            skip_apps: true,
            allow_final_pinyin_prefix: false,
        });
    }
}
