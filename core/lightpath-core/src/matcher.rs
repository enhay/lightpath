use std::collections::HashMap;
use std::sync::OnceLock;

struct Transliteration {
    pinyin: HashMap<char, &'static str>,
    latin: HashMap<char, &'static str>,
}

fn table(source: &'static str) -> HashMap<char, &'static str> {
    source.lines().filter_map(|line| {
        let (code, value) = line.split_once('\t')?;
        Some((char::from_u32(u32::from_str_radix(code, 16).ok()?)?, value))
    }).collect()
}

fn transliteration() -> &'static Transliteration {
    static TABLE: OnceLock<Transliteration> = OnceLock::new();
    TABLE.get_or_init(|| Transliteration {
        pinyin: table(include_str!("../data/pinyin.tsv")),
        latin: table(include_str!("../data/latin.tsv")),
    })
}

fn normalized_character(character: char) -> String {
    if ('\u{0300}'..='\u{036f}').contains(&character) {
        String::new()
    } else if let Some(mapped) = transliteration().latin.get(&character) {
        mapped.to_lowercase()
    } else {
        character.to_lowercase().collect()
    }
}

/// Letters and digits that `text` can supply to a match, through its own spelling or any
/// pinyin reading. A target can match a query only when it covers the query's mask.
pub(crate) fn letter_mask(text: &str) -> u64 {
    fn bit(character: char) -> u64 {
        match character {
            'a'..='z' => 1 << (character as u32 - 'a' as u32),
            '0'..='9' => 1 << (26 + character as u32 - '0' as u32),
            _ => 0,
        }
    }
    text.chars().fold(0, |mask, character| {
        if character.is_ascii() { return mask | bit(character.to_ascii_lowercase()); }
        let readings = transliteration().pinyin.get(&character).copied().unwrap_or("");
        normalized_character(character).chars().chain(readings.chars()).fold(mask, |mask, letter| mask | bit(letter))
    })
}

fn normalize(text: &str) -> Vec<char> {
    text.chars().flat_map(|c| normalized_character(c).chars().collect::<Vec<_>>()).collect()
}

#[derive(Clone, Debug)]
pub(crate) struct Match {
    pub score: i32,
    pub positions: Vec<u32>,
}

#[derive(Clone, Copy)]
struct Consumption {
    length: usize,
    penalty: i32,
}

fn consumptions(character: char, query: &[char], incomplete: bool) -> Vec<Consumption> {
    if query.is_empty() { return Vec::new(); }
    if character.is_ascii() {
        return if character.to_ascii_lowercase() == query[0] { vec![Consumption { length: 1, penalty: 0 }] } else { Vec::new() };
    }
    let mut matches = Vec::new();
    let plain: Vec<char> = normalized_character(character).chars().collect();
    if !plain.is_empty() && query.starts_with(&plain) {
        matches.push(Consumption { length: plain.len(), penalty: 0 });
    }
    if let Some(readings) = transliteration().pinyin.get(&character) {
        for reading in readings.split(',') {
            let pinyin: Vec<char> = reading.chars().collect();
            if pinyin.first() != query.first() { continue; }
            matches.push(Consumption { length: 1, penalty: 0 });
            if query.starts_with(&pinyin) {
                matches.push(Consumption { length: pinyin.len(), penalty: 50 });
            } else if incomplete && query.len() > 1 && pinyin.starts_with(query) {
                matches.push(Consumption { length: query.len(), penalty: 400 });
            }
        }
    }
    matches.sort_by_key(|candidate| (candidate.length, candidate.penalty));
    matches.dedup_by_key(|candidate| candidate.length);
    matches
}

fn separator(character: char) -> bool {
    matches!(character, ' ' | '-' | '_' | '.' | '\\' | '/')
}

fn starts_word(target: &[char], index: usize) -> bool {
    index == 0 || separator(target[index - 1]) || (target[index].is_uppercase()
        && (!target[index - 1].is_uppercase() || target.get(index + 1).is_some_and(|c| c.is_lowercase())))
}

fn next_boundary(target: &[char], start: usize) -> usize {
    (start + 1..target.len()).find(|index| {
        separator(target[*index]) || (target[*index].is_uppercase()
            && (!target[*index - 1].is_uppercase() || target.get(*index + 1).is_some_and(|c| c.is_lowercase())))
    }).unwrap_or(target.len())
}

fn update(destination: &mut Option<Match>, candidate: Match) {
    if destination.as_ref().is_none_or(|old| candidate.score > old.score) {
        *destination = Some(candidate);
    }
}

fn matches_at(target: &[char], position: usize, query: &[char], consumed: usize, alignment: Option<&[Option<Consumption>]>) -> Vec<Consumption> {
    match alignment {
        Some(alignment) => alignment[position].into_iter().collect(),
        None => consumptions(target[position], &query[consumed..], true),
    }
}

