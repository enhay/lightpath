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
    if text.is_ascii() { return text.chars().map(|c| c.to_ascii_lowercase()).collect(); }
    let mut query = Vec::new();
    for c in text.chars() { query.extend(normalized_character(c).chars()); }
    query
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
            if !reading.starts_with(query[0]) { continue; }
            let pinyin: Vec<char> = reading.chars().collect();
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

// Scoring sees either an already chosen transliteration or plain ASCII. In both
// cases each position has at most one transition.
fn matches_at(target: &[char], position: usize, query: &[char], consumed: usize, alignment: Option<&[Option<Consumption>]>) -> Option<Consumption> {
    match alignment {
        Some(alignment) => alignment[position],
        None => (target[position].to_ascii_lowercase() == query[consumed]).then_some(Consumption { length: 1, penalty: 0 }),
    }
}

fn initials(target: &[char], query: &[char], base: i32, alignment: Option<&[Option<Consumption>]>) -> Option<Match> {
    let mut result = Match { score: base - 100, positions: Vec::new() };
    let mut consumed = 0;
    let mut position = 0;
    while position < target.len() {
        if let Some(matched) = matches_at(target, position, query, consumed, alignment) {
            result.score -= matched.penalty;
            result.positions.push(position as u32);
            consumed += matched.length;
            if consumed == query.len() { return Some(result); }
        } else {
            result.score -= 50;
        }
        position = next_boundary(target, position);
    }
    None
}

fn scored_words(target: &[char], query: &[char], base: i32, alignment: Option<&[Option<Consumption>]>) -> Option<Match> {
    let mut best = vec![None; query.len() + 1];
    best[0] = Some(Match { score: base, positions: Vec::new() });
    // Word penalties use the UTF-8 offset, while highlights index the original characters.
    let mut word_offset = 0;
    let mut start = 0;
    while start < target.len() {
        // Every transition increases progress. Descending starts keep the original
        // prefix intact while continuations can use the strongest route so far.
        if separator(target[start]) {
            for consumed in (0..query.len()).rev() {
                if query[consumed] == target[start] {
                    if let Some(mut state) = best[consumed].clone() {
                        state.positions.push(start as u32);
                        update(&mut best[consumed + 1], state);
                    }
                }
            }
            word_offset += target[start].len_utf8();
            start += 1;
            continue;
        }
        let end = next_boundary(target, start);
        for beginning_query in (0..query.len()).rev() {
            if best[beginning_query].is_none() { continue; }
            let mut consumed = beginning_query;
            let mut offset = word_offset;
            let mut skipped = false;
            for position in start..end {
                let char_offset = offset;
                offset += target[position].len_utf8();
                let Some(matched) = matches_at(target, position, query, consumed, alignment) else {
                    if position == start { break; }
                    skipped = true;
                    continue;
                };
                let (prefixes, remaining) = best.split_at_mut(consumed + 1);
                let source = prefixes[consumed].as_ref().expect("matched prefix");
                let transition_penalty = if position == start { 100 } else if skipped { 400 } else { 0 };
                let score = source.score - 2 * char_offset as i32 - transition_penalty - matched.penalty;
                for slot in &mut remaining[..matched.length] {
                    if slot.as_ref().is_some_and(|old| old.score >= score) { continue; }
                    let mut positions = Vec::with_capacity(source.positions.len() + 1);
                    positions.extend_from_slice(&source.positions);
                    positions.push(position as u32);
                    *slot = Some(Match { score, positions });
                }
                consumed += matched.length;
                if consumed == query.len() { break; }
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
            if !self.query[0].is_ascii() { return false; }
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
            // The earliest subsequence gives the fallback highlights. Every ASCII
            // character consumes exactly one letter, so greedy positions suffice.
            if query.len() > target.len() { return None; }
            let mut bytes = target.bytes().enumerate();
            let positions = query.iter().map(|&letter| bytes.find_map(|(i, b)|
                (char::from(b.to_ascii_lowercase()) == letter).then_some(i as u32))).collect::<Option<Vec<_>>>()?;
            Some(score_alignment(&target.chars().collect::<Vec<_>>(), query, None, positions))
        } else {
            let target: Vec<char> = target.chars().collect();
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
    if character.is_ascii() {
        return character.to_ascii_lowercase() == query[0] && contiguous(&target[1..], &query[1..], incomplete);
    }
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
