// What a macro and its callers can't see of each other.

macro usesCallers() { hidden } //~ ERROR cannot find value `hidden` in this scope

macro declares() { let inside = 1 }

macro makesFunc() { func made() {} }

makesFunc()

macro makesNamed($name:ident) { func $name() {} }

makesNamed(named)

macro inner() { missing() } //~ ERROR cannot find value `missing` in this scope

macro outer() { inner() }

func f() {
    let hidden = 1
    usesCallers()
    declares()
    let x = inside //~ ERROR cannot find value `inside` in this scope
    made() //~ ERROR cannot find value `made` in this scope
    named()
    outer()
}
