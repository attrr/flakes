use std::io::{self, ErrorKind, Read, Write};

pub fn read_u64<R: Read>(r: &mut R) -> io::Result<Option<u64>> {
    let mut buf = [0u8; 8];
    let mut filled = 0;
    while filled < 8 {
        match r.read(&mut buf[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => {
                return Err(io::Error::new(
                    ErrorKind::UnexpectedEof,
                    "truncated u64 on wire",
                ));
            }
            Ok(n) => filled += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(Some(u64::from_le_bytes(buf)))
}

pub fn read_u64_req<R: Read>(r: &mut R) -> io::Result<u64> {
    read_u64(r)?.ok_or_else(|| io::Error::new(ErrorKind::UnexpectedEof, "unexpected EOF"))
}

pub fn write_u64<W: Write>(w: &mut W, v: u64) -> io::Result<()> {
    w.write_all(&v.to_le_bytes())
}

pub fn pad_len(n: u64) -> usize {
    ((8 - (n % 8)) % 8) as usize
}

pub fn skip_padding<R: Read>(r: &mut R, n: u64) -> io::Result<()> {
    let p = pad_len(n);
    if p > 0 {
        let mut buf = [0u8; 8];
        r.read_exact(&mut buf[..p])?;
    }
    Ok(())
}

pub fn read_bytes<R: Read>(r: &mut R) -> io::Result<Vec<u8>> {
    let n = read_u64_req(r)?;
    let len = usize::try_from(n)
        .map_err(|_| io::Error::new(ErrorKind::InvalidData, "wire length overflow"))?;
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf)?;
    skip_padding(r, n)?;
    Ok(buf)
}

pub fn read_string<R: Read>(r: &mut R) -> io::Result<String> {
    let b = read_bytes(r)?;
    String::from_utf8(b)
        .map_err(|e| io::Error::new(ErrorKind::InvalidData, format!("invalid utf-8: {e}")))
}

pub fn read_strings<R: Read>(r: &mut R) -> io::Result<Vec<String>> {
    let n = read_u64_req(r)?;
    let len = usize::try_from(n)
        .map_err(|_| io::Error::new(ErrorKind::InvalidData, "list length overflow"))?;
    let mut out = Vec::with_capacity(len.min(1024));
    for _ in 0..len {
        out.push(read_string(r)?);
    }
    Ok(out)
}

pub fn write_bytes<W: Write>(w: &mut W, b: &[u8]) -> io::Result<()> {
    let n = b.len() as u64;
    write_u64(w, n)?;
    w.write_all(b)?;
    let p = pad_len(n);
    if p > 0 {
        w.write_all(&[0u8; 8][..p])?;
    }
    Ok(())
}

pub fn write_str<W: Write>(w: &mut W, s: &str) -> io::Result<()> {
    write_bytes(w, s.as_bytes())
}

pub fn write_strings<W: Write>(w: &mut W, items: &[String]) -> io::Result<()> {
    write_u64(w, items.len() as u64)?;
    for s in items {
        write_str(w, s)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn roundtrip_strings_and_padding() {
        let mut buf = Vec::new();
        let items: Vec<String> = ["", "a", "1234567", "12345678", "123456789"]
            .into_iter()
            .map(str::to_string)
            .collect();
        write_strings(&mut buf, &items).unwrap();
        assert_eq!(buf.len() % 8, 0);

        let mut cur = Cursor::new(buf);
        assert_eq!(read_strings(&mut cur).unwrap(), items);
        assert_eq!(read_u64(&mut cur).unwrap(), None);
    }
}
