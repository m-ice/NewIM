use crate::StoreError;
#[cfg(not(windows))]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::{
    fs::{self, File, OpenOptions},
    path::{Path, PathBuf},
};

#[cfg(not(windows))]
fn no_symlinks(path: &Path) -> Result<(), StoreError> {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|_| StoreError::Io)?
            .join(path)
    };
    let mut part = PathBuf::new();
    for component in absolute.components() {
        if matches!(component, std::path::Component::ParentDir) {
            return Err(StoreError::InvalidInput);
        }
        part.push(component);
        match fs::symlink_metadata(&part) {
            Ok(meta) if meta.file_type().is_symlink() => return Err(StoreError::InvalidInput),
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err(StoreError::Io),
        }
    }
    Ok(())
}

#[cfg(windows)]
fn windows_error(error: std::io::Error) -> StoreError {
    if error.kind() == std::io::ErrorKind::InvalidInput {
        StoreError::InvalidInput
    } else {
        StoreError::Io
    }
}

pub fn check_object(path: &Path, directory: bool) -> Result<(), StoreError> {
    #[cfg(windows)]
    {
        newim_store_windows::check_path(path).map_err(windows_error)?;
        newim_store_windows::check_private(path, directory).map_err(windows_error)
    }
    #[cfg(not(windows))]
    {
        let _ = directory;
        no_symlinks(path)
    }
}

pub(crate) struct RootLock(File);

impl Drop for RootLock {
    fn drop(&mut self) {
        // Explicit unlock releases the shared open-file description even if a
        // forked child still owns a duplicated descriptor.
        let _ = self.0.unlock();
    }
}

pub fn lock_root(root: &Path) -> Result<RootLock, StoreError> {
    #[cfg(windows)]
    let lock = {
        newim_store_windows::prepare_root(root).map_err(windows_error)?;
        newim_store_windows::open_lock(&root.join("owner.lock")).map_err(windows_error)?
    };
    #[cfg(not(windows))]
    let lock = open_unix_lock(root)?;
    lock.try_lock().map_err(|e| match e {
        std::fs::TryLockError::WouldBlock => StoreError::Busy,
        _ => StoreError::Io,
    })?;
    Ok(RootLock(lock))
}

#[cfg(not(windows))]
fn open_unix_lock(root: &Path) -> Result<File, StoreError> {
    no_symlinks(root)?;
    if !root.exists() {
        fs::create_dir_all(root).map_err(|_| StoreError::Io)?;
        fs::set_permissions(root, fs::Permissions::from_mode(0o700)).map_err(|_| StoreError::Io)?;
    }
    let meta = fs::metadata(root).map_err(|_| StoreError::Io)?;
    if !meta.is_dir() || meta.permissions().mode() & 0o077 != 0 {
        return Err(StoreError::InvalidInput);
    }
    let path = root.join("owner.lock");
    no_symlinks(&path)?;
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    let nofollow = 0x100;
    // Linux and Android use different O_NOFOLLOW values on ARM64 and x86_64.
    #[cfg(all(
        any(target_os = "linux", target_os = "android"),
        target_arch = "aarch64"
    ))]
    let nofollow = 0x8000;
    #[cfg(any(
        all(target_os = "linux", not(target_arch = "aarch64")),
        all(target_os = "android", target_arch = "x86_64")
    ))]
    let nofollow = 0x20000;
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(nofollow)
        .open(path)
        .map_err(|_| StoreError::Io)
}
pub fn safe_active(root: &Path) -> Result<PathBuf, StoreError> {
    let active = root.join("active");
    check_object(&active, true)?;
    for name in [
        "active/store.db",
        "active/store.db-wal",
        "active/store.db-shm",
        "active/store.db-journal",
        "active/initialized.next",
        "active/recovery.next",
        "initialized",
        "RECOVERY",
    ] {
        check_object(&root.join(name), false)?;
    }
    Ok(active)
}

pub fn create_active(root: &Path, active: &Path) -> Result<(), StoreError> {
    #[cfg(windows)]
    {
        let staging = root.join("active.creating");
        check_object(&staging, true)?;
        match fs::create_dir(&staging) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                if fs::read_dir(&staging)
                    .map_err(windows_error)?
                    .next()
                    .is_some()
                {
                    return Err(StoreError::RecoveryRequired);
                }
            }
            Err(error) => return Err(windows_error(error)),
        }
        newim_store_windows::rename(&staging, active, false).map_err(windows_error)
    }
    #[cfg(not(windows))]
    {
        fs::create_dir(active).map_err(|_| StoreError::Io)?;
        sync_dir(root)
    }
}

