use std::io::{self, BufReader, Read};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compression {
    None,
    Xz,
    Zstd,
}

impl Compression {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "" | "none" => Some(Self::None),
            "xz" => Some(Self::Xz),
            "zstd" => Some(Self::Zstd),
            _ => None,
        }
    }
}

pub enum DecompressReader<'a, R: Read> {
    None(R),
    Xz(xz2::read::XzDecoder<R>),
    Zstd(zstd::stream::read::Decoder<'a, BufReader<R>>),
}

impl<R: Read> DecompressReader<'_, R> {
    pub fn new(inner: R, compression: Compression) -> io::Result<Self> {
        match compression {
            Compression::None => Ok(Self::None(inner)),
            Compression::Xz => Ok(Self::Xz(xz2::read::XzDecoder::new_multi_decoder(inner))),
            Compression::Zstd => Ok(Self::Zstd(zstd::stream::read::Decoder::new(inner)?)),
        }
    }
}

impl<R: Read> Read for DecompressReader<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::None(r) => r.read(buf),
            Self::Xz(r) => r.read(buf),
            Self::Zstd(r) => r.read(buf),
        }
    }
}

#[cfg(test)]
pub fn compress_xz_for_test(data: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut enc = xz2::write::XzEncoder::new(Vec::new(), 1);
    enc.write_all(data).unwrap();
    enc.finish().unwrap()
}

#[cfg(test)]
pub fn compress_zstd_for_test(data: &[u8]) -> Vec<u8> {
    zstd::stream::encode_all(data, 1).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn xz_and_zstd_roundtrip() {
        let payload: Vec<u8> = (0..100_000).map(|i| (i % 251) as u8).collect();

        let xz = compress_xz_for_test(&payload);
        let mut decoded = Vec::new();
        DecompressReader::new(Cursor::new(xz), Compression::Xz)
            .unwrap()
            .read_to_end(&mut decoded)
            .unwrap();
        assert_eq!(decoded, payload);

        let zst = compress_zstd_for_test(&payload);
        let mut decoded = Vec::new();
        DecompressReader::new(Cursor::new(zst), Compression::Zstd)
            .unwrap()
            .read_to_end(&mut decoded)
            .unwrap();
        assert_eq!(decoded, payload);
    }

    #[test]
    fn rejects_truncated_streams() {
        let payload = b"hello world repeated repeated repeated".repeat(100);

        let mut xz = compress_xz_for_test(&payload);
        xz.truncate(xz.len() / 2);
        let mut out = Vec::new();
        assert!(DecompressReader::new(Cursor::new(xz), Compression::Xz)
            .unwrap()
            .read_to_end(&mut out)
            .is_err());

        let mut zst = compress_zstd_for_test(&payload);
        zst.truncate(zst.len() / 2);
        let mut out = Vec::new();
        assert!(DecompressReader::new(Cursor::new(zst), Compression::Zstd)
            .unwrap()
            .read_to_end(&mut out)
            .is_err());
    }
}
