import Foundation
func lines(_ arg: Int) throws -> [String] {
    try String(contentsOfFile: CommandLine.arguments[arg], encoding: .utf8).split(separator: "\n").map(String.init)
}
var items = try lines(1).map { line -> ClipItem in
    let fields = line.split(separator: "\t", maxSplits: 1)
    let kind = ClipItem.Kind(rawValue: String(fields[0]))!
    var item = ClipItem(kind: kind, text: kind == .image ? nil : String(fields[1]))
    if kind == .image { item.ocrText = String(fields[1]) }
    return item
}
let queries = try lines(2)
let positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
let search = ClipSearch()
var revision = UUID()
let favorites = Array(items.prefix(20))
func run(_ n: Int) {
    guard n < queries.count else { exit(0) }
    let command = queries[n].split(separator: "\t", maxSplits: 1)
    let action = command.count == 2 ? String(command[0]) : ""
    let q = String(command.last!)
    #if RUST_INDEX
    var transition: SearchTransition?
    #endif
    if action == "move" {
        #if RUST_INDEX
        transition = SearchTransition(previousRevision: revision, change: .movedToFront(items.count-1))
        #endif
        items.insert(items.removeLast(), at: 0)
        revision = UUID()
    }
    let pinned = action == "pinned"
    let view = pinned ? favorites : items
    let start = DispatchTime.now().uptimeNanoseconds
    #if RUST_INDEX
    typealias Results = SearchResults
    #else
    typealias Results = [ClipItem]
    #endif
    let finish: (Results) -> Void = { result in
        let ns = DispatchTime.now().uptimeNanoseconds - start
        print("\(q)\t\(ns)\t" + result.map { String(positions[$0.id]!) }.joined(separator: ","))
        run(n + 1)
    }
    #if RUST_INDEX
    search.search(view, query: q, revision: revision, pinned: pinned, history: items, transition: transition, completion: finish)
    #else
    search.search(view, query: q, completion: finish)
    #endif
}
run(0)
dispatchMain()
