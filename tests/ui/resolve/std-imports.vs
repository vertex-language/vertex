// Import paths: bare names are the Vertex project's (std and official
// packages), `@scope/name` is a community package, `./` and `../` are this
// module's own folders.

import "json" //~ ERROR can't find package `json`
import "std/io" //~ ERROR unresolved import `std/io`
import "net/http" //~ ERROR unresolved import `net/http`
import "@acme/web" //~ ERROR can't find package `@acme/web`
import "./missing" //~ ERROR unresolved import `./missing`
import "../above" //~ ERROR unresolved import `../above`

func main() {}