fn subsequence(target: &[char], query: &[char]) -> Option<Vec<u32>> {
    let mut paths = vec![None; query.len() + 1];
    paths[0] = Some(Vec::<u32>::new());
    for (position, character) in target.iter().enumerate() {
        for consumed in (0..query.len()).rev() {
            let Some(path) = paths[consumed].clone() else { continue; };
            for matched in consumptions(*character, &query[consumed..], true) {
                let next = consumed + matched.length;
                if paths[next].is_none() {
                    let mut extended = path.clone();
                    extended.push(position as u32);
                    paths[next] = Some(extended);
                }
            }
        }
    }
    paths.pop().flatten()
}

fn initials(target: &[char], query: &[char], base: i32, alignment: Option<&[Option<Consumption>]>) -> Option<Match> {
    let mut states = vec![None; query.len() + 1];
    states[0] = Some(Match { score: base - 100, positions: Vec::new() });
    let mut position = 0;
    while position < target.len() {
        let previous = states;
        states = vec![None; query.len() + 1];
        for (consumed, state) in previous.into_iter().enumerate() {
            let Some(state) = state else { continue; };
            if consumed == query.len() { update(&mut states[consumed], state); continue; }
            let matches = matches_at(target, position, query, consumed, alignment);
            if matches.is_empty() {
                update(&mut states[consumed], Match { score: state.score - 50, positions: state.positions });
            } else {
                for matched in matches {
                    let mut positions = state.positions.clone();
                    positions.push(position as u32);
                    update(&mut states[consumed + matched.length], Match { score: state.score - matched.penalty, positions });
                }
            }
        }
        position = next_boundary(target, position);
    }
    states.pop().flatten()
}

fn scored_words(target: &[char], query: &[char], base: i32, alignment: Option<&[Option<Consumption>]>) -> Option<Match> {
    let mut best = vec![None; query.len() + 1];
    best[0] = Some(Match { score: base, positions: Vec::new() });
    // Word penalties use the UTF-8 offset, while highlights index the original characters.
    let mut word_offset = 0;
    let mut start = 0;
    while start < target.len() {
        let before = best.clone();
        if separator(target[start]) {
            for consumed in 0..query.len() {
                if query[consumed] == target[start] {
                    if let Some(mut state) = before[consumed].clone() {
                        state.positions.push(start as u32);
                        update(&mut best[consumed + 1], state);
                    }
                }
            }
            word_offset += target[start].len_utf8();
            start += 1;
            continue;
        }
        let end = (start + 1..target.len()).find(|index| separator(target[*index]) || starts_word(target, *index)).unwrap_or(target.len());
        for beginning_query in (0..query.len()).rev() {
            if before[beginning_query].is_none() { continue; }
            let mut routes = vec![(start, beginning_query, word_offset, false)];
            while let Some((position, consumed, offset, skipped)) = routes.pop() {
                if position == end || consumed == query.len() { continue; }
                let next_offset = offset + target[position].len_utf8();
                let matches = matches_at(target, position, query, consumed, alignment);
                if matches.is_empty() {
                    if position > start { routes.push((position + 1, consumed, next_offset, true)); }
                    continue;
                }
                for matched in matches {
                    let source = if position == start { &before[consumed] } else { &best[consumed] };
                    let Some(source) = source else { continue; };
                    let transition_penalty = if position == start { 100 } else if skipped { 400 } else { 0 };
                    let mut positions = source.positions.clone();
                    positions.push(position as u32);
                    let next = Match { score: source.score - 2 * offset as i32 - transition_penalty - matched.penalty, positions };
                    for progress in consumed + 1..=consumed + matched.length {
                        update(&mut best[progress], next.clone());
                    }
                    routes.push((position + 1, consumed + matched.length, next_offset, skipped));
                }
            }
        }
        word_offset += target[start..end].iter().map(|c| c.len_utf8()).sum::<usize>();
        start = end;
    }
    best.pop().flatten()
}

fn score_alignment(target: &[char], query: &[char], alignment: Option<&[Option<Consumption>]>, fallback_positions: Vec<u32>) -> Match {
    let base = query.len() as i32 * 1000 - target.len() as i32 * 10;
    let mut best = initials(target, query, base, alignment);
    if let Some(scored) = scored_words(target, query, base, alignment) { update(&mut best, scored); }
    match best {
        Some(scored) if scored.score > 0 => scored,
        _ => Match { score: 1, positions: fallback_positions },
    }
}

fn visit_alignments(target: &[char], query: &[char], allow_prefix: bool, target_start: usize, consumed: usize, alignment: &mut [Option<Consumption>], best: &mut Option<Match>) {
    if consumed == query.len() {
        let positions = alignment.iter().enumerate().filter_map(|(index, item)| item.map(|_| index as u32)).collect();
        update(best, score_alignment(target, query, Some(alignment), positions));
        return;
    }
    for position in target_start..target.len() {
        for matched in consumptions(target[position], &query[consumed..], allow_prefix) {
            alignment[position] = Some(matched);
            visit_alignments(target, query, allow_prefix, position + 1, consumed + matched.length, alignment, best);
        }
        alignment[position] = None;
    }
}

pub(crate) struct PreparedFuzzy {
    query: Vec<char>,
    allow_prefix: bool,
}

