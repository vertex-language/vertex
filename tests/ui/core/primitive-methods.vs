//@ run-pass
//@ no-core-stubs
// Methods on built-in types come from core (Rust's `impl str`, `impl<T> [T]`,
// `impl<T> *const T` and `int_impl!`), and need no import.

func main() {
    // String slices.
    let s = "hello, vertex"
    assertEq(s.len(), 13)
    assert(!s.isEmpty() && "".isEmpty())
    assert(s.startsWith("hello") && s.endsWith("vertex"))
    assert(s.contains("vert") && !s.contains("rust"))
    assertEq(s.find(","), Some(5))
    assertEq(s.asBytes()[0], 104)

    // Slices.
    var nums = [3, 1, 2]
    nums.swap(0, 2)
    assertEq(nums, [2, 1, 3])
    assert(nums.contains(&3) && !nums.contains(&7))
    assertEq(nums.first(), Some(&2))
    assertEq(nums.last(), Some(&3))
    assertEq(nums.get(5), None)
    var sum = 0
    for x in nums.iter() {
        sum += *x
    }
    assertEq(sum, 6)

    // Raw pointers.
    let p = nums.asPtr()
    unsafe { assertEq(p.add(2).read(), 3) }
    assert(!p.isNull())

    // Integers.
    assertEq(int32.MAX, 2147483647)
    assertEq(uint8.MAX, 255)
    assertEq((0b1011 as uint32).countOnes(), 3)
    assertEq((1 as uint64).leadingZeros(), 63)
    assertEq((0 as uint16).trailingZeros(), 16)
    assertEq((-5 as int32).abs(), 5)
    assertEq((3 as int8).absDiff(-4), 7)
    assertEq(int8.MIN.absDiff(int8.MAX), 255)
    assertEq((3 as int64).pow(4), 81)
    assert((64 as uint32).isPowerOfTwo() && !(6 as uint32).isPowerOfTwo())
    assertEq((7 as int32).min(3), 3)
}
