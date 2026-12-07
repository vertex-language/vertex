// An import path can end in a public enum, to import its variants, but
// can't go through one or name a variant that isn't there.

package main

import { Nope } from "option/Option" //~ ERROR unresolved import `Nope`
import { Some } from "option/Option/Some" //~ ERROR unresolved import `option/Option/Some`
import { start } from "ops/Range" //~ ERROR unresolved import `ops/Range`

func main() {}
