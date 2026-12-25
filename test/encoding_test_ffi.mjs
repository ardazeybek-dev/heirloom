import { decode_text } from "./heirloom_node_ffi.mjs";

export function decode(bytes) {
  return decode_text(Buffer.from(bytes.toArray()), "input");
}
