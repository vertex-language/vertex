// `&string`'s searching, splitting and iterating methods, the `Pattern`
// kinds, lossy decoding, and the allocating methods of `alloc`'s `String`.
// Expected values are Rust's.

package coretests_tests

import { Vec } from "vec"
import { String } from "string"
import { fromUtf8 } from "str"

func parts<I: Iterator<Item = &a string>, a>(it: I) -> Vec<&a string> {
    it.collect()
}

@test
func patterns() {
    let s = "a,b,,c,"
    assertEq(s.find(','), Some(1))
    assertEq(s.rfind(','), Some(6))
    assertEq("xabyabz".find("ab"), Some(1))
    assertEq("xabyabz".rfind("ab"), Some(4))
    assertEq("héé,llo".find('é'), Some(1))
    assertEq("12ab3".find(func(c: char) -> bool { c.isAlphabetic() }), Some(2))
    assertEq("xyzab".find(['a', 'b']), Some(3))
    let set: [char; 2] = ['z', 'y']
    assertEq("xyzab".find(&set[..]), Some(1))
    assertEq("abc".find(""), Some(0))
    assertEq("abc".rfind(""), Some(3))
    let owned = String.from("ab")
    assert("xabyabz".contains(&owned))
    assert(s.startsWith('a') && s.endsWith(',') && !s.startsWith("b"))
}

@test
func splitting() {
    let s = "a,b,,c,"
    assertEq(parts(s.split(',')), vec["a", "b", "", "c", ""])
    assertEq(parts(s.split(',').rev()), vec["", "c", "", "b", "a"])
    assertEq(parts(s.rsplit(',')), vec["", "c", "", "b", "a"])
    assertEq(parts(s.splitTerminator(',')), vec["a", "b", "", "c"])
    assertEq(parts(s.rsplitTerminator(',')), vec["c", "", "b", "a"])
    assertEq(parts(s.splitInclusive(',')), vec["a,", "b,", ",", "c,"])
    assertEq(parts(s.splitn(2, ',')), vec["a", "b,,c,"])
    assertEq(parts(s.rsplitn(2, ',')), vec["", "a,b,,c"])
    assertEq(parts(s.splitn(0, ',')).len(), 0)
    assertEq(parts("ab".split("")), vec["", "a", "b", ""])
    assertEq(parts("aaa".split("aa")), vec["", "a"])
    assertEq(parts("aaa".rsplit("aa")), vec["", "a"])
    assertEq(parts("".split(',')), vec[""])
    assertEq("key=val=x".splitOnce('='), Some(("key", "val=x")))
    assertEq("key=val=x".rsplitOnce('='), Some(("key=val", "x")))
    assertEq("key".splitOnce('='), None)
}

@test
func matching() {
    assertEq(parts("abab".matches("ab")), vec["ab", "ab"])
    assertEq(parts("aaa".matches("aa")), vec["aa"])
    assertEq(parts("aaa".rmatches("aa")), vec["aa"])
    let idx: Vec<(uint, &string)> = "12ab3".matchIndices(func(c: char) -> bool { c.isNumeric() }).collect()
    assertEq(idx, vec[(0, "1"), (1, "2"), (4, "3")])
    let ridx: Vec<(uint, &string)> = "ababa".rmatchIndices("aba").collect()
    assertEq(ridx, vec[(2, "aba")])
}

@test
func trimming() {
    let ws = "  \u{3000}hi there\t\n "
    assertEq(ws.trim(), "hi there")
    assertEq(ws.trimStart(), "hi there\t\n ")
    assertEq(ws.trimEnd(), "  \u{3000}hi there")
    assertEq(ws.trimAscii(), "\u{3000}hi there")
    assertEq("xxaxx".trimMatches('x'), "a")
    assertEq("abcab".trimStartMatches("ab"), "cab")
    assertEq("123abc456".trimEndMatches(func(c: char) -> bool { c.isNumeric() }), "123abc")
    assertEq("foobar".stripPrefix("foo"), Some("bar"))
    assertEq("foobar".stripSuffix('r'), Some("fooba"))
    assertEq("foobar".stripPrefix('x'), None)
}

@test
func linesAndWords() {
    let text = "line1\nline2\r\n\nline4\n"
    assertEq(parts(text.lines()), vec["line1", "line2", "", "line4"])
    assertEq(parts(text.lines().rev()), vec["line4", "", "line2", "line1"])
    assertEq(parts("a\rb\r".lines()), vec["a\rb\r"])
    assertEq(parts("  \u{3000}hi there\t\n ".splitWhitespace()), vec["hi", "there"])
    assertEq(parts("\u{a0}nb\u{a0} x".splitAsciiWhitespace()), vec["\u{a0}nb\u{a0}", "x"])
    assertEq(parts("\u{a0}nb\u{a0} x".splitWhitespace().rev()), vec["x", "nb"])
}

