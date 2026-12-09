//! Dumps the Unicode properties `core`'s `char` methods need, as Rust's
//! `char` reports them, for `gen_unicode.py`. A tool only: nothing of it is
//! built into Vertex.
//!
//! Output, one record per line: `version MAJOR MINOR UPDATE`, then
//! `range PROPERTY START END` (inclusive, hex) for each run of code points
//! with the property, then `lower`/`upper CHAR MAPPED...` for each code
//! point whose case mapping isn't itself.

/// Whether `s` lowercases to something ending in the word-final sigma.
fn final_sigma(s: &str) -> bool {
    s.to_lowercase().ends_with('ς')
}

fn main() {
    let v = char::UNICODE_VERSION;
    println!("version {} {} {}", v.0, v.1, v.2);
    type Prop = (&'static str, fn(char) -> bool);
    let props: [Prop; 9] = [
        ("alphabetic", |c| c.is_alphabetic()),
        ("lowercase", |c| c.is_lowercase()),
        ("uppercase", |c| c.is_uppercase()),
        ("whitespace", |c| c.is_whitespace()),
        ("numeric", |c| c.is_numeric()),
        ("control", |c| c.is_control()),
        // What `escape_debug` writes as `\u{…}`: characters that aren't
        // printable, and grapheme extenders (combining marks).
        ("escapeDebug", |c| c.escape_debug().to_string().starts_with("\\u{")),
        // `Case_Ignorable` and `Cased`, which `to_lowercase` uses to tell a
        // word-final sigma, and which `char` doesn't report. Read them off
        // that rule: `"{c}Σ"` ends in `ς` when `c` is cased and not
        // ignorable, and `"a{c}Σ"` when `c` is ignorable or cased.
        ("caseIgnorable", |c| final_sigma(&format!("a{c}Σ")) && !final_sigma(&format!("{c}Σ"))),
        ("cased", |c| final_sigma(&format!("{c}Σ"))),
    ];
    for (name, f) in props {
        let mut start: Option<u32> = None;
        for i in 0..=0x110000u32 {
            let has = char::from_u32(i).is_some_and(f);
            match (has, start) {
                (true, None) => start = Some(i),
                (false, Some(s)) => {
                    println!("range {name} {s:X} {:X}", i - 1);
                    start = None;
                }
                _ => {}
            }
        }
    }
    for c in (0..=0x10FFFFu32).filter_map(char::from_u32) {
        let lower: Vec<char> = c.to_lowercase().collect();
        if lower != [c] {
            println!("lower {:X} {}", c as u32, lower.iter().map(|m| format!("{:X}", *m as u32)).collect::<Vec<_>>().join(" "));
        }
        let upper: Vec<char> = c.to_uppercase().collect();
        if upper != [c] {
            println!("upper {:X} {}", c as u32, upper.iter().map(|m| format!("{:X}", *m as u32)).collect::<Vec<_>>().join(" "));
        }
    }
}
