// Iterator sources, adapters, consumers, `Extend`, and tuple `FromIterator`.

package coretests_tests

import {
    Iterator, IntoIterator, FromIterator, Extend,
    empty, once, onceWith, repeat, repeatN, repeatWith, fromFn, successors
} from "iter"
import { Vec } from "vec"
import { String } from "string"
import { Ordering } from "cmp"

@test
func iterSources() {
    assertEq(empty<int32>().sizeHint(), (0, Option.Some(0)))
    assertEq(once(7 as int32).sizeHint(), (1, Option.Some(1)))
    assertEq(once(7 as int32).nextBack(), Option.Some(7))

    var calls: int32 = 0
    var ow = onceWith(func() -> int32 { calls += 1; 42 })
    assertEq(calls, 0)
    assertEq(ow.len(), 1)
    assertEq(ow.next(), Option.Some(42))
    assertEq(ow.next(), Option.None)
    assertEq(calls, 1)

    let rn: Vec<int32> = repeatN(9 as int32, 3).collect()
    assertEq(rn, vec[9, 9, 9])
    let rn0: Vec<int32> = repeatN(9 as int32, 0).collect()
    assertEq(rn0.len(), 0)

    var seq: int32 = 1
    let rw: Vec<int32> = repeatWith(func() -> int32 { let v = seq; seq *= 2; v }).take(4).collect()
    assertEq(rw, vec[1, 2, 4, 8])

    var cnt: int32 = 0
    let ff: Vec<int32> = fromFn(func() -> Option<int32> {
        cnt += 1
        if cnt <= 3 { Option.Some(cnt * 10) } else { Option.None }
    }).collect()
    assertEq(ff, vec[10, 20, 30])

    let succ: Vec<int32> = successors(Option.Some(1 as int32), func(n: &int32) -> Option<int32> {
        let next = *n * 2
        if next <= 16 { Option.Some(next) } else { Option.None }
    }).collect()
    assertEq(succ, vec[1, 2, 4, 8, 16])
}

@test
func iterAdapters() {
    let a: [int32; 6] = [1, 2, 3, 2, 1, 0]
    let tw: Vec<int32> = a.iter().copied().takeWhile(func(x: &int32) -> bool { *x < 3 }).collect()
    assertEq(tw, vec[1, 2])

    let sw: Vec<int32> = a.iter().copied().skipWhile(func(x: &int32) -> bool { *x < 3 }).collect()
    assertEq(sw, vec[3, 2, 1, 0])

    let mw: Vec<int32> = a.iter().copied().mapWhile(func(x: int32) -> Option<int32> {
        if x > 0 { Option.Some(x * 10) } else { Option.None }
    }).collect()
    assertEq(mw, vec[10, 20, 30, 20, 10])

    let sc: Vec<int32> = [1 as int32, 2, 3, 4].iter().copied().scan(0 as int32, func(st: &mut int32, x: int32) -> Option<int32> {
        *st += x
        Option.Some(*st)
    }).collect()
    assertEq(sc, vec[1, 3, 6, 10])

    // fuse stops permanently on first None.
    var flip: int32 = 0
    var fused = fromFn(func() -> Option<int32> {
        flip += 1
        if flip == 2 { Option.None } else { Option.Some(flip) }
    }).fuse()
    assertEq(fused.next(), Option.Some(1))
    assertEq(fused.next(), Option.None)
    assertEq(fused.next(), Option.None)

    // cycle repeats a cloneable iterator.
    let cyc: Vec<int32> = [10 as int32, 20].iter().copied().cycle().take(5).collect()
    assertEq(cyc, vec[10, 20, 10, 20, 10])

    // flatten flattens nested iterators.
    let nested: Vec<Vec<int32>> = vec[vec[1, 2], vec[], vec[3, 4, 5]]
    let flat: Vec<int32> = nested.intoIter().flatten().collect()
    assertEq(flat, vec[1, 2, 3, 4, 5])

    // Peekable.nextIfEq.
    var pk = [1 as int32, 2, 3].iter().copied().peekable()
    assertEq(pk.nextIfEq(&2), Option.None)
    assertEq(pk.nextIfEq(&1), Option.Some(1))
    assertEq(pk.nextIfEq(&2), Option.Some(2))
}

@test
func iterConsumersAndTuples() {
    let nums: [int32; 4] = [1, 2, 3, 4]

    // tryFold / tryForEach with Result and Option.
    let sumOk: Result<int32, &string> = nums.iter().copied().tryFold(0 as int32, func(acc: int32, x: int32) -> Result<int32, &string> {
        Result.Ok(acc + x)
    })
    assertEq(sumOk, Result.Ok(10))

    let sumErr: Result<int32, int32> = nums.iter().copied().tryFold(0 as int32, func(acc: int32, x: int32) -> Result<int32, int32> {
        if x == 3 { Result.Err(acc) } else { Result.Ok(acc + x) }
    })
    assertEq(sumErr, Result.Err(3))

    var visited: int32 = 0
    let fe: Option<()> = nums.iter().copied().tryForEach(func(x: int32) -> Option<()> {
        if x == 3 { Option.None } else { visited += x; Option.Some(()) }
    })
    assert(fe.isNone())
    assertEq(visited, 3)

    // any / all / find / findMap.
    assert(nums.iter().copied().any(func(x: int32) -> bool { x == 3 }))
    assert(nums.iter().copied().all(func(x: int32) -> bool { x > 0 }))
    assertEq(nums.iter().copied().find(func(x: &int32) -> bool { *x > 2 }), Option.Some(3))
    assertEq(nums.iter().copied().findMap(func(x: int32) -> Option<int32> {
        if x % 2 == 0 { Option.Some(x * 10) } else { Option.None }
    }), Option.Some(20))

    // minByKey / maxByKey.
    let negs: [int32; 4] = [-3, 1, -1, 2]
    assertEq(negs.iter().copied().minByKey(func(x: &int32) -> int32 { x.abs() }), Option.Some(1))
    assertEq(negs.iter().copied().maxByKey(func(x: &int32) -> int32 { x.abs() }), Option.Some(-3))

    // partition & unzip & tuple FromIterator/Extend.
    let (evens, odds): (Vec<int32>, Vec<int32>) = nums.iter().copied().partition(func(x: &int32) -> bool { *x % 2 == 0 })
    assertEq(evens, vec[2, 4])
    assertEq(odds, vec[1, 3])

    let pairs: [(int32, char); 3] = [(1, 'a'), (2, 'b'), (3, 'c')]
    let (xs, cs): (Vec<int32>, String) = pairs.iter().copied().unzip()
    assertEq(xs, vec[1, 2, 3])
    assertEq(cs, "abc")

    let collected: (Vec<int32>, String) = pairs.iter().copied().collect()
    assertEq(collected.0, vec[1, 2, 3])
    assertEq(collected.1, "abc")

    // isSorted / cmp / partialCmp / eq.
    assert([1 as int32, 2, 2, 5].iter().copied().isSorted())
    assert(![1 as int32, 3, 2].iter().copied().isSorted())
    assertEq([1 as int32, 2].iter().copied().cmp([1 as int32, 3].iter().copied()), Ordering.Less)
    assertEq([1 as int32, 2].iter().copied().partialCmp([1 as int32, 2].iter().copied()), Option.Some(Ordering.Equal))
    assert([1 as int32, 2].iter().copied().eq([1 as int32, 2].iter().copied()))
    assert([1 as int32, 2].iter().copied().lt([1 as int32, 3].iter().copied()))
}
