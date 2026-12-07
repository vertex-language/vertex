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
    assertEq(0b1011u32.countOnes(), 3)
    assertEq(1u64.leadingZeros(), 63)
    assertEq(0u16.trailingZeros(), 16)
    assertEq((-5i32).abs(), 5)
    assertEq(3i8.absDiff(-4), 7)
    assertEq(int8.MIN.absDiff(int8.MAX), 255)
    assertEq(3i64.pow(4), 81)
    assert(64u32.isPowerOfTwo() && !6u32.isPowerOfTwo())
    assertEq(7i32.min(3), 3)
}