@test
func charsAndBytes() {
    let s = "𝄞m\u{301}"
    let cs: Vec<char> = s.chars().collect()
    assertEq(cs, vec['𝄞', 'm', '\u{301}'])
    let rev: Vec<char> = s.chars().rev().collect()
    assertEq(rev, vec['\u{301}', 'm', '𝄞'])
    let idx: Vec<(uint, char)> = s.charIndices().collect()
    assertEq(idx, vec[(0, '𝄞'), (4, 'm'), (5, '\u{301}')])
    assertEq(s.chars().count(), 3)
    let units: Vec<uint16> = s.encodeUtf16().collect()
    assertEq(units, vec[0xD834, 0xDD1E, 0x6D, 0x301])
    let bytes: Vec<uint8> = "hé".bytes().rev().collect()
    assertEq(bytes, vec[0xA9, 0xC3, 0x68])
    var it = "abc".chars()
    it.next()
    assertEq(it.asStr(), "bc")
}

@test
func boundaries() {
    let s = "héllo"
    assertEq(s.floorCharBoundary(2), 1)
    assertEq(s.ceilCharBoundary(2), 3)
    assertEq(s.floorCharBoundary(99), 6)
    assertEq(s.splitAtChecked(2), None)
    assertEq(s.splitAt(3), ("hé", "llo"))
}

@test
func escapesAndDebug() {
    assertEq(format("{:?}", "héllo\t\"x\" \u{301}é"), "\"héllo\\t\\\"x\\\" \\u{301}é\"")
    assertEq(format("{:?}", "\u{200b}\u{ad}\u{7f}"), "\"\\u{200b}\\u{ad}\\u{7f}\"")
    assertEq(format("{}", "é\t'".escapeDebug()), "é\\t\\'")
    assertEq(format("{}", "é\t".escapeDefault()), "\\u{e9}\\t")
    assertEq(format("{}", "ab".escapeUnicode()), "\\u{61}\\u{62}")
    let s: String = "é\n".escapeDefault().collect()
    assertEq(s.asStr(), "\\u{e9}\\n")
}

@test
func utf8() {
    let bad: [uint8; 6] = [0x61, 0xFF, 0x62, 0xF0, 0x9F, 0x98]
    let err = fromUtf8(&bad).unwrapErr()
    assertEq(err.validUpTo(), 1)
    assertEq(err.errorLen(), Some(1))
    assertEq(format("{}", err), "invalid utf-8 sequence of 1 bytes from index 1")
    let cut: [uint8; 3] = [0x61, 0xE2, 0x82]
    assertEq(format("{}", fromUtf8(&cut).unwrapErr()), "incomplete utf-8 byte sequence from index 1")
    var lossy = String.new()
    for chunk in bad.utf8Chunks() {
        lossy.pushStr(chunk.valid())
        if chunk.invalid().len() > 0 {
            lossy.push(char.REPLACEMENT_CHARACTER)
        }
    }
    assertEq(lossy.asStr(), "a\u{fffd}b\u{fffd}")
    let ascii: [uint8; 5] = [0x20, 0x48, 0x69, 0x0A, 0x20]
    assert(ascii.isAscii())
    assertEq(ascii.trimAscii(), &ascii[1..3])
    assertEq(format("{}", ascii.escapeAscii()), " Hi\\n ")
}

@test
func allocating() {
    assertEq("ΣΑΣ ΟΔΟΣ.".toLowercase().asStr(), "σας οδος.")
    assertEq("Σ".toLowercase().asStr(), "σ")
    assertEq("AΣ'Σb".toLowercase().asStr(), "aσ'σb")
    assertEq("straße".toUppercase().asStr(), "STRASSE")
    assertEq("Hé".toAsciiUppercase().asStr(), "Hé")
    assertEq("a-b-c".replace('-', "+").asStr(), "a+b+c")
    assertEq("a-b-c".replacen("-", 1, "").asStr(), "ab-c")
    assertEq("ab".repeat(3).asStr(), "ababab")
}

@test
func owned() {
    var s = String.from("héllo")
    s.insert(1, 'X')
    s.insertStr(0, ">>")
    assertEq(s.asStr(), ">>hXéllo")
    assertEq(s.remove(3), 'X')
    s.retain(func(c: char) -> bool { c != 'l' })
    assertEq(s.asStr(), ">>héo")
    let tail = s.splitOff(2)
    assertEq((s.asStr(), tail.asStr()), (">>", "héo"))
    assertEq(s.pop(), Some('>'))
    s.makeAsciiUppercase()
    let bytes = String.fromUtf8(vec[0x61, 0xFF]).unwrapErr().intoBytes()
    assertEq(bytes, vec[0x61, 0xFF])
    let units: [uint16; 3] = [0x68, 0xD800, 0x69]
    assertEq(String.fromUtf16Lossy(&units).asStr(), "h\u{fffd}i")
    assert(String.fromUtf16(&units).isErr())
}
