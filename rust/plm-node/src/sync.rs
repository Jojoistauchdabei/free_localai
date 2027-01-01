//! One-way **sync / mirror** with content check + **hardlink dedup**.
//!
//! `sync_tree(src, dst, dedup)` makes `dst` mirror `src`:
//!   - copy files that are new or whose SHA-256 differs,
//!   - **hardlink** instead of copying when `dedup` and an identical file
//!     (same SHA-256 + size) already exists in `dst` (same filesystem),
//!   - delete `dst` entries not present in `src`,
//!   - preserve directory structure.
//! Content key = SHA-256 + size. Returns a report. (Bidirectional sync +
//! conflict resolution + locks are the next step; this is honest one-way.)

use std::collections::{HashMap, HashSet};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use sha2::{Digest, Sha256};

#[derive(Debug, Default, Clone)]
pub struct SyncReport {
    pub copied: u64,
    pub hardlinked: u64,
    pub unchanged: u64,
    pub deleted: u64,
    pub dirs_created: u64,
    pub bytes_copied: u64,
}

fn sha256_file(p: &Path) -> io::Result<String> {
    let mut f = std::fs::File::open(p)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 { break; }
        h.update(&buf[..n]);
    }
    Ok(hex(&h.finalize()))
}
fn hex(b: &[u8]) -> String { b.iter().map(|x| format!("{x:02x}")).collect() }

/// Files below [dir], following symlinks.
fn walk(dir: &Path, out: &mut Vec<PathBuf>) -> io::Result<()> {
    for ent in std::fs::read_dir(dir)? {
        let p = ent?.path();
        if is_temp(&p) { continue; }
        if p.is_dir() { walk(&p, out)?; } else { out.push(p); }
    }
    Ok(())
}

/// Files and symlinks below [dir]. Never leaves the tree: a mirror deletes
/// what it finds here, and a symlinked folder holds somebody else's files.
fn walk_inside(dir: &Path, out: &mut Vec<PathBuf>) -> io::Result<()> {
    for ent in std::fs::read_dir(dir)? {
        let ent = ent?;
        if ent.file_type()?.is_dir() { walk_inside(&ent.path(), out)?; } else { out.push(ent.path()); }
    }
    Ok(())
}

const TEMP_PREFIX: &str = ".plm-sync-tmp-";

/// Leftover of an interrupted sync; its content may be cut off.
fn is_temp(p: &Path) -> bool {
    p.file_name().is_some_and(|n| n.to_string_lossy().starts_with(TEMP_PREFIX))
}

