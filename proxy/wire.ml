(* Messages: the header of the Qubes GUI protocol (type, window, length; 32
   bits each, little endian), on the link to dom0 and on the one to the bridge
   in the backend qube. See backend/proto/src/lib.rs for the latter. *)

open Lwt.Infix

exception Closed
exception Violation of string

let violation fmt = Printf.ksprintf (fun s -> raise (Violation s)) fmt

(* Qubes GUI protocol *)
let keypress = 124
let button = 125
let motion = 126
let crossing = 127
let focus = 128
let create = 130
let destroy = 131
let map = 132
let configure = 134
let shmimage = 136
let close = 137
let clipboard_req = 139
let clipboard_data = 140
let wmname = 141
let keymap_notify = 142
let window_hints = 144
let window_flags = 145
let wmclass = 146
let window_dump = 147
let cursor = 148

(* gvpool's own *)
let activate = 0x2002
let safer = 0x2003
let hello = 0x3001
let grants = 0x3002
let busy = 0x3003
let busy_alarm = 1

(* files *)
let in_begin = 0x4001
let in_data = 0x4002
let in_ack = 0x4003
let in_reply = 0x4004
let out_begin = 0x4011
let out_data = 0x4012
let out_ack = 0x4013
let out_reply = 0x4014
let file_window = 131_072
let max_file_data = 16_384
let max_file_reply = 4096

let header_size = 12
let max_clipboard = 256_000

let u32 s i = Int32.to_int (String.get_int32_le s (i * 4)) land 0xffff_ffff
let i32 s i = Int32.to_int (String.get_int32_le s (i * 4))

let words l =
  let b = Bytes.create (4 * List.length l) in
  List.iteri (fun i v -> Bytes.set_int32_le b (i * 4) (Int32.of_int v)) l;
  Bytes.unsafe_to_string b

(* There is one window; its number is 1. *)
let message ty body = words [ ty; 1; String.length body ] ^ body

(* A string in a field of n bytes that ends with at least one zero byte. *)
let field n s =
  let b = Bytes.make n '\000' in
  Bytes.blit_string s 0 b 0 (min (String.length s) (n - 1));
  Bytes.unsafe_to_string b

(* The title of a window in dom0. The mark in front of it comes from the proxy,
   so no browser can leave it out. Cut between two characters, not within one. *)
let window_title s =
  let s = "[FM] " ^ s in
  let rec cut i = if i > 0 && Char.code s.[i] land 0xc0 = 0x80 then cut (i - 1) else i in
  field 128 (if String.length s < 128 then s else String.sub s 0 (cut 127))

(* A byte stream that is read in exact pieces. *)
module Reader = struct
  type t = {
    more : unit -> string option Lwt.t;
    mutable buf : string;
    mutable pos : int;
  }

  let create more = { more; buf = ""; pos = 0 }

  let rec exactly t n =
    let have = String.length t.buf - t.pos in
    if have >= n then (
      let s = String.sub t.buf t.pos n in
      t.pos <- t.pos + n;
      Lwt.return s)
    else
      t.more () >>= function
      | None -> Lwt.fail Closed
      | Some d ->
          t.buf <- String.sub t.buf t.pos have ^ d;
          t.pos <- 0;
          exactly t n

  (* [allowed ty] is the longest body a message of this type may have. *)
  let message t ~allowed =
    exactly t header_size >>= fun h ->
    let ty = u32 h 0 and len = u32 h 2 in
    match allowed ty with
    | Some n when len <= n -> exactly t len >|= fun body -> (ty, body)
    | Some n -> violation "message %d has %d bytes, more than %d" ty len n
    | None -> violation "message %d (%d bytes) is not expected" ty len
end