impl PreparedFuzzy {
    pub fn new(query: &str, allow_prefix: bool) -> Self { Self { query: normalize(query), allow_prefix } }

    pub fn matches_contiguous(&self, target: &str) -> bool {
        if self.query.is_empty() { return true; }
        if target.is_ascii() {
            return target.as_bytes().windows(self.query.len()).any(|window| window.iter()
                .zip(&self.query).all(|(byte, expected)| char::from(byte.to_ascii_lowercase()) == *expected));
        }
        let chars: Vec<_> = target.chars().collect();
        (0..chars.len()).any(|start| contiguous(&chars[start..], &self.query, self.allow_prefix))
    }

    pub fn matched(&self, target: &str) -> Option<Match> {
        let query = &self.query;
        if query.is_empty() { return Some(Match { score: 1, positions: Vec::new() }); }
        if target.is_ascii() {
            // ASCII characters consume only themselves, so `subsequence` reduces to this
            // greedy scan; rejecting here skips its allocations for most index entries.
            let mut pending = query.iter().peekable();
            for byte in target.bytes() {
                if pending.peek().is_some_and(|next| **next == char::from(byte.to_ascii_lowercase())) { pending.next(); }
            }
            if pending.peek().is_some() { return None; }
        }
        let target: Vec<char> = target.chars().collect();
        if target.iter().all(char::is_ascii) {
            let positions = subsequence(&target, query)?;
            Some(score_alignment(&target, query, None, positions))
        } else {
            // Keep each Han character's consumption fixed during scoring.
            let mut best = None;
            visit_alignments(&target, query, self.allow_prefix, 0, 0, &mut vec![None; target.len()], &mut best);
            best
        }
    }
}

pub(crate) fn fuzzy_match(target: &str, query: &str) -> Option<Match> {
    PreparedFuzzy::new(query, true).matched(target)
}

pub(crate) fn keyword_matches(target: &str, query: &str) -> bool {
    let target: Vec<char> = target.chars().collect();
    let words: Vec<_> = query.split([' ', '\t']).filter(|word| !word.is_empty()).collect();
    let final_incomplete = !query.ends_with([' ', '\t']);
    let mut ordered: Vec<_> = words.iter().enumerate().map(|(index, word)| (normalize(word), final_incomplete && index + 1 == words.len())).collect();
    ordered.sort_by_key(|(word, _)| std::cmp::Reverse(word.len()));
    ordered.into_iter().all(|(word, incomplete)| {
        (0..target.len()).any(|start| contiguous(&target[start..], &word, incomplete))
    })
}

fn contiguous(target: &[char], query: &[char], incomplete: bool) -> bool {
    if query.is_empty() { return true; }
    let Some(character) = target.first() else { return false; };
    if normalized_character(*character).is_empty() {
        return contiguous(&target[1..], query, incomplete);
    }
    consumptions(*character, query, incomplete).into_iter().any(|matched| contiguous(&target[1..], &query[matched.length..], incomplete))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Replacing this with substring search would lose app abbreviations and their rank.
    #[test]
    fn word_initials_outrank_internal_subsequences_and_highlight_original_positions() {
        let initials = fuzzy_match("Visual Studio Code", "vsc").unwrap();
        let internal = fuzzy_match("avsc", "vsc").unwrap();
        assert!(initials.score > internal.score);
        assert_eq!(initials.positions, vec![0, 7, 14]);
        assert_eq!(internal.score, 1);
    }

    // A DP refactor that accumulates only local routes loses the stronger prior prefix.
    #[test]
    fn word_continuation_reuses_the_best_previous_query_prefix() {
        let matched = fuzzy_match("abAbxy", "abxy").unwrap();
        assert_eq!(matched.score, 3820);
        assert_eq!(matched.positions, vec![0, 1, 4, 5]);
    }

    // UTF-8 byte offsets affect the word score, but the UI highlights character positions.
    #[test]
    fn multibyte_word_score_preserves_character_highlights() {
        let matched = fuzzy_match("中-ab", "ab").unwrap();
        assert_eq!(matched.score, 2000 - 40 - 100 - 2 * (4 + 5));
        assert_eq!(matched.positions, vec![2, 3]);
    }

    // A future pinyin-table optimization must retain original-character highlight offsets.
    #[test]
    fn chinese_apps_match_full_pinyin_initials_and_terminal_prefix() {
        for query in ["wendang", "wd", "wenda", "文d"] {
            assert_eq!(fuzzy_match("文档", query).unwrap().positions, vec![0, 1]);
        }
    }

    // Reusing the fuzzy matcher for filenames would incorrectly admit skipped letters.
    #[test]
    fn keyword_terms_are_orderless_but_contiguous_and_trailing_space_finishes_pinyin() {
        assert!(keyword_matches("文档 Café", "cafe wenda"));
        assert!(!keyword_matches("文档 Café", "cafe wenda "));
        assert!(keyword_matches("文档 Café", "cafe wd "));
        assert!(!keyword_matches("report", "rpt"));
    }
}