/// Puts a file at [target] in one step. [make] creates it under a temporary
/// name first, so an interruption leaves the old file, and other hardlinks to
/// the old file keep their content.
fn replace_file(target: &Path, make: impl FnOnce(&Path) -> io::Result<()>) -> io::Result<()> {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = target.with_file_name(format!("{TEMP_PREFIX}{}-{n}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    let result = make(&tmp).and_then(|_| std::fs::rename(&tmp, target));
    // Also after success: renaming a hardlink onto the same file is a no-op.
    let _ = std::fs::remove_file(&tmp);
    result
}

fn copy_synced(src: &Path, dst: &Path) -> io::Result<()> {
    std::fs::copy(src, dst)?;
    #[cfg(unix)]
    std::fs::File::open(dst)?.sync_all()?;
    Ok(())
}

/// Creates the folder [rel] in [dst]; files and symlinks in its way are not
/// part of the source and make room.
fn make_dirs(dst: &Path, rel: &Path, report: &mut SyncReport) -> io::Result<()> {
    let mut dir = dst.to_path_buf();
    for part in rel.components() {
        dir.push(part);
        match std::fs::symlink_metadata(&dir) {
            Ok(m) if m.is_dir() => continue,
            Ok(_) => { std::fs::remove_file(&dir)?; report.deleted += 1; }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        std::fs::create_dir(&dir)?;
        report.dirs_created += 1;
    }
    Ok(())
}

pub fn sync_tree(src: &Path, dst: &Path, dedup: bool) -> io::Result<SyncReport> {
    let mut report = SyncReport::default();
    let mut src_files = vec![];
    walk(src, &mut src_files)?;
    std::fs::create_dir_all(dst)?;
    // A mirror deletes everything foreign in dst, which would include src.
    let (src_real, dst_real) = (src.canonicalize()?, dst.canonicalize()?);
    if src_real.starts_with(&dst_real) || dst_real.starts_with(&src_real) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "source and destination overlap"));
    }

    // index existing dst by content key for dedup
    let mut dst_index: HashMap<(u64, String), Vec<PathBuf>> = HashMap::new();
    let mut dst_keys: HashMap<PathBuf, (u64, String)> = HashMap::new();
    if dedup {
        let mut dst_files = vec![];
        walk_inside(dst, &mut dst_files)?;
        for f in dst_files {
            if let Ok(meta) = std::fs::symlink_metadata(&f) {
                if !meta.is_file() || is_temp(&f) { continue; }
                if let Ok(h) = sha256_file(&f) {
                    dst_index.entry((meta.len(), h.clone())).or_default().push(f.clone());
                    dst_keys.insert(f, (meta.len(), h));
                }
            }
        }
    }

    let mut src_rel: HashSet<PathBuf> = HashSet::new();

    for f in &src_files {
        let rel = f.strip_prefix(src).unwrap();
        src_rel.insert(rel.to_path_buf());
        let out = dst.join(rel);
        if let Some(parent) = rel.parent() { make_dirs(dst, parent, &mut report)?; }
        let mut key = (std::fs::metadata(f)?.len(), sha256_file(f)?);

        match std::fs::symlink_metadata(&out) {
            Ok(om) if om.is_file() => {
                if om.len() == key.0 && sha256_file(&out).ok().as_deref() == Some(key.1.as_str()) {
                    report.unchanged += 1;
                    continue;
                }
            }
            Ok(om) if om.is_dir() => {
                // The source has a file here, so nothing below is part of it.
                let mut old = vec![];
                walk_inside(&out, &mut old)?;
                std::fs::remove_dir_all(&out)?;
                report.deleted += old.len() as u64;
            }
            _ => {}
        }
        // From here on [out] no longer has the content it was indexed with.
        if let Some(old) = dst_keys.remove(&out) {
            if let Some(paths) = dst_index.get_mut(&old) { paths.retain(|p| p != &out); }
        }

        // dedup hardlink? (cross-fs / unsupported / already gone → copy)
        let twin = dst_index.get(&key).and_then(|paths| paths.iter().find(|p| p.exists()));
        if let Some(twin) = twin {
            if replace_file(&out, |tmp| std::fs::hard_link(twin, tmp)).is_ok() {
                report.hardlinked += 1;
                continue;
            }
        }

        replace_file(&out, |tmp| {
            copy_synced(f, tmp)?;
            // The source may have changed since it was hashed above.
            if dedup { key = (std::fs::metadata(tmp)?.len(), sha256_file(tmp)?); }
            Ok(())
        })?;
        report.copied += 1;
        report.bytes_copied += key.0;
        if dedup {
            dst_index.entry(key.clone()).or_default().push(out.clone());
            dst_keys.insert(out, key);
        }
    }

    // delete dst entries not in src
    let mut dst_files = vec![];
    walk_inside(dst, &mut dst_files)?;
    for f in dst_files {
        if !src_rel.contains(f.strip_prefix(dst).unwrap()) {
            std::fs::remove_file(&f)?;
            report.deleted += 1;
        }
    }

    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mirrors_and_dedups() {
        let base = std::env::temp_dir().join(format!("plm-sync-{}", std::process::id()));
        let src = base.join("src"); let dst = base.join("dst");
        std::fs::create_dir_all(src.join("sub")).unwrap();
        std::fs::write(src.join("a.txt"), b"hello").unwrap();
        std::fs::write(src.join("sub/b.txt"), b"world").unwrap();
        std::fs::write(src.join("sub/c.txt"), b"hello").unwrap(); // identical to a.txt

        let r1 = sync_tree(&src, &dst, true).unwrap();
        assert!(dst.join("a.txt").exists());
        assert!(dst.join("sub/b.txt").exists());
        assert!(dst.join("sub/c.txt").exists());
        // second run: nothing to copy
        let r2 = sync_tree(&src, &dst, true).unwrap();
        assert_eq!(r2.copied, 0);
        assert_eq!(r2.unchanged, 3);
        // removing a src file deletes from dst
        std::fs::remove_file(src.join("a.txt")).unwrap();
        let r3 = sync_tree(&src, &dst, true).unwrap();
        assert!(!dst.join("a.txt").exists());
        assert!(r3.deleted >= 1 || !dst.join("a.txt").exists());
        let _ = std::fs::remove_dir_all(&base);
        let _ = r1;
    }

    /// Fresh src/dst holding [files] as (name, src content, dst content).
    fn trees(name: &str, files: &[(&str, &str, &str)]) -> (PathBuf, PathBuf) {
        let base = std::env::temp_dir().join(format!("plm-tree-{}-{}", name, std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let (src, dst) = (base.join("src"), base.join("dst"));
        for (root, pick) in [(&src, 1), (&dst, 2)] {
            std::fs::create_dir_all(root).unwrap();
            for f in files {
                let text = if pick == 1 { f.1 } else { f.2 };
                if text.is_empty() { continue; }
                let p = root.join(f.0);
                std::fs::create_dir_all(p.parent().unwrap()).unwrap();
                std::fs::write(p, text).unwrap();
            }
        }
        (src, dst)
    }
    fn text(p: PathBuf) -> String { std::fs::read_to_string(p).unwrap() }

    #[test]
    fn rotated_contents_are_not_mixed_up() {
        let names = ["a", "b", "c", "d"];
        let (src, dst) = trees("rotate", &[("a", "B", "A"), ("b", "C", "B"), ("c", "D", "C"), ("d", "A", "D")]);
        sync_tree(&src, &dst, true).unwrap();
        for n in names { assert_eq!(text(dst.join(n)), text(src.join(n)), "{n}"); }
        assert_eq!(std::fs::read_dir(&dst).unwrap().count(), 4, "no temporary files left");
    }

    #[test]
    fn replacing_a_linked_file_keeps_its_twin() {
        let (src, dst) = trees("twin", &[("a", "same", ""), ("b", "same", "")]);
        assert_eq!(sync_tree(&src, &dst, true).unwrap().hardlinked, 1);
        std::fs::write(src.join("a"), "new").unwrap();
        sync_tree(&src, &dst, true).unwrap();
        assert_eq!((text(dst.join("a")), text(dst.join("b"))), ("new".into(), "same".into()));
    }

    #[test]
    fn renamed_file_is_linked_before_the_old_name_goes() {
        let (src, dst) = trees("rename", &[("new", "x", ""), ("old", "", "x")]);
        let r = sync_tree(&src, &dst, true).unwrap();
        assert_eq!((r.hardlinked, r.copied, r.deleted), (1, 0, 1));
        assert_eq!(text(dst.join("new")), "x");
        assert!(!dst.join("old").exists());
    }

    #[test]
    fn overlapping_folders_are_rejected() {
        let (_, dst) = trees("overlap", &[("inner/a", "", "A"), ("other", "", "O")]);
        assert!(sync_tree(&dst.join("inner"), &dst, true).is_err());
        assert!(sync_tree(&dst, &dst.join("inner"), true).is_err());
        assert_eq!((text(dst.join("inner/a")), text(dst.join("other"))), ("A".into(), "O".into()));
    }

    #[test]
    fn a_missing_source_deletes_nothing() {
        let (src, dst) = trees("gone", &[("a", "", "A")]);
        std::fs::remove_dir_all(&src).unwrap();
        assert!(sync_tree(&src, &dst, true).is_err());
        assert_eq!(text(dst.join("a")), "A");
    }

    #[test]
    fn files_and_folders_can_swap_places() {
        let (src, dst) = trees("types", &[("x/y", "1", ""), ("z", "2", ""), ("x", "", "old"), ("z/w", "", "old")]
            .iter().filter(|f| !f.1.is_empty()).cloned().collect::<Vec<_>>());
        std::fs::write(dst.join("x"), "old").unwrap();
        std::fs::create_dir(dst.join("z")).unwrap();
        std::fs::write(dst.join("z/w"), "old").unwrap();
        sync_tree(&src, &dst, true).unwrap();
        assert_eq!((text(dst.join("x/y")), text(dst.join("z"))), ("1".into(), "2".into()));
    }

    #[cfg(unix)]
    #[test]
    fn nothing_behind_a_symlink_in_dst_is_touched() {
        let (src, dst) = trees("links", &[("dir/a", "new", ""), ("f", "new", "")]);
        let outside = dst.parent().unwrap().join("outside");
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(outside.join("a"), "mine").unwrap();
        std::fs::write(outside.join("f"), "mine").unwrap();
        std::os::unix::fs::symlink(&outside, dst.join("dir")).unwrap();
        std::os::unix::fs::symlink(&outside, dst.join("extra")).unwrap();
        std::os::unix::fs::symlink(outside.join("f"), dst.join("f")).unwrap();
        sync_tree(&src, &dst, true).unwrap();
        assert_eq!((text(outside.join("a")), text(outside.join("f"))), ("mine".into(), "mine".into()));
        assert_eq!((text(dst.join("dir/a")), text(dst.join("f"))), ("new".into(), "new".into()));
        assert!(!dst.join("extra").exists());
    }
}


#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConflictPolicy {
    /// Keep the side with the newer mtime (tie → src).
    NewerWins,
    /// Keep both: write the loser to `name.conflict.<n>`.
    KeepBoth,
    /// Source always wins.
    SrcWins,
    /// Destination always wins.
    DstWins,
}

#[derive(Debug, Default, Clone)]
pub struct BiSyncReport {
    pub copied_src_to_dst: u64,
    pub copied_dst_to_src: u64,
    pub unchanged: u64,
    pub conflicts_resolved: u64,
    pub kept_both: u64,
}

fn mtime(p: &Path) -> io::Result<std::time::SystemTime> { std::fs::metadata(p)?.modified() }

/// **Bidirectional sync** `src` <-> `dst` with an explicit conflict policy.
/// A conflict = file present on both sides with **different SHA-256**.
/// Only-conflict cases are recorded; one-sided additions propagate.
pub fn sync_bidirectional(src: &Path, dst: &Path, policy: ConflictPolicy) -> io::Result<BiSyncReport> {
    let mut report = BiSyncReport::default();
    std::fs::create_dir_all(dst)?;

    let mut src_files = vec![]; walk(src, &mut src_files)?;
    let mut dst_files = vec![]; walk(dst, &mut dst_files)?;

    let src_rel: Vec<(PathBuf, PathBuf)> = src_files.iter().map(|f| (f.strip_prefix(src).unwrap().to_path_buf(), f.clone())).collect();
    let dst_rel: Vec<(PathBuf, PathBuf)> = dst_files.iter().map(|f| (f.strip_prefix(dst).unwrap().to_path_buf(), f.clone())).collect();

    let mut all_rel: Vec<PathBuf> = vec![];
    for (r, _) in src_rel.iter().chain(dst_rel.iter()) { if !all_rel.iter().any(|x| x == r) { all_rel.push(r.clone()); } }

    for rel in all_rel {
        let s = src_rel.iter().find(|(r, _)| r == &rel).map(|(_, p)| p.clone());
        let d = dst_rel.iter().find(|(r, _)| r == &rel).map(|(_, p)| p.clone());
        match (s, d) {
            (Some(sp), None) => { copy_to(&sp, &dst.join(&rel))?; report.copied_src_to_dst += 1; }
            (None, Some(dp)) => { copy_to(&dp, &src.join(&rel))?; report.copied_dst_to_src += 1; }
            (Some(sp), Some(dp)) => {
                let same = sha256_file(&sp)? == sha256_file(&dp)?;
                if same { report.unchanged += 1; continue; }
                // conflict
                match policy {
                    ConflictPolicy::SrcWins => { copy_to(&sp, &dp)?; report.conflicts_resolved += 1; }
                    ConflictPolicy::DstWins => { copy_to(&dp, &sp)?; report.conflicts_resolved += 1; }
                    ConflictPolicy::NewerWins => {
                        if mtime(&sp)? >= mtime(&dp)? { copy_to(&sp, &dp)?; } else { copy_to(&dp, &sp)?; }
                        report.conflicts_resolved += 1;
                    }
                    ConflictPolicy::KeepBoth => {
                        let dst_newer = mtime(&dp)? > mtime(&sp)?;
                        let (winner, loser) = if dst_newer { (&dp, &sp) } else { (&sp, &dp) };
                        let conflict_rel = free_conflict_name(src, dst, &rel)?;
                        // loser preserved as `name.conflict.N` on BOTH sides,
                        // before its original name is overwritten
                        copy_to(loser, &src.join(&conflict_rel))?;
                        copy_to(loser, &dst.join(&conflict_rel))?;
                        // original name holds the winner on BOTH sides
                        copy_to(winner, loser)?;
                        report.kept_both += 1;
                        report.conflicts_resolved += 1;
                    }
                }
            }
            (None, None) => {}
        }
    }
    Ok(report)
}

fn copy_to(src: &Path, dst: &Path) -> io::Result<()> {
    // never copy a file onto itself (std::fs::copy would truncate it!)
    if src == dst { return Ok(()); }
    if let (Ok(a), Ok(b)) = (src.canonicalize(), dst.canonicalize()) { if a == b { return Ok(()); } }
    if let Some(parent) = dst.parent() { std::fs::create_dir_all(parent)?; }
    // A symlinked file stays a symlink; the file it points to is replaced.
    replace_file(&dst.canonicalize().unwrap_or_else(|_| dst.to_path_buf()), |tmp| copy_synced(src, tmp))
}

fn free_conflict_name(src: &Path, dst: &Path, rel: &Path) -> io::Result<PathBuf> {
    let name = rel.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let parent = rel.parent().map(|p| p.to_path_buf()).unwrap_or_default();
    for n in 1..=9999 {
        let cand = parent.join(format!("{name}.conflict.{n}"));
        if std::fs::symlink_metadata(src.join(&cand)).is_err() && std::fs::symlink_metadata(dst.join(&cand)).is_err() { return Ok(cand); }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("no free conflict name for {name}")))
}


