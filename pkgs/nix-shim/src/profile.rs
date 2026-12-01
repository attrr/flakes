use std::collections::HashSet;
use std::ffi::OsStr;
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::fs::{MetadataExt, symlink};
use std::path::{Path, PathBuf};
use std::process;

use crate::paths::Paths;
use crate::store::StoreLock;

pub struct Generation {
    pub num: u64,
    pub link_name: String,
    pub path: PathBuf,
    pub mtime: i64,
}

pub fn split_profile(paths: &Paths, profile: &str) -> io::Result<(PathBuf, String)> {
    let p = if profile.starts_with('/') {
        paths.resolve_abs(profile)
    } else {
        PathBuf::from(profile)
    };
    let parent = p
        .parent()
        .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "profile has no parent dir"))?
        .to_path_buf();
    let name = p
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "invalid profile name"))?
        .to_string();
    Ok((parent, name))
}

pub fn list_generations(parent: &Path, name: &str) -> io::Result<Vec<Generation>> {
    let prefix = format!("{name}-");
    let suffix = "-link";
    let mut gens = Vec::new();
    let entries = match fs::read_dir(parent) {
        Ok(e) => e,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(gens),
        Err(e) => return Err(e),
    };
    for entry in entries {
        let entry = entry?;
        let fname = entry.file_name();
        let Some(s) = fname.to_str() else { continue };
        if let Some(mid) = s.strip_prefix(&prefix).and_then(|x| x.strip_suffix(suffix)) {
            if let Ok(num) = mid.parse::<u64>() {
                let path = entry.path();
                let mtime = fs::symlink_metadata(&path).map(|m| m.mtime()).unwrap_or(0);
                gens.push(Generation {
                    num,
                    link_name: s.to_string(),
                    path,
                    mtime,
                });
            }
        }
    }
    gens.sort_by_key(|g| g.num);
    Ok(gens)
}

pub fn current_generation(parent: &Path, name: &str) -> Option<u64> {
    let link = fs::read_link(parent.join(name)).ok()?;
    let target = link.file_name()?.to_str()?;
    let prefix = format!("{name}-");
    target
        .strip_prefix(&prefix)?
        .strip_suffix("-link")?
        .parse()
        .ok()
}

fn atomic_symlink(target: &OsStr, link_path: &Path) -> io::Result<()> {
    let tmp = link_path.with_file_name(format!(
        ".{}.tmp.{}",
        link_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("link"),
        process::id()
    ));
    let _ = fs::remove_file(&tmp);
    symlink(target, &tmp)?;
    fs::rename(&tmp, link_path)
}

/// Howard Hinnant's civil_from_days: converts Unix seconds to UTC `YYYY-MM-DD HH:MM:SS`.
fn format_utc(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    if m <= 2 {
        y += 1;
    }
    format!("{y:04}-{m:02}-{d:02} {hour:02}:{min:02}:{sec:02}")
}

pub fn delete_generations(parent: &Path, name: &str, specs: &[String]) -> io::Result<()> {
    let gens = list_generations(parent, name)?;
    let cur = current_generation(parent, name);
    let mut to_delete = HashSet::new();

    for spec in specs {
        if spec == "old" {
            for g in &gens {
                if Some(g.num) != cur {
                    to_delete.insert(g.num);
                }
            }
        } else if let Some(keep_str) = spec.strip_prefix('+') {
            let keep: usize = keep_str.parse().map_err(|_| {
                io::Error::new(
                    ErrorKind::InvalidInput,
                    format!("invalid generation spec: {spec}"),
                )
            })?;
            let drop_count = gens.len().saturating_sub(keep);
            for g in gens.iter().take(drop_count) {
                if Some(g.num) != cur {
                    to_delete.insert(g.num);
                }
            }
        } else {
            let id: u64 = spec.parse().map_err(|_| {
                io::Error::new(
                    ErrorKind::InvalidInput,
                    format!("invalid generation id: {spec}"),
                )
            })?;
            to_delete.insert(id);
        }
    }

    for g in gens {
        if to_delete.contains(&g.num) {
            eprintln!("removing profile version {}", g.num);
            let _ = fs::remove_file(&g.path);
        }
    }
    Ok(())
}

