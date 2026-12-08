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
