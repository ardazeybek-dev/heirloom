import gleam/list
import gleam/result
import heirloom/bytes

@external(javascript, "./encoding_test_ffi.mjs", "decode")
fn decode(data: List(Int)) -> Result(String, String)

pub fn utf8_is_read_with_and_without_a_byte_order_mark_test() {
  let text = "güneş ışığı"
  let data = bytes.from_string(text)
  assert decode(data) == Ok(text)
  assert decode(list.append([0xEF, 0xBB, 0xBF], data)) == Ok(text)
}

pub fn utf16_with_a_byte_order_mark_is_read_test() {
  assert decode([0xFF, 0xFE, 0x5E, 0x01, 0x61, 0x00]) == Ok("Şa")
  assert decode([0xFE, 0xFF, 0x01, 0x5E, 0x00, 0x61]) == Ok("Şa")
}

pub fn unreadable_bytes_are_an_error_not_a_replacement_character_test() {
  // "güneş" as saved by an older Turkish editor (Windows-1254).
  assert result.is_error(decode([0x67, 0xFC, 0x6E, 0x65, 0xFE]))
  // UTF-16 cut in the middle of a character.
  assert result.is_error(decode([0xFF, 0xFE, 0x5E]))
}