pub fn delete_all_old_generations(paths: &Paths) -> io::Result<()> {
    let Ok(entries) = fs::read_dir(&paths.profiles) else {
        return Ok(());
    };
    let mut profile_names = HashSet::new();
    for entry in entries.flatten() {
        let fname = entry.file_name();
        let Some(s) = fname.to_str() else { continue };
        if !s.ends_with("-link")
            && fs::symlink_metadata(entry.path()).is_ok_and(|m| m.file_type().is_symlink())
        {
            profile_names.insert(s.to_string());
        }
    }
    for name in profile_names {
        delete_generations(&paths.profiles, &name, &["old".to_string()])?;
    }
    Ok(())
}

pub fn run_nix_env(paths: &Paths, args: &[String]) -> io::Result<()> {
    let mut profile = "/nix/var/nix/profiles/default".to_string();
    let mut action: Option<String> = None;
    let mut action_args: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-p" | "--profile" => {
                i += 1;
                profile = args
                    .get(i)
                    .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "missing -p value"))?
                    .clone();
            }
            "--set" | "--rollback" | "--list-generations" | "--delete-generations" => {
                action = Some(args[i].clone());
            }
            other => action_args.push(other.to_string()),
        }
        i += 1;
    }

    let (parent, name) = split_profile(paths, &profile)?;
    match action.as_deref() {
        Some("--set") => {
            let _lock = StoreLock::shared(paths)?;
            let target = action_args
                .first()
                .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "--set requires a path"))?;
            fs::create_dir_all(&parent)?;
            let gens = list_generations(&parent, &name)?;
            let next = gens.last().map(|g| g.num + 1).unwrap_or(1);
            let gen_name = format!("{name}-{next}-link");
            let gen_path = parent.join(&gen_name);
            atomic_symlink(OsStr::new(target), &gen_path)?;
            atomic_symlink(OsStr::new(&gen_name), &parent.join(&name))?;
        }
        Some("--list-generations") => {
            let gens = list_generations(&parent, &name)?;
            let cur = current_generation(&parent, &name);
            for g in gens {
                let mark = if Some(g.num) == cur {
                    "   (current)"
                } else {
                    ""
                };
                println!("{:>4}   {}{mark}", g.num, format_utc(g.mtime));
            }
        }
        Some("--rollback") => {
            let _lock = StoreLock::shared(paths)?;
            let gens = list_generations(&parent, &name)?;
            let cur = current_generation(&parent, &name).ok_or_else(|| {
                io::Error::new(ErrorKind::NotFound, "profile has no current generation")
            })?;
            let prev = gens
                .iter()
                .rev()
                .find(|g| g.num < cur)
                .ok_or_else(|| io::Error::new(ErrorKind::NotFound, "no previous generation"))?;
            eprintln!("switching profile from version {cur} to {}", prev.num);
            atomic_symlink(OsStr::new(&prev.link_name), &parent.join(&name))?;
        }
        Some("--delete-generations") => {
            let _lock = StoreLock::shared(paths)?;
            delete_generations(&parent, &name, &action_args)?;
        }
        other => {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                format!("unsupported nix-env action: {other:?}"),
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::remove_tree_readonly;

    fn s(args: &[&str]) -> Vec<String> {
        args.iter().map(|a| a.to_string()).collect()
    }

    #[test]
    fn format_utc_known_timestamps() {
        assert_eq!(format_utc(0), "1970-01-01 00:00:00");
        assert_eq!(format_utc(1_700_000_000), "2023-11-14 22:13:20");
    }

    #[test]
    fn set_rollback_and_delete_generations() {
        let root = std::env::temp_dir().join(format!("nix-shim-prof-test-{}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root.clone());

        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--set", "/nix/store/aaa-g1"])).unwrap();
        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--set", "/nix/store/bbb-g2"])).unwrap();
        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--set", "/nix/store/ccc-g3"])).unwrap();

        assert_eq!(current_generation(&paths.profiles, "system"), Some(3));
        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--rollback"])).unwrap();
        assert_eq!(current_generation(&paths.profiles, "system"), Some(2));

        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--delete-generations", "3"])).unwrap();
        let nums: Vec<u64> = list_generations(&paths.profiles, "system")
            .unwrap()
            .into_iter()
            .map(|g| g.num)
            .collect();
        assert_eq!(nums, vec![1, 2]);

        run_nix_env(&paths, &s(&["-p", "/nix/var/nix/profiles/system", "--delete-generations", "old"])).unwrap();
        let nums: Vec<u64> = list_generations(&paths.profiles, "system")
            .unwrap()
            .into_iter()
            .map(|g| g.num)
            .collect();
        assert_eq!(nums, vec![2]);

        remove_tree_readonly(&root).unwrap();
    }
}
