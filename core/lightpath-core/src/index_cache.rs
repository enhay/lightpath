use crate::SearchError;
use memmap2::Mmap;
use rkyv::api::high::HighSerializer;
use rkyv::rancor::Error;
use rkyv::ser::{allocator::ArenaHandle, writer::IoWriter};
use rkyv::util::AlignedVec;
use rkyv::{Archive, Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::hash::{DefaultHasher, Hasher};
use std::io::{BufWriter, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

pub(crate) fn error(message: impl ToString) -> SearchError { SearchError::Index { message: message.to_string() } }

// A crash after replacing a base can leave the previous delta in place.
// Bind changes to the immutable file we actually mapped, never just its name.
#[derive(Clone, Copy, PartialEq, Archive, Serialize, Deserialize)]
#[rkyv(compare(PartialEq))]
pub(crate) struct Origin {
    inode: u64,
    length: u64,
    seconds: i64,
    nanos: i64,
}

pub(crate) struct Mapping {
    pub bytes: Mmap,
    pub origin: Origin,
}

impl Mapping {
    pub fn open(path: &Path) -> Result<Self, SearchError> {
        let file = File::open(path).map_err(error)?;
        let meta = file.metadata().map_err(error)?;
        let origin = Origin { inode: meta.ino(), length: meta.len(), seconds: meta.mtime(), nanos: meta.mtime_nsec() };
        // Both indexes publish by atomic rename. A mapping keeps its original inode alive.
        let bytes = unsafe { Mmap::map(&file) }.map_err(error)?;
        Ok(Self { bytes, origin })
    }

    pub fn delta(&self) -> Result<&[u8], SearchError> {
        let Some((data, expected)) = self.bytes.split_last_chunk::<8>() else { return Err(error("索引增量不完整")); };
        if checksum(data) != *expected { return Err(error("索引增量校验失败")); }
        Ok(data)
    }
}

pub(crate) fn remove(path: &Path) -> Result<bool, SearchError> {
    match fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(error(e)),
    }
}

pub(crate) fn sync_directory(directory: &Path) -> Result<(), SearchError> {
    File::open(directory).and_then(|d| d.sync_all()).map_err(error)
}

// Each index serializes its writers. The pending file is shared by its full and incremental saves.
fn pending(path: &Path) -> Result<File, SearchError> {
    remove(path)?;
    OpenOptions::new().create_new(true).write(true).mode(0o600).open(path).map_err(error)
}

type Serializer<'a, W> = HighSerializer<W, ArenaHandle<'a>, Error>;

pub(crate) fn write_snapshot(path: &Path, value: &impl for<'a> Serialize<Serializer<'a, IoWriter<BufWriter<File>>>>) -> Result<(), SearchError> {
    let mut writer = rkyv::api::high::to_bytes_in::<_, Error>(value, IoWriter::new(BufWriter::new(pending(path)?)))
        .map_err(error)?.into_inner();
    writer.flush().map_err(error)?;
    writer.get_ref().sync_all().map_err(error)
}

// Structural validation alone cannot detect a bit flip in an event ID or UTF-8 text.
// A change to the standard hasher simply invalidates this replayable cache.
fn checksum(data: &[u8]) -> [u8; 8] {
    let mut hasher = DefaultHasher::new();
    hasher.write(data);
    hasher.finish().to_le_bytes()
}

pub(crate) fn write_delta(path: &Path, value: &impl for<'a> Serialize<Serializer<'a, AlignedVec>>) -> Result<(), SearchError> {
    let mut bytes = rkyv::to_bytes::<Error>(value).map_err(error)?;
    bytes.extend_from_slice(&checksum(&bytes));
    let mut file = pending(path)?;
    file.write_all(&bytes).map_err(error)?;
    file.sync_all().map_err(error)
}
