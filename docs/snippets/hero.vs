package main

@derive(Clone, Copy, PartialEq)
enum Status { Todo; Doing; Done }

struct Task {
    title: string
    status: Status
}

func (t: &Task) isOpen() -> bool { t.status != Status.Done }

func main() {
    let tasks = vec[
        Task { title: "write the guide".toString(), status: Status.Doing },
        Task { title: "ship the compiler".toString(), status: Status.Todo },
        Task { title: "pick a name".toString(), status: Status.Done },
    ]
    for t in tasks.iter().filter(func(t) { t.isOpen() }) {
        println("[ ] {}", t.title)
    }
}
