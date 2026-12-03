use pasta::{Clip, SearchIndex};
use std::{env, fs, time::Instant};
fn main() {
    let args: Vec<_> = env::args().collect();
    let data = fs::read_to_string(&args[1]).unwrap();
    let queries = fs::read_to_string(&args[2]).unwrap();
    let clips: Vec<_> = data
        .lines()
        .map(|s| {
            let (kind, text) = s.split_once('\t').unwrap();
            match kind {
                "text" => Clip::Text(text),
                "image" => Clip::Image(Some(text)),
                "file" => Clip::File(text),
                _ => panic!("bad fixture"),
            }
        })
        .collect();
    let start = Instant::now();
    let index = SearchIndex::build(&clips);
    println!("build\t{}", start.elapsed().as_nanos());
    for q in queries.lines() {
        let start = Instant::now();
        let rows = index.search(q);
        let ns = start.elapsed().as_nanos();
        println!(
            "{}\t{}\t{}",
            q,
            ns,
            rows.iter()
                .map(usize::to_string)
                .collect::<Vec<_>>()
                .join(",")
        );
    }
}
