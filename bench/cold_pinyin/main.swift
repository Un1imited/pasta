import Foundation

// Include schema checks, loading and decoding rows, building the index and
// delivery to the main queue. A new process runs for every measurement.
let path = URL(fileURLWithPath: CommandLine.arguments[1])
let begin = DispatchTime.now().uptimeNanoseconds
guard let db = HistoryDB(url: path) else { exit(1) }
if CommandLine.arguments.count == 2 { exit(0) }
let items = try db.loadAll()
let loaded = DispatchTime.now().uptimeNanoseconds
let search = ClipSearch()
let revision = UUID()
let queries = ["jtb", "jiantieban", "设计稿", "hyjl", "图片 image", "发票", "Project 11", "🐈", ".pdf", "不存在"]
if ["ocr", "ocr_primed"].contains(CommandLine.arguments[2]) {
    if CommandLine.arguments[2] == "ocr_primed" {
        // Isolate update cost when this process has already used the system transliterator.
        let earlier = [ClipItem(kind: .text, text: "例")]
        precondition(NativeSearchIndex(earlier).match(earlier, query: "li").count == 1)
    }
    var updated = items
    let position = updated.firstIndex { $0.kind == .image }!
    let index = NativeSearchIndex(items, backgroundSort: true)
    updated[position].ocrText = "冷启动雪豹"
    let start = DispatchTime.now().uptimeNanoseconds
    index.updateOCR(updated, id: updated[position].id, position: position)
    let hit = index.match(updated, query: "xuebao")
    let duration = DispatchTime.now().uptimeNanoseconds - start
    precondition(hit.map(\.id) == [updated[position].id])
    print(duration)
    exit(0)
}
if CommandLine.arguments[2] == "burst" {
    let inputs = ["j", "ji", "jian", "jiantie", "jiantieban"]
    var latest = ""
    search.prepare(items, revision: revision)
    for (i, q) in inputs.enumerated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(i * 2)) {
            latest = q
            let start = DispatchTime.now().uptimeNanoseconds
            search.search(items, query: q, revision: revision) { hits in
                precondition(latest == q)
                if i == inputs.count - 1 {
                    print(DispatchTime.now().uptimeNanoseconds - start)
                    print(hits.map { $0.id.uuidString }.joined(separator: ","))
                    exit(0)
                }
            }
        }
    }
    dispatchMain()
}
search.prepare(items, revision: revision)
func run(_ i: Int) {
    guard i < queries.count else { exit(0) }
    let start = DispatchTime.now().uptimeNanoseconds
    search.search(items, query: queries[i], revision: revision) { result in
        if i == 0 {
            let end = DispatchTime.now().uptimeNanoseconds
            print("\(loaded-begin)\t\(end-loaded)\t\(end-begin)")
        }
        if i == 1 {
            FileHandle.standardError.write(Data("second_ns=\(DispatchTime.now().uptimeNanoseconds-start)\n".utf8))
        }
        print(result.map { $0.id.uuidString }.joined(separator: ","))
        run(i+1)
    }
}
run(0)
dispatchMain()
