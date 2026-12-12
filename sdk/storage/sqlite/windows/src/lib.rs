//! Win32 file operations used by the account store.
#![cfg(windows)]
#![deny(unsafe_op_in_unsafe_fn)]

use std::{
    ffi::c_void,
    fs::{self, File, OpenOptions},
    io,
    os::windows::{ffi::OsStrExt, fs::MetadataExt, fs::OpenOptionsExt},
    path::{Component, Path, PathBuf, Prefix},
    ptr::{addr_of, null_mut},
};
use windows_sys::{
    Win32::{
        Foundation::{CloseHandle, HANDLE, LocalFree},
        Security::{
            ACCESS_ALLOWED_ACE, ACE_HEADER, ACL, ACL_SIZE_INFORMATION, AclSizeInformation,
            Authorization::{
                ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
                GetNamedSecurityInfoW, SDDL_REVISION_1, SE_FILE_OBJECT,
            },
            CONTAINER_INHERIT_ACE, DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetAclInformation,
            GetTokenInformation, IsWellKnownSid, NO_PROPAGATE_INHERIT_ACE, OBJECT_INHERIT_ACE,
            OWNER_SECURITY_INFORMATION, PSID, SECURITY_ATTRIBUTES, SECURITY_MAX_SID_SIZE,
            TOKEN_QUERY, TOKEN_USER, TokenUser, WinBuiltinAdministratorsSid, WinLocalSystemSid,
        },
        Storage::FileSystem::{
            CreateDirectoryW, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_OPEN_REPARSE_POINT,
            FILE_SHARE_READ, FILE_SHARE_WRITE, GetDriveTypeW, GetVolumeInformationW,
            MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
        },
        System::{
            SystemServices::{
                ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE, FILE_PERSISTENT_ACLS,
            },
            Threading::{GetCurrentProcess, OpenProcessToken},
            WindowsProgramming::DRIVE_FIXED,
        },
    },
    core::BOOL,
};

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn success(status: BOOL) -> io::Result<()> {
    if status != 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn valid_component(name: &std::ffi::OsStr) -> bool {
    let Some(name) = name.to_str() else {
        return false;
    };
    if name.ends_with(['.', ' ']) || name.chars().any(|c| c < '\u{20}' || ":<>|?*\"".contains(c)) {
        return false;
    }
    let base = name
        .split('.')
        .next()
        .unwrap_or_default()
        .to_ascii_uppercase();
    if matches!(
        base.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) {
        return false;
    }
    !["COM", "LPT"].iter().any(|prefix| {
        base.strip_prefix(prefix).is_some_and(|suffix| {
            matches!(
                suffix,
                "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        })
    })
}

fn local_drive(path: &Path) -> io::Result<u8> {
    let mut components = path.components();
    let drive = match components.next() {
        Some(Component::Prefix(prefix)) => match prefix.kind() {
            Prefix::Disk(drive) | Prefix::VerbatimDisk(drive) => drive,
            _ => return Err(invalid("account store requires a local drive")),
        },
        _ => return Err(invalid("account store requires an absolute path")),
    };
    if components.next() != Some(Component::RootDir)
        || components.any(|part| !matches!(part, Component::Normal(name) if valid_component(name)))
    {
        return Err(invalid("invalid account store path component"));
    }
    Ok(drive)
}

fn wide_path(path: &Path) -> io::Result<Vec<u16>> {
    local_drive(path)?;
    let path = std::path::absolute(path)?;
    let verbatim = matches!(
        path.components().next(),
        Some(Component::Prefix(prefix)) if matches!(prefix.kind(), Prefix::VerbatimDisk(_))
    );
    let mut wide = Vec::new();
    if !verbatim {
        wide.extend("\\\\?\\".encode_utf16());
    }
    wide.extend(
        path.as_os_str()
            .encode_wide()
            .map(|c| if c == b'/' as u16 { b'\\' as u16 } else { c }),
    );
    wide.push(0);
    Ok(wide)
}

fn is_reparse_point(meta: &fs::Metadata) -> bool {
    meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

/// Refuse path aliases, junctions and symbolic links before following any child.
pub fn check_path(path: &Path) -> io::Result<()> {
    local_drive(path)?;
    let mut current = PathBuf::new();
    for part in path.components() {
        current.push(part);
        if matches!(part, Component::Prefix(_)) {
            continue;
        }
        match fs::symlink_metadata(&current) {
            Ok(metadata) if is_reparse_point(&metadata) => {
                return Err(invalid("reparse point in account store path"));
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn check_volume(path: &Path) -> io::Result<()> {
    let drive = [u16::from(local_drive(path)?), b':' as u16, b'\\' as u16, 0];
    let mut flags = 0;
    // The drive name is terminated and only filesystem flags are requested.
    unsafe {
        if GetDriveTypeW(drive.as_ptr()) != DRIVE_FIXED {
            return Err(invalid("account store requires a fixed local volume"));
        }
        success(GetVolumeInformationW(
            drive.as_ptr(),
            null_mut(),
            0,
            null_mut(),
            null_mut(),
            &mut flags,
            null_mut(),
            0,
        ))?;
    }
    if flags & FILE_PERSISTENT_ACLS == 0 {
        return Err(invalid("account store requires persistent ACLs"));
    }
    Ok(())
}

struct Token(HANDLE);

impl Drop for Token {
    fn drop(&mut self) {
        // OpenProcessToken supplied the owned handle.
        unsafe { CloseHandle(self.0) };
    }
}

struct LocalAllocation(*mut c_void);

impl Drop for LocalAllocation {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // These security APIs allocate with LocalAlloc.
            unsafe { LocalFree(self.0) };
        }
    }
}

struct UserSid(Vec<usize>);

impl UserSid {
    fn current() -> io::Result<Self> {
        let mut handle = null_mut();
        // The call writes one owned handle to valid storage on success.
        unsafe {
            success(OpenProcessToken(
                GetCurrentProcess(),
                TOKEN_QUERY,
                &mut handle,
            ))?
        };
        let token = Token(handle);
        let max_bytes = size_of::<TOKEN_USER>() + SECURITY_MAX_SID_SIZE as usize;
        let mut buffer = vec![0; max_bytes.div_ceil(size_of::<usize>())];
        let mut written = 0;
        // The aligned buffer remains allocated while its SID is used.
        unsafe {
            success(GetTokenInformation(
                token.0,
                TokenUser,
                buffer.as_mut_ptr().cast(),
                (buffer.len() * size_of::<usize>()) as u32,
                &mut written,
            ))?;
        }
        if (written as usize) < size_of::<TOKEN_USER>() {
            return Err(invalid("invalid account owner token"));
        }
        Ok(Self(buffer))
    }

    fn as_ptr(&self) -> PSID {
        // GetTokenInformation initialized TOKEN_USER, whose SID points into this buffer.
        unsafe { (*self.0.as_ptr().cast::<TOKEN_USER>()).User.Sid }
    }

    fn trusted(&self, sid: PSID) -> bool {
        // Windows returned valid SIDs from the token or the security descriptor.
        !sid.is_null()
            && unsafe {
                EqualSid(sid, self.as_ptr()) != 0
                    || IsWellKnownSid(sid, WinLocalSystemSid) != 0
                    || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) != 0
            }
    }
}

/// Verify the ACL of each existing SDK-owned file and directory.
pub fn check_private(path: &Path, directory: bool) -> io::Result<()> {
    let wide = wide_path(path)?;
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    if is_reparse_point(&meta) || (directory && !meta.is_dir()) || (!directory && !meta.is_file()) {
        return Err(invalid("unexpected account store object type"));
    }
    let user = UserSid::current()?;
    let mut owner = null_mut();
    let mut dacl: *mut ACL = null_mut();
    let mut descriptor = LocalAllocation(null_mut());
    // Owner and DACL are valid while the returned security descriptor is allocated.
    let status = unsafe {
        GetNamedSecurityInfoW(
            wide.as_ptr(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            null_mut(),
            &mut dacl,
            null_mut(),
            &mut descriptor.0,
        )
    };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    if !user.trusted(owner) || dacl.is_null() {
        return Err(invalid("account store owner or ACL is not private"));
    }
    let mut information = ACL_SIZE_INFORMATION::default();
    // The descriptor owns dacl; the destination is a full ACL_SIZE_INFORMATION.
    unsafe {
        success(GetAclInformation(
            dacl,
            (&raw mut information).cast(),
            size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        ))?;
    }
    let mut inherits_user = false;
    for index in 0..information.AceCount {
        let mut entry = null_mut();
        // The index is within the ACL's reported bounds.
        unsafe { success(GetAce(dacl, index, &mut entry))? };
        let header = unsafe { *entry.cast::<ACE_HEADER>() };
        let kind = u32::from(header.AceType);
        if kind == ACCESS_DENIED_ACE_TYPE {
            continue;
        }
        if kind != ACCESS_ALLOWED_ACE_TYPE {
            return Err(invalid("unrecognized account store access rule"));
        }
        // A standard ACCESS_ALLOWED_ACE contains a complete Windows SID.
        let sid = unsafe {
            addr_of!((*entry.cast::<ACCESS_ALLOWED_ACE>()).SidStart)
                .cast_mut()
                .cast()
        };
        if !user.trusted(sid) {
            return Err(invalid("account store access granted to another principal"));
        }
        let inheritance = OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE;
        let flags = u32::from(header.AceFlags);
        if flags & (inheritance | NO_PROPAGATE_INHERIT_ACE) == inheritance
            && unsafe { EqualSid(sid, user.as_ptr()) != 0 }
        {
            inherits_user = true;
        }
    }
    if directory && !inherits_user {
        return Err(invalid(
            "account store ACL must protect newly created children",
        ));
    }
    Ok(())
}

pub fn prepare_root(root: &Path) -> io::Result<()> {
    check_path(root)?;
    check_volume(root)?;
    if !root.exists() {
        let parent = root
            .parent()
            .ok_or_else(|| invalid("account store root has no parent"))?;
        fs::create_dir_all(parent)?;
        check_path(parent)?;
        create_private_directory(root)?;
    }
    check_private(root, true)
}

fn create_private_directory(path: &Path) -> io::Result<()> {
    let user = UserSid::current()?;
    let mut sid = null_mut();
    // Windows provides a terminated SID string and transfers its allocation.
    unsafe { success(ConvertSidToStringSidW(user.as_ptr(), &mut sid))? };
    let _sid = LocalAllocation(sid.cast());
    let mut acl: Vec<u16> = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;".encode_utf16().collect();
    let mut offset = 0;
    while unsafe { *sid.add(offset) } != 0 {
        acl.push(unsafe { *sid.add(offset) });
        offset += 1;
    }
    acl.extend([b')' as u16, 0]);
    let mut descriptor = LocalAllocation(null_mut());
    // acl is terminated; descriptor owns the returned allocation through CreateDirectoryW.
    unsafe {
        success(ConvertStringSecurityDescriptorToSecurityDescriptorW(
            acl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor.0,
            null_mut(),
        ))?;
    }
    let attributes = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0,
        bInheritHandle: 0,
    };
    let wide = wide_path(path)?;
    let result = unsafe { success(CreateDirectoryW(wide.as_ptr(), &attributes)) };
    match result {
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Ok(()),
        other => other,
    }
}

pub fn open_lock(path: &Path) -> io::Result<File> {
    check_private(path, false)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .open(path)?;
    let metadata = lock.metadata()?;
    if is_reparse_point(&metadata) || !metadata.is_file() {
        return Err(invalid("invalid account lock object"));
    }
    Ok(lock)
}

pub fn sync_file(path: &Path) -> io::Result<()> {
    OpenOptions::new()
        .write(true)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?
        .sync_all()
}

/// Publish a file or directory on the same local volume with write-through.
pub fn rename(source: &Path, destination: &Path, replace: bool) -> io::Result<()> {
    let source = wide_path(source)?;
    let destination = wide_path(destination)?;
    let flags = MOVEFILE_WRITE_THROUGH
        | if replace {
            MOVEFILE_REPLACE_EXISTING
        } else {
            0
        };
    // Both names are terminated. COPY_ALLOWED is deliberately absent.
    unsafe { success(MoveFileExW(source.as_ptr(), destination.as_ptr(), flags)) }
}
