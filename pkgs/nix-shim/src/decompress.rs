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
#[path = "tests/decompress.rs"]
mod tests;
#[cfg(test)]
pub use tests::{compress_xz_for_test, compress_zstd_for_test};
