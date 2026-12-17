use std::ffi::{c_char, c_void, CStr};
use std::fs::File;
use std::io::Read;
use std::os::fd::AsRawFd;
use std::ptr::null;

pub(crate) fn extract(file: &File, extension: &str) -> Option<String> {
    match extension {
        "txt" | "md" | "csv" => {
            let mut bytes = Vec::new();
            file.take(16 * 1024).read_to_end(&mut bytes).ok()?;
            if bytes.starts_with(&[0xff, 0xfe]) || bytes.starts_with(&[0xfe, 0xff]) {
                let decode = if bytes[0] == 0xff { u16::from_le_bytes } else { u16::from_be_bytes };
                let units = bytes[2..].chunks_exact(2).map(|pair| decode([pair[0], pair[1]]));
                return Some(char::decode_utf16(units).map(|c| c.unwrap_or(char::REPLACEMENT_CHARACTER)).collect());
            }
            if bytes.contains(&0) { return None; }
            Some(String::from_utf8_lossy(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes)).into_owned())
        }
        "docx" | "xlsx" | "pptx" => office(file, extension),
        _ => None,
    }
}

type Handle = *mut c_void;

#[link(name = "archive")]
unsafe extern "C" {
    fn archive_read_new() -> Handle;
    fn archive_read_support_format_zip_seekable(archive: Handle) -> i32;
    fn archive_read_open_fd(archive: Handle, fd: i32, block_size: usize) -> i32;
    fn archive_read_next_header(archive: Handle, entry: *mut Handle) -> i32;
    fn archive_entry_pathname(entry: Handle) -> *const c_char;
    fn archive_entry_is_encrypted(entry: Handle) -> i32;
    fn archive_read_data(archive: Handle, buffer: Handle, size: usize) -> isize;
    fn archive_read_free(archive: Handle) -> i32;
}

#[link(name = "xml2")]
unsafe extern "C" {
    fn xmlReaderForIO(read: unsafe extern "C" fn(Handle, *mut c_char, i32) -> i32,
        close: Option<unsafe extern "C" fn(Handle) -> i32>, context: Handle,
        url: *const c_char, encoding: *const c_char, options: i32) -> Handle;
    fn xmlTextReaderRead(reader: Handle) -> i32;
    fn xmlTextReaderNodeType(reader: Handle) -> i32;
    fn xmlTextReaderIsEmptyElement(reader: Handle) -> i32;
    fn xmlTextReaderConstLocalName(reader: Handle) -> *const c_char;
    fn xmlTextReaderConstValue(reader: Handle) -> *const c_char;
    fn xmlTextReaderMoveToAttribute(reader: Handle, name: *const c_char) -> i32;
    fn xmlFreeTextReader(reader: Handle);
}

struct Archive(Handle);
impl Drop for Archive {
    fn drop(&mut self) { unsafe { archive_read_free(self.0); } }
}

struct Reader(Handle);
impl Drop for Reader {
    fn drop(&mut self) { unsafe { xmlFreeTextReader(self.0); } }
}

// Limit decompressed input independently of the compressed file size. The seekable
// ZIP reader skips unrelated entries (including embedded media) without inflating them.
struct Input { archive: Handle, remaining: usize }

unsafe extern "C" fn read_xml(context: Handle, bytes: *mut c_char, length: i32) -> i32 {
    let input = &mut *context.cast::<Input>();
    if length <= 0 || input.remaining == 0 { return -1; }
    let read = archive_read_data(input.archive, bytes.cast(), input.remaining.min(length as usize));
    if read < 0 { return -1; }
    input.remaining -= read as usize;
    read as i32
}

#[derive(Default)]
struct Document {
    title: String,
    sheets: String,
    body: std::collections::BTreeMap<u8, String>,
    strings: Vec<String>,
    cells: Vec<Cell>,
}

enum Cell { Text(String), Shared(usize) }

