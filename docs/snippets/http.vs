package main

import "http"
import { Request, Response } from "http"

async func handle(req: Request) -> Response {
    if req.path() == "/" {
        return Response.fromText("hello from vertex".toString())
    }
    match req.path().stripPrefix("/hello/") {
        Some(name) => Response.fromText(format("hello, {name}!"))
        None => Response.notFound()
    }
}

async func main() -> Result<(), http.Error> {
    println("listening on http://localhost:8080")
    http.serve(":8080", handle).await
}