#[cfg(not(windows))]
fn sync_dir(path: &Path) -> Result<(), StoreError> {
    File::open(path)
        .and_then(|f| f.sync_all())
        .map_err(|_| StoreError::Io)
}

fn sync_file(path: &Path) -> Result<(), StoreError> {
    #[cfg(windows)]
    let result = newim_store_windows::sync_file(path);
    #[cfg(not(windows))]
    let result = File::open(path).and_then(|f| f.sync_all());
    result.map_err(|_| StoreError::Io)
}

fn write_marker(path: &Path, data: &[u8]) -> Result<(), StoreError> {
    use std::io::Write;
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(not(windows))]
    options.mode(0o600);
    let mut f = options.open(path).map_err(|_| StoreError::Io)?;
    f.write_all(data)
        .and_then(|_| f.sync_all())
        .map_err(|_| StoreError::Io)?;
    #[cfg(not(windows))]
    sync_dir(path.parent().ok_or(StoreError::InvalidInput)?)?;
    Ok(())
}

/// Atomically publish a bounded marker under the account lock.
pub(crate) fn replace_marker(path: &Path, temporary: &Path, data: &[u8]) -> Result<(), StoreError> {
    check_object(path, false)?;
    check_object(temporary, false)?;
    if fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() == data.len() as u64)
        && fs::read(path).map_err(|_| StoreError::Io)? == data
    {
        sync_file(path)?;
        #[cfg(not(windows))]
        sync_dir(path.parent().ok_or(StoreError::InvalidInput)?)?;
        return Ok(());
    }
    if temporary.exists() {
        let metadata = fs::metadata(temporary).map_err(|_| StoreError::Io)?;
        if metadata.is_file()
            && metadata.len() == data.len() as u64
            && fs::read(temporary).map_err(|_| StoreError::Io)? == data
        {
            sync_file(temporary)?;
        } else {
            #[cfg(windows)]
            {
                // The caller checked the committed state. A partial scratch file has no authority.
                fs::remove_file(temporary).map_err(windows_error)?;
                write_marker(temporary, data)?;
            }
            #[cfg(not(windows))]
            return Err(StoreError::RecoveryRequired);
        }
    } else {
        write_marker(temporary, data)?;
    }
    #[cfg(windows)]
    {
        newim_store_windows::rename(temporary, path, true).map_err(windows_error)
    }
    #[cfg(not(windows))]
    {
        fs::rename(temporary, path).map_err(|_| StoreError::Io)?;
        sync_dir(temporary.parent().ok_or(StoreError::InvalidInput)?)?;
        sync_dir(path.parent().ok_or(StoreError::InvalidInput)?)
    }
}

pub fn begin_recovery(root: &Path, data: &[u8]) -> Result<(), StoreError> {
    let marker = root.join("RECOVERY");
    #[cfg(windows)]
    {
        replace_marker(&marker, &root.join("active/recovery.next"), data)
    }
    #[cfg(not(windows))]
    {
        write_marker(&marker, data)
    }
}

pub fn quarantine_active(active: &Path, destination: &Path) -> Result<(), StoreError> {
    #[cfg(windows)]
    {
        newim_store_windows::rename(active, destination, false).map_err(windows_error)
    }
    #[cfg(not(windows))]
    {
        fs::rename(active, destination).map_err(|_| StoreError::Io)?;
        sync_dir(destination.parent().ok_or(StoreError::InvalidInput)?)
    }
}

pub fn finish_recovery(root: &Path) -> Result<(), StoreError> {
    let marker = root.join("RECOVERY");
    #[cfg(windows)]
    {
        // Keep one bounded retirement marker so recovery remains retryable after an interrupted publish.
        let retired = root.join("RECOVERY.cleared");
        check_object(&retired, false)?;
        newim_store_windows::rename(&marker, &retired, true).map_err(windows_error)
    }
    #[cfg(not(windows))]
    {
        sync_dir(&root.join("active"))?;
        sync_dir(root)?;
        fs::remove_file(marker).map_err(|_| StoreError::Io)?;
        sync_dir(root)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_ID: AtomicU64 = AtomicU64::new(0);

    #[test]
    fn dropping_root_lock_releases_cloned_open_description() {
        let base = std::env::temp_dir().canonicalize().unwrap();
        let root = base.join(format!(
            "newim-owner-lock-{}-{}",
            std::process::id(),
            TEST_ID.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = fs::remove_dir_all(&root);
        let lock = lock_root(&root).unwrap();
        let cloned = lock.0.try_clone().unwrap();
        drop(lock);

        let reacquired = lock_root(&root).expect("explicit unlock must release cloned descriptor");
        drop(reacquired);
        drop(cloned);
        fs::remove_dir_all(root).unwrap();
    }
}