fn office(file: &File, extension: &str) -> Option<String> {
    let mut doc = Document::default();
    // libarchive borrows the descriptor until archive_read_free, never closing it.
    unsafe {
        let raw = archive_read_new();
        if raw.is_null() { return None; }
        let archive = Archive(raw);
        if archive_read_support_format_zip_seekable(archive.0) != 0
            || archive_read_open_fd(archive.0, file.as_raw_fd(), 16384) != 0 { return None; }
        let mut input = Input { archive: archive.0, remaining: 2 * 1024 * 1024 };
        for _ in 0..4096 {
            let mut entry = std::ptr::null_mut();
            match archive_read_next_header(archive.0, &mut entry) {
                1 => break, // ARCHIVE_EOF
                0 => (),
                _ => return None,
            }
            if archive_entry_is_encrypted(entry) != 0 { return None; }
            let path = archive_entry_pathname(entry);
            if path.is_null() { continue; }
            let Ok(path) = CStr::from_ptr(path).to_str() else { continue; };
            let part = match (extension, path) {
                (_, "docProps/core.xml") => Part::Title,
                ("docx", "word/document.xml") => Part::Body(0),
                ("xlsx", "xl/workbook.xml") => Part::Sheets,
                ("xlsx", "xl/sharedStrings.xml") => Part::Strings,
                ("xlsx", "xl/worksheets/sheet1.xml") => Part::Cells,
                ("pptx", slide) => {
                    let Some(number) = slide.strip_prefix("ppt/slides/slide").and_then(|s| s.strip_suffix(".xml"))
                        .and_then(|n| n.parse::<u8>().ok()).filter(|n| (1..=8).contains(n)) else { continue; };
                    Part::Body(number)
                }
                _ => continue,
            };
            doc.parse(&mut input, part)?;
            if input.remaining == 0 { break; }
        }
    }
    // Shared string tables can include unused values. Only expose strings referenced by cells.
    let mut text = format!("{} {}", doc.title, doc.sheets);
    for body in doc.body.values() { text.push(' '); text.push_str(body); }
    for cell in &doc.cells {
        let value = match cell {
            Cell::Text(value) => value,
            Cell::Shared(index) => match doc.strings.get(*index) { Some(value) => value, None => continue },
        };
        text.push(' ');
        text.push_str(value);
        if text.len() >= 8192 { break; }
    }
    Some(text)
}

#[derive(Clone, Copy)]
enum Part { Title, Sheets, Strings, Cells, Body(u8) }

impl Document {
    fn parse(&mut self, input: &mut Input, part: Part) -> Option<()> {
        // No entity substitution, DTD loading, recovery or XInclude. Reject DTDs
        // and entity references outright. The callback and reader share this scope.
        const OPTIONS: i32 = (1 << 5) | (1 << 6) | (1 << 11); // NOERROR | NOWARNING | NONET
        unsafe {
            let raw = xmlReaderForIO(read_xml, None, std::ptr::from_mut(input).cast(), null(), null(), OPTIONS);
            if raw.is_null() { return None; }
            let reader = Reader(raw);
            let mut reading = false;
            let mut shared = false;
            loop {
                match xmlTextReaderRead(reader.0) {
                    0 => break,
                    1 => (),
                    _ if input.remaining == 0 => break,
                    _ => return None,
                }
                match xmlTextReaderNodeType(reader.0) {
                    10 | 5 => return None, // document type or entity reference
                    1 => {
                        let name = xmlTextReaderConstLocalName(reader.0);
                        if name.is_null() { return None; }
                        let name = CStr::from_ptr(name).to_bytes();
                        reading = false;
                        let empty = xmlTextReaderIsEmptyElement(reader.0) == 1;
                        match (part, name) {
                            (Part::Sheets, b"sheet") if xmlTextReaderMoveToAttribute(reader.0, c"name".as_ptr()) == 1 => {
                                self.sheets.push(' ');
                                self.sheets.push_str(value(&reader)?);
                                if self.sheets.len() >= 4096 { break; }
                            }
                            (Part::Strings, b"si") => {
                                if self.strings.len() >= 4096 { break; }
                                self.strings.push(String::new());
                            }
                            (Part::Cells, b"c") => shared = xmlTextReaderMoveToAttribute(reader.0, c"t".as_ptr()) == 1
                                && value(&reader)? == "s",
                            (Part::Body(number), b"p") => self.body.entry(number).or_default().push(' '),
                            (Part::Title, b"title") | (Part::Cells, b"v") | (Part::Cells | Part::Strings | Part::Body(_), b"t") => reading = !empty,
                            _ => (),
                        }
                    }
                    15 => reading = false,
                    3 | 4 if reading => {
                        let text = value(&reader)?;
                        match part {
                            Part::Title => { self.title.push_str(text); break; }
                            Part::Body(number) => {
                                let body = self.body.entry(number).or_default();
                                body.push_str(text);
                                if body.len() >= 8192 { break; }
                            }
                            Part::Strings => self.strings.last_mut()?.push_str(text),
                            Part::Cells => {
                                self.cells.push(if shared { Cell::Shared(text.parse().ok()?) } else { Cell::Text(text.into()) });
                                if self.cells.len() >= 1024 { break; }
                            }
                            Part::Sheets => (),
                        }
                    }
                    _ => (),
                }
            }
        }
        Some(())
    }
}

unsafe fn value(reader: &Reader) -> Option<&str> {
    let text = xmlTextReaderConstValue(reader.0);
    if text.is_null() { return None; }
    CStr::from_ptr(text).to_str().ok()
}
