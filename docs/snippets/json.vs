package main

import { Serialize, Deserialize } from "serial"
import json, { fromStr, toStringPretty } from "json"

@derive(Serialize, Deserialize, Debug)
@serial(renameAll = "snake_case")
struct Release {
    name: string
    version: string
    targets: Vec<string>
}

func main() -> json.Result<()> {
    let raw = r#"{"name":"vertex","version":"0.2.0","targets":["macos","linux"]}"#
    let rel: Release = fromStr(raw)?
    println("{}", toStringPretty(&rel)?)
    Ok(())
}
