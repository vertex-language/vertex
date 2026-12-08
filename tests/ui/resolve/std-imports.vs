// Import paths: bare names are the Vertex project's (std and official
// packages), `@scope/name` is a community package, `./` and `../` are this
// crate's own folders. Packages planned for std that it doesn't have yet
// can't be found.

import "signal" //~ ERROR can't find package `signal`
import "std/io" //~ ERROR unresolved import `std/io`
import "net/http" //~ ERROR unresolved import `net/http`
import "@acme/web" //~ ERROR can't find package `@acme/web`
import "./missing" //~ ERROR unresolved import `./missing`
import "../above" //~ ERROR unresolved import `../above`

func main() {}