#[cfg(test)]
mod bidir_tests {
    use super::*;

    fn setup(name: &str) -> (PathBuf, PathBuf) {
        let base = std::env::temp_dir().join(format!("plm-bi-{}-{}", name, std::process::id()));
        let src = base.join("src"); let dst = base.join("dst");
        std::fs::create_dir_all(&src).unwrap(); std::fs::create_dir_all(&dst).unwrap();
        (src, dst)
    }

    #[test]
    fn propagates_one_sided_additions() {
        let (src, dst) = setup("add");
        std::fs::write(src.join("a"), b"1").unwrap();
        std::fs::write(dst.join("b"), b"2").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.copied_src_to_dst, 1);
        assert_eq!(r.copied_dst_to_src, 1);
        assert!(dst.join("a").exists() && src.join("b").exists());
    }

    #[test]
    fn newer_wins_conflict() {
        let (src, dst) = setup("nw");
        std::fs::write(src.join("f"), b"src").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(10));
        std::fs::write(dst.join("f"), b"dst-newer").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.conflicts_resolved, 1);
        // newer (dst) content wins on both
        assert_eq!(std::fs::read_to_string(src.join("f")).unwrap(), "dst-newer");
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "dst-newer");
    }

    #[test]
    fn src_wins_and_dst_wins() {
        let (src, dst) = setup("sw");
        std::fs::write(src.join("f"), b"src").unwrap(); std::fs::write(dst.join("f"), b"dst").unwrap();
        sync_bidirectional(&src, &dst, ConflictPolicy::SrcWins).unwrap();
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "src");
        let (src2, dst2) = setup("dw");
        std::fs::write(src2.join("f"), b"src").unwrap(); std::fs::write(dst2.join("f"), b"dst").unwrap();
        sync_bidirectional(&src2, &dst2, ConflictPolicy::DstWins).unwrap();
        assert_eq!(std::fs::read_to_string(src2.join("f")).unwrap(), "dst");
    }

    #[test]
    fn keep_both_preserves_loser() {
        let (src, dst) = setup("kb");
        std::fs::write(src.join("f"), b"src").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(10));
        std::fs::write(dst.join("f"), b"dst").unwrap(); // dst newer wins original name
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::KeepBoth).unwrap();
        assert_eq!(r.kept_both, 1);
        // original name = winner on both; loser preserved as conflict copy on both
        assert_eq!(std::fs::read_to_string(src.join("f")).unwrap(), "dst");
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "dst");
        assert_eq!(std::fs::read_to_string(src.join("f.conflict.1")).unwrap(), "src");
        assert_eq!(std::fs::read_to_string(dst.join("f.conflict.1")).unwrap(), "src");
    }

    #[test]
    fn keep_both_skips_existing_conflict_names_on_either_side() {
        let (src, dst) = setup("kb-collision");
        std::fs::write(src.join("f"), b"src-version").unwrap();
        std::fs::write(dst.join("f"), b"dst-version").unwrap();
        // A conflict file already present on either side must not be clobbered.
        std::fs::write(src.join("f.conflict.1"), b"reserved-src").unwrap();
        std::fs::write(dst.join("f.conflict.2"), b"reserved-dst").unwrap();

        let r = sync_bidirectional(&src, &dst, ConflictPolicy::KeepBoth).unwrap();

        assert_eq!(r.kept_both, 1);
        assert_eq!(std::fs::read(src.join("f.conflict.1")).unwrap(), b"reserved-src");
        assert_eq!(std::fs::read(dst.join("f.conflict.2")).unwrap(), b"reserved-dst");
        assert_eq!(std::fs::read(src.join("f.conflict.3")).unwrap(), b"dst-version");
        assert_eq!(std::fs::read(dst.join("f.conflict.3")).unwrap(), b"dst-version");
        assert_eq!(std::fs::read(src.join("f")).unwrap(), b"src-version");
        assert_eq!(std::fs::read(dst.join("f")).unwrap(), b"src-version");
    }

    #[test]
    fn resolved_conflict_is_unchanged_on_next_sync() {
        let (src, dst) = setup("resolved-again");
        std::fs::write(src.join("f"), b"src-version").unwrap();
        std::fs::write(dst.join("f"), b"dst-version").unwrap();

        let first = sync_bidirectional(&src, &dst, ConflictPolicy::SrcWins).unwrap();
        assert_eq!(first.conflicts_resolved, 1);
        let second = sync_bidirectional(&src, &dst, ConflictPolicy::SrcWins).unwrap();

        assert_eq!(second.conflicts_resolved, 0);
        assert_eq!(second.unchanged, 1);
        assert_eq!(std::fs::read(src.join("f")).unwrap(), b"src-version");
        assert_eq!(std::fs::read(dst.join("f")).unwrap(), b"src-version");
    }

    #[test]
    fn unchanged_when_same_content() {
        let (src, dst) = setup("same");
        std::fs::write(src.join("f"), b"x").unwrap(); std::fs::write(dst.join("f"), b"x").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.unchanged, 1); assert_eq!(r.conflicts_resolved, 0);
    }

    /// A deduplicated mirror has hardlinks. Writing one name in place would
    /// change its twin, and newer-wins would copy that back over the source.
    #[test]
    fn hardlinked_twins_stay_independent() {
        for policy in [ConflictPolicy::NewerWins, ConflictPolicy::KeepBoth, ConflictPolicy::SrcWins] {
            let (src, dst) = setup(&format!("twins-{policy:?}"));
            for n in ["a", "b"] { std::fs::write(src.join(n), b"same").unwrap(); }
            assert_eq!(sync_tree(&src, &dst, true).unwrap().hardlinked, 1);
            std::thread::sleep(std::time::Duration::from_millis(20));
            std::fs::write(src.join("a"), b"edited").unwrap();
            sync_bidirectional(&src, &dst, policy).unwrap();
            for root in [&src, &dst] {
                assert_eq!(std::fs::read(root.join("a")).unwrap(), b"edited", "{policy:?}");
                assert_eq!(std::fs::read(root.join("b")).unwrap(), b"same", "{policy:?}");
            }
        }
    }

    #[test]
    fn leftovers_of_an_interrupted_sync_do_not_spread() {
        let (src, dst) = setup("leftover");
        std::fs::write(dst.join(format!("{TEMP_PREFIX}1-0")), b"cut o").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.copied_dst_to_src, 0);
    }
}
