// `char`, `uint8` (ASCII) and `bool` methods, the Unicode tables behind
// them, and `char`'s conversions.

package coretests_tests

import { TryFrom } from "convert"
import { String } from "string"

@test
func classification() {
    assert('a'.isAlphabetic() && 'é'.isAlphabetic() && '中'.isAlphabetic() && !'1'.isAlphabetic())
    assert('ß'.isLowercase() && 'Σ'.isUppercase() && !'1'.isUppercase())
    assert(' '.isWhitespace() && '\u{3000}'.isWhitespace() && '\u{85}'.isWhitespace() && !'x'.isWhitespace())
    assert('7'.isNumeric() && '¾'.isNumeric() && '٣'.isNumeric() && !'x'.isNumeric())
    assert('٣'.isAlphanumeric() && !'-'.isAlphanumeric())
    assert('\u{7}'.isControl() && '\u{9F}'.isControl() && !'a'.isControl())
}

@test
func caseMapping() {
    assertEq(format("{}", 'A'.toLowercase()), "a")
    assertEq(format("{}", 'ß'.toUppercase()), "SS")
    assertEq(format("{}", 'Σ'.toLowercase()), "σ")
    assertEq(format("{}", 'İ'.toLowercase()), "i\u{307}")
    assertEq('ﬃ'.toUppercase().len(), 3)
    assertEq('1'.toUppercase().next(), Some('1'))
    assertEq('a'.toUppercase().rev().next(), Some('A'))
}

@test
func digits() {
    assertEq('f'.toDigit(16), Some(15))
    assertEq('Z'.toDigit(36), Some(35))
    assertEq('8'.toDigit(8), None)
    assert('9'.isDigit(10))
    assertEq(char.fromDigit(11, 16), Some('b'))
    assertEq(char.fromDigit(2, 2), None)
}

@test
func encodings() {
    assertEq(char.fromU32(0x41), Some('A'))
    assertEq(char.fromU32(0xD800), None)
    assertEq(char.fromU32(0x110000), None)
    assertEq(char.MAX as uint32, 0x10FFFF)
    assertEq('€'.lenUtf8(), 3)
    assertEq('😀'.lenUtf16(), 2)
    var buf: [uint8; 4] = [0; 4]
    assertEq('€'.encodeUtf8(&mut buf).len(), 3)
    assertEq(buf, [0xE2, 0x82, 0xAC, 0])
    var units: [uint16; 2] = [0; 2]
    assertEq('😀'.encodeUtf16(&mut units).len(), 2)
    assertEq(units, [0xD83D, 0xDE00])
}

@test
func escapes() {
    assertEq(format("{}", '\n'.escapeDebug()), "\\n")
    assertEq(format("{}", '"'.escapeDebug()), "\\\"")
    assertEq(format("{}", 'é'.escapeDebug()), "é")
    assertEq(format("{}", '\u{301}'.escapeDebug()), "\\u{301}")
    assertEq(format("{}", '\u{7f}'.escapeDebug()), "\\u{7f}")
    assertEq(format("{}", 'é'.escapeDefault()), "\\u{e9}")
    assertEq(format("{}", '\0'.escapeUnicode()), "\\u{0}")
    assertEq(format("{}", '❤'.escapeUnicode()), "\\u{2764}")
    assertEq('\n'.escapeDefault().len(), 2)
}

@test
func ascii() {
    assert('a'.isAsciiLowercase() && 'Q'.isAsciiUppercase() && '7'.isAsciiDigit())
    assert('F'.isAsciiHexdigit() && !'g'.isAsciiHexdigit() && '~'.isAsciiPunctuation())
    assertEq('q'.toAsciiUppercase(), 'Q')
    assertEq('é'.toAsciiUppercase(), 'é')
    assert('a'.eqIgnoreAsciiCase(&'A'))
    var c = 'x'
    c.makeAsciiUppercase()
    assertEq(c, 'X')
    assertEq((b'a').toAsciiUppercase(), b'A')
    assert((b' ').isAsciiWhitespace() && (b'\x7f').isAsciiControl() && (b'!').isAsciiGraphic())
    assertEq(format("{}", (0x9D as uint8).escapeAscii()), "\\x9d")
    assertEq(format("{}", (b'\'').escapeAscii()), "\\'")
}

@test
func conversions() {
    assertEq(char.tryFrom(0x263A as uint32), Ok('☺'))
    assert(char.tryFrom(0xDFFF as uint32).isErr())
    assertEq(uint8.tryFrom('ÿ'), Ok(0xFF))
    assert(uint8.tryFrom('Ā').isErr())
    assertEq(uint32.from('A'), 65)
    assertEq(char.from(0xE9 as uint8), 'é')
    assertEq("x".parse<char>(), Ok('x'))
    assertEq(format("{}", "xy".parse<char>().unwrapErr()), "too many characters in string")
    assert("".parse<char>().isErr())
    assertEq(int32.from(true), 1)
    assertEq(float64.from(false), 0.0)
    assertEq(float64.from(3 as int32), 3.0)
}

@test
func boolMethods() {
    assertEq(true.then(func() -> int32 { 5 }), Some(5))
    assertEq(false.thenSome(5), None)
}

@test
func debugFormat() {
    assertEq(format("{:?}", '\''), "'\\''")
    assertEq(format("{:?}", '"'), "'\"'")
    assertEq(format("{:?}", '\u{0}'), "'\\0'")
}

@test
func utf16() {
    let units: [uint16; 6] = [0xD834, 0xDD1E, 0x006D, 0xDD1E, 0xD834, 0x0069]
    var out = String.new()
    var errs = 0
    for r in char.decodeUtf16(units.iter().copied()) {
        match r {
            Ok(c) => out.push(c)
            Err(e) => {
                assert(e.unpairedSurrogate() == 0xDD1E || e.unpairedSurrogate() == 0xD834)
                out.push(char.REPLACEMENT_CHARACTER)
                errs += 1
            }
        }
    }
    assertEq(out.asStr(), "𝄞m��i")
    assertEq(errs, 2)
}
