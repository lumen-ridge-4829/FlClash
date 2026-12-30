use ropey::Rope;
use std::collections::HashSet;
use std::mem;

const MAX_WORDS: usize = 5_000;

// Mirrors plugins/code_forge/lib/code_forge/word_chars.dart, which decides the
// prefix these words are matched against.
const WORD_RANGES: [(char, char); 13] = [
    ('\u{30}', '\u{39}'),
    ('\u{41}', '\u{5A}'),
    ('\u{5F}', '\u{5F}'),
    ('\u{61}', '\u{7A}'),
    ('\u{0590}', '\u{05FF}'),
    ('\u{0600}', '\u{06FF}'),
    ('\u{08A0}', '\u{08FF}'),
    ('\u{3040}', '\u{309F}'),
    ('\u{30A0}', '\u{30FF}'),
    ('\u{3400}', '\u{4DBF}'),
    ('\u{4E00}', '\u{9FFF}'),
    ('\u{AC00}', '\u{D7AF}'),
    ('\u{F900}', '\u{FAFF}'),
];

fn is_word_char(ch: char) -> bool {
    WORD_RANGES
        .iter()
        .any(|&(from, to)| (from..=to).contains(&ch))
}

pub fn extract(rope: &Rope) -> Vec<String> {
    extract_with_limit(rope.chars(), MAX_WORDS)
}

fn extract_with_limit(chars: impl Iterator<Item = char>, limit: usize) -> Vec<String> {
    if limit == 0 {
        return Vec::new();
    }

    let mut words = HashSet::new();
    let mut current_word = String::new();
    let mut flush = |word: &mut String| {
        let starts_word = word.chars().next().is_some_and(|c| !c.is_ascii_digit());
        if starts_word {
            words.insert(mem::take(word));
        } else {
            word.clear();
        }
        words.len() >= limit
    };

    for ch in chars {
        if is_word_char(ch) {
            current_word.push(ch);
        } else if !current_word.is_empty() && flush(&mut current_word) {
            return words.into_iter().collect();
        }
    }
    flush(&mut current_word);

    words.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sorted(text: &str) -> Vec<String> {
        let mut words = extract(&Rope::from_str(text));
        words.sort();
        words
    }

    #[test]
    fn words_follow_the_dart_word_chars() {
        assert_eq!(
            sorted("a1 1abc _x café 名前 8080"),
            ["_x", "a1", "caf", "名前"]
        );
    }

    #[test]
    fn stops_at_the_delimiter_of_the_last_distinct_word() {
        let mut chars = "123abc 🚀名前🚀unread".chars();
        assert!(extract_with_limit(&mut chars, 0).is_empty());
        assert_eq!(chars.as_str(), "123abc 🚀名前🚀unread");
        assert_eq!(extract_with_limit(&mut chars, 1), ["名前"]);
        assert_eq!(chars.as_str(), "unread");
    }

    #[test]
    fn duplicates_and_digit_prefixes_do_not_use_slots() {
        let text = "a a 2bad 99 词语🚀かな カタカナ";
        let mut words = extract_with_limit(text.chars(), 4);
        words.sort();
        assert_eq!(words, ["a", "かな", "カタカナ", "词语"]);
        let long = "名".repeat(10_000);
        assert_eq!(sorted(&long), [long]);
    }

    #[test]
    fn keeps_the_first_five_thousand_distinct_words() {
        for count in [0, 1, 4_999, 5_000, 5_001, 25_000] {
            let mut words: Vec<_> = (0..count).map(|i| format!("word{i}")).collect();
            let text = words.join(" ");
            words.truncate(5_000);
            words.sort();
            assert_eq!(sorted(&text), words, "count={count}");
        }
    }

    fn full_scan(text: &str, limit: usize) -> Vec<String> {
        let mut words = HashSet::new();
        for word in text.split(|ch| !is_word_char(ch)) {
            if word.chars().next().is_some_and(|c| !c.is_ascii_digit()) && words.len() < limit {
                words.insert(word.to_owned());
            }
        }
        let mut words: Vec<_> = words.into_iter().collect();
        words.sort();
        words
    }

    #[test]
    fn matches_a_full_scan_of_mixed_documents() {
        let alphabet: Vec<_> = "aaZ_019 文名かなカナ한글אבش🚀é,\r\n.".chars().collect();
        let prefix: String = (0..4_995).map(|i| format!("key{i} ")).collect();
        let mut seed = 42_u32;
        for case in 0..384 {
            let mut text = String::new();
            if case % 16 == 0 {
                text.push_str(&prefix);
            }
            for _ in 0..case * 4 {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                text.push(alphabet[seed as usize % alphabet.len()]);
            }
            let rope = Rope::from_str(&text);
            for limit in [0, 1, MAX_WORDS] {
                let mut actual = extract_with_limit(rope.chars(), limit);
                actual.sort();
                assert_eq!(
                    actual,
                    full_scan(&text, limit),
                    "case={case}, limit={limit}"
                );
            }
        }
    }
}
