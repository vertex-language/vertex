package main

import "regex"
import { Regex } from "regex"

func main() -> regex.Result<()> {
    let re = Regex.new(r"(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})")?

    for caps in re.capturesIter("released 2026-12-17, next 2027-01-15") {
        let (_, [year, month, day]) = caps.extract<3>()
        println("{year}/{month}/{day}")
    }
    Ok(())
}
