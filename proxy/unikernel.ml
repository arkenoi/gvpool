(* gvp-proxy: gives one sandboxed browser of the backend qube a window that
   belongs to a qube of its own.

   The pages of the picture are this unikernel's. It lends them to dom0 for
   reading and to the backend qube for writing, and never looks into them. Of
   what the backend says, only the messages in [from_bridge] pass, each
   checked and written anew: dom0 never reads a byte the backend chose
   without that.

   It is a disposable: the shortcut in dom0's menu makes a new one and calls
   qubes.StartApp+tor-browser in it. That call asks the backend for a browser
   and lasts as long as the browser does; then this qube is gone too. Until
   the call it does nothing but answer, so Qubes can start it in advance and
   pause it for as long as it likes (preload-dispvm-max). *)

open Lwt.Infix
open Wire
module Export = Xen_os.Xen.Export
module Gntref = Xen_os.Xen.Gntref

let src = Logs.Src.create "gvp" ~doc:"display proxy"

module Log = (val Logs.src_log src : Logs.LOG)

let service = "gvp.Display"
let shortcut = "tor-browser"

(* The backend can be off, or just on its way out after the last browser;
   for so long a new one is asked for. *)
let patience = 90.
let bridge_protocol = 1

(* 1.8; dom0's daemon takes the lower one of this and its own *)
let gui_protocol = 0x1_0008
let gui_port = Result.get_ok (Vchan.Port.of_string "6000")
let max_width = 7680
let max_height = 4320
let min_width = 200
let min_height = 100

let seconds () = Int64.to_float (Mirage_mtime.elapsed_ns ()) /. 1e9

(* ---- the picture ---- *)

type picture = { width : int; height : int; for_dom0 : int list; for_backend : int list }

let grant ~domid ~writable pages =
  Export.get_n (List.length pages) >|= fun refs ->
  List.iter2 (fun r p -> Export.grant_access ~domid ~writable r p) refs pages;
  List.map (fun r -> Int32.to_int (Gntref.to_int32 r)) refs

exception No_memory

let picture ~backend width height =
  let n = ((width * height * 4) + 4095) / 4096 in
  if Export.num_free_grants () < 2 * n then
    violation "%dx%d needs %d grants, there are %d" width height (2 * n) (Export.num_free_grants ());
  let pages = try Io_page.to_pages (Io_page.get n) with Out_of_memory -> raise No_memory in
  List.iter (fun p -> Cstruct.memset (Io_page.to_cstruct p) 0) pages;
  grant ~domid:0 ~writable:false pages >>= fun for_dom0 ->
  grant ~domid:backend ~writable:true pages >|= fun for_backend -> { width; height; for_dom0; for_backend }

(* ---- the two sides ---- *)

type gui = { write : string -> unit Lwt.t; screen : int * int }

(* One transfer of a file, in either direction: what Qubes' qubes.Filecopy
   says goes through unread. *)
type coming = {
  mutable credit : int;  (** what the session takes without an acknowledgement *)
  more_credit : unit Lwt_condition.t;
  reply : string Lwt.t;
  replied : string Lwt.u;
}

type going = {
  queue : string Queue.t;  (** for the other qube; an empty one: give up *)
  queued : unit Lwt_condition.t;
  mutable owed : int;  (** bytes that were not acknowledged yet *)
}

type t = {
  mutable picture : picture option;
  mutable link : (string -> unit Lwt.t) option;  (** the bridge, once it has the picture's pages *)
  unsent : string Queue.t;  (** from dom0, for the bridge *)
  mutable unsent_bytes : int;
  more_unsent : unit Lwt_condition.t;
  mutable gui : gui option;  (** dom0's GUI daemon, once it is there *)
  mutable shown : bool;  (** it knows the window *)
  mutable x : int;
  mutable y : int;
  mutable size : (int * int) option;  (** what of the picture the window shows *)
  mutable asked : int * int;  (** the window's size in dom0; it can be larger than the picture *)
  mutable title : string;
  mutable cursor : int;
  mutable paste_asked : bool;
  mutable coming : coming option;
  mutable going : going option;
  mutable last_click : float;
  mutable send : unit -> unit;  (** calls the other qube for [going] *)
  gui_came : unit Lwt_condition.t;
  notice_closed : unit Lwt_condition.t;
  mutable heard : int;  (** messages from the bridge so far *)
  silent : unit Lwt_condition.t;  (** it did not react to the user's closing, or reads nothing *)
}

let to_bridge t s =
  match t.link with
  | None -> Lwt.return_unit
  (* that it is gone is noticed where its messages are read *)
  | Some write -> Lwt.catch (fun () -> write s) (function Closed -> Lwt.return_unit | e -> Lwt.reraise e)

(* What dom0 says waits here for the bridge, and nobody waits for that: a
   backend that is gone or does not read must not keep the user's closing
   from being seen. When much is waiting, pointer motion is left out (a click
   names its position again) and nothing else. With so much unread that the
   browser cannot be just slow, the window ends. *)
let motion_limit = 4096
let unsent_limit = 1_048_576

let queue_for_bridge t ty body =
  if ty <> motion || t.unsent_bytes < motion_limit then (
    let s = message ty body in
    Queue.push s t.unsent;
    t.unsent_bytes <- t.unsent_bytes + String.length s;
    Lwt_condition.signal t.more_unsent ();
    if t.unsent_bytes > unsent_limit then Lwt_condition.broadcast t.silent ())

let rec send_unsent t =
  match Queue.take_opt t.unsent with
  | None -> Lwt_condition.wait t.more_unsent >>= fun () -> send_unsent t
  | Some s ->
      t.unsent_bytes <- t.unsent_bytes - String.length s;
      to_bridge t s >>= fun () -> send_unsent t

let to_gui t ty body =
  match t.gui with
  | None -> Lwt.return_unit
  | Some g -> Lwt.catch (fun () -> g.write (message ty body)) (function Closed -> Lwt.return_unit | e -> Lwt.reraise e)

let show t (w, h) =
  match (t.gui, t.picture) with
  | None, _ | _, None -> Lwt.return_unit
  | Some { screen = sw, sh; _ }, Some p ->
      t.x <- max 0 ((sw - w) / 2);
      t.y <- max 0 ((sh - h) / 2);
      t.asked <- (w, h);
      t.shown <- true;
      let all =
        [
          (create, words [ t.x; t.y; w; h; 0; 0 ]);
          (wmclass, field 64 "tor-browser" ^ field 64 "Navigator");
          (wmname, field 128 t.title);
          (* PMinSize, PMaxSize *)
          (window_hints, words [ 16 lor 32; min_width; min_height; p.width; p.height; 0; 0; 0; 0 ]);
          (* The whole picture whatever the window's size: dom0 shows its
             upper left part, and resizing needs no new grants. *)
          (window_dump, words (0 :: p.width :: p.height :: 24 :: p.for_dom0));
          (map, words [ 0; 0 ]);
          (cursor, words [ t.cursor ]);
          (shmimage, words [ 0; 0; w; h ]);
        ]
      in
      Lwt_list.iter_s (fun (ty, body) -> to_gui t ty body) all

(* ---- backend -> dom0 ---- *)

let from_bridge ty =
  if ty = shmimage then Some 16
  else if ty = configure then Some 20
  else if ty = wmname then Some 128
  else if ty = cursor then Some 4
  else if ty = window_flags then Some 8
  else if ty = clipboard_data then Some max_clipboard
  else if ty = busy || ty = out_begin then Some 0
  else if ty = in_ack then Some 4
  else if ty = in_reply then Some max_file_reply
  else if ty = out_data then Some max_file_data
  else None

exception Busy

let exact ty body n = if String.length body <> n then violation "message %d has %d bytes instead of %d" ty (String.length body) n

(* A click on the button for it was just passed on. This keeps a browser that
   was taken over from asking again and again; what is sent and where to, the
   user decides in dom0's question, as with any other qube. *)
let click_counts = 5.

let tr_in = ref 0 and tr_out = ref 0 and tr_ack = ref 0 and tr_st = ref "-" and tr_rd = ref "-"
let file_message t (ty, body) =
  (if ty = in_ack then (
     exact ty body 4;
     match t.coming with
     | Some c ->
         c.credit <- min file_window (c.credit + u32 body 0);
         Lwt_condition.broadcast c.more_credit ()
     | None -> ())
   else if ty = in_reply then (
     match t.coming with
     | Some c ->
         t.coming <- None;
         Lwt.wakeup_later c.replied body
     | None -> ())
   else if ty = out_data then
     match t.going with
     | Some g ->
         tr_in := !tr_in + String.length body;
         g.owed <- g.owed + String.length body;
         if g.owed > file_window then violation "more of a file than was asked for";
         Queue.push body g.queue;
         Lwt_condition.broadcast g.queued ()
     | None -> () (* the call has ended meanwhile *));
  if ty <> out_begin then Lwt.return_unit
  else if t.going <> None then violation "two files at once"
  else if seconds () -. t.last_click > click_counts then to_bridge t (message out_reply "")
  else (
    t.last_click <- neg_infinity;
    t.going <- Some { queue = Queue.create (); queued = Lwt_condition.create (); owed = 0 };
    t.send ();
    Lwt.return_unit)

let within picture (w, h) = (max 1 (min w picture.width), max 1 (min h picture.height))

let bridge_message t picture (ty, body) =
  let exact = exact ty body in
  if ty = busy then Lwt.fail Busy
  else if ty = shmimage then (
    exact 16;
    match t.size with
    | Some (w, h) when t.shown ->
        let x0 = max 0 (i32 body 0) and y0 = max 0 (i32 body 1) in
        let x1 = min w (i32 body 0 + u32 body 2) and y1 = min h (i32 body 1 + u32 body 3) in
        if x1 > x0 && y1 > y0 then to_gui t shmimage (words [ x0; y0; x1 - x0; y1 - y0 ]) else Lwt.return_unit
    | _ -> Lwt.return_unit)
  else if ty = configure then (
    exact 20;
    let w = u32 body 2 and h = u32 body 3 in
    if w < 1 || h < 1 || w > picture.width || h > picture.height then violation "window size %dx%d" w h;
    t.size <- Some (w, h);
    if not t.shown then show t (w, h)
    else (
      (* The position is always the last one of dom0's daemon: it waits for
         that as an answer, and the browser has no say in it. It waits for
         its size as well, and would ask again and again if it got the
         smaller one of the picture. *)
      if within picture t.asked <> (w, h) then t.asked <- (w, h);
      to_gui t configure (words [ t.x; t.y; fst t.asked; snd t.asked; 0 ])))
  else if ty = wmname then (
    exact 128;
    let s = match String.index_opt body '\000' with Some i -> String.sub body 0 i | None -> String.sub body 0 127 in
    t.title <- String.map (fun c -> if c < ' ' || c = '\127' then ' ' else c) s;
    if t.shown then to_gui t wmname (field 128 t.title) else Lwt.return_unit)
  else if ty = cursor then (
    exact 4;
    let c = u32 body 0 in
    t.cursor <- (if c >= 0x100 && c < 0x19a then c else 0);
    if t.shown then to_gui t cursor (words [ t.cursor ]) else Lwt.return_unit)
  else if ty = window_flags then (
    exact 8;
    let set = u32 body 0 land 7 in
    let unset = u32 body 1 land 3 land lnot set in
    if t.shown then to_gui t window_flags (words [ set; unset ]) else Lwt.return_unit)
  else if ty >= in_begin then file_message t (ty, body)
  else if t.paste_asked then (
    (* clipboard: only what the user asked for in dom0, once *)
    t.paste_asked <- false;
    to_gui t clipboard_data body)
  else Lwt.return_unit

let rec serve_bridge t picture reader =
  Reader.message reader ~allowed:from_bridge >>= fun m ->
  t.heard <- t.heard + 1;
  bridge_message t picture m >>= fun () -> serve_bridge t picture reader

(* ---- dom0 -> backend ---- *)

(* dom0's daemon is trusted; the limit only keeps a mistake from eating all memory. *)
let from_gui _ = Some 262_144

let forwarded = [ keypress; button; motion; crossing; focus; close; keymap_notify; window_flags; clipboard_data ]

(* A backend that was killed does not end its connections, and a browser can
   hang. One that wants to ask something first paints, so it is heard. *)
let close_patience = 15_000_000_000L

let expect_reaction t =
  let before = t.heard in
  Lwt.async (fun () ->
      Mirage_sleep.ns close_patience >|= fun () -> if t.heard = before then Lwt_condition.broadcast t.silent ())

let gui_message t (ty, body) =
  match (t.link, t.picture) with
  | Some _, Some picture ->
      if ty = configure then (
        t.x <- i32 body 0;
        t.y <- i32 body 1;
        t.asked <- (max 1 (u32 body 2), max 1 (u32 body 3));
        let w, h = within picture t.asked in
        Lwt.return (queue_for_bridge t configure (words [ t.x; t.y; w; h; 0 ])))
      else if ty = clipboard_req then (
        t.paste_asked <- true;
        Lwt.return (queue_for_bridge t ty ""))
      else if ty = clipboard_data && String.length body > max_clipboard then Lwt.return_unit
      else if List.mem ty forwarded then (
        if ty = close then expect_reaction t;
        if ty = button then t.last_click <- seconds ();
        Lwt.return (queue_for_bridge t ty body))
      else Lwt.return_unit
  | None, Some _ when t.shown ->
      (* a notice: it can be moved and closed *)
      if ty = close then Lwt.return (Lwt_condition.broadcast t.notice_closed ())
      else if ty = configure then to_gui t configure (words [ i32 body 0; i32 body 1; u32 body 2; u32 body 3; 0 ])
      else Lwt.return_unit
  | _ -> Lwt.return_unit

let vchan_reader flow =
  Reader.create (fun () ->
      Vchan_xen.read flow >|= function Ok (`Data d) -> Some (Cstruct.to_string d) | Ok `Eof | Error _ -> None)

let vchan_write flow s = Vchan_xen.write flow (Cstruct.of_string s) >>= function Ok () -> Lwt.return_unit | Error _ -> Lwt.fail Closed

(* This is the moment the browser is handed out: somebody wants it, the
   bridge has the picture's pages, and dom0 is there to show the window. The
   backend answers with the window's size, and the window is made from that.
   Said again when dom0's daemon comes back or the layout changes. *)
let activate_browser t ~layout =
  match (t.link, t.gui) with
  | Some _, Some _ -> Lwt.return (queue_for_bridge t activate (layout ()))
  | _ -> Lwt.return_unit

(* Serves dom0's GUI daemon, one connection after the other: when it is
   restarted, the window comes back. *)
let rec serve_gui t ~layout =
  Vchan_xen.server ~domid:0 ~port:gui_port ~read_size:4096 ~write_size:4096 () >>= fun flow ->
  Log.info (fun f -> f "GUI daemon is here");
  let lock = Lwt_mutex.create () in
  let write s = Lwt.protected (Lwt_mutex.with_lock lock (fun () -> vchan_write flow s)) in
  let session () =
    write (words [ gui_protocol ]) >>= fun () ->
    let reader = vchan_reader flow in
    Reader.exactly reader 4 >>= fun version ->
    Reader.exactly reader 16 >>= fun xconf ->
    Log.info (fun f -> f "protocol %#x, screen %dx%d" (u32 version 0) (u32 xconf 0) (u32 xconf 1));
    t.gui <- Some { write; screen = (u32 xconf 0, u32 xconf 1) };
    Lwt_condition.broadcast t.gui_came ();
    activate_browser t ~layout >>= fun () ->
    let rec loop () = Reader.message reader ~allowed:from_gui >>= gui_message t >>= loop in
    loop ()
  in
  Lwt.catch session (function Closed -> Lwt.return_unit | e -> Lwt.reraise e) >>= fun () ->
  Log.info (fun f -> f "GUI daemon is gone");
  t.gui <- None;
  t.shown <- false;
  Vchan_xen.close flow >>= fun () -> serve_gui t ~layout

(* ---- start ---- *)

(* The backend qube runs the service; dom0's policy decides which one it is,
   and its domain id comes from dom0 as well. *)
let call_backend qrexec =
  let result, wake = Lwt.wait () in
  let client = function
    | `Ok flow ->
        Lwt.wakeup wake (Ok flow);
        Lwt.return_unit
    | `Permission_denied ->
        Lwt.wakeup wake (Error "refused by policy");
        Lwt.return_unit
    | `Closed ->
        Lwt.wakeup wake (Error "closed");
        Lwt.return_unit
    | `Error e ->
        Lwt.wakeup wake (Error e);
        Lwt.return_unit
  in
  Qubes.RExec.qrexec qrexec ~vm:"@default" ~service client >>= function `Ok -> result | `Closed -> Lwt.return (Error "no qrexec")

let bridge_reader flow =
  let rec more () =
    Qubes.RExec.Client_flow.read flow >>= function
    | `Stdout "" | `Stderr _ -> more ()
    | `Stdout s -> Lwt.return (Some s)
    | `Eof | `Exit_code _ -> Lwt.return None
  in
  Reader.create more

(* ---- files ---- *)

let rec in_pieces n s f =
  if String.length s <= n then f s else f (String.sub s 0 n) >>= fun () -> in_pieces n (String.sub s n (String.length s - n)) f

(* Another qube copies something in: a call of qubes.Filecopy, which dom0 has
   allowed, usually by asking the user. *)
let receive t ~from flow =
  let reply, replied = Lwt.wait () in
  let c = { credit = file_window; more_credit = Lwt_condition.create (); reply; replied } in
  let rec put s =
    if not (match t.coming with Some c' -> c' == c | None -> false) then fst (Lwt.wait ()) (* answered already *)
    else if c.credit < String.length s then Lwt_condition.wait c.more_credit >>= fun () -> put s
    else (
      c.credit <- c.credit - String.length s;
      to_bridge t (message in_data s))
  in
  let rec pump () =
    Qubes.RExec.Flow.read flow >>= function
    | `Ok "" -> pump ()
    | `Ok s -> in_pieces max_file_data s put >>= pump
    | `Eof -> put "" >>= fun () -> fst (Lwt.wait ())
  in
  t.coming <- Some c;
  to_bridge t (message in_begin from) >>= fun () ->
  Lwt.pick [ c.reply; pump () ] >>= fun answer -> Qubes.RExec.Flow.write flow answer >|= fun () -> if answer = "" then 1 else 0

(* The user sends a file: dom0 asks which qube it is for. *)
let send_file t qrexec =
  tr_in := 0; tr_out := 0; tr_ack := 0;
  let rec tick n = if n = 0 then Lwt.return_unit else (
    Log.warn (fun f -> f "FILEOUT in %d out %d ack %d write %s read %s going %b" !tr_in !tr_out !tr_ack !tr_st !tr_rd (t.going <> None));
    Mirage_sleep.ns 1_000_000_000L >>= fun () -> tick (n - 1)) in
  Lwt.async (fun () -> tick 12);
  match t.going with
  | None -> Lwt.return_unit
  | Some g ->
      let finished, finish = Lwt.wait () in
      let rec write flow =
        match Queue.take_opt g.queue with
        | None -> tr_st := "empty"; Lwt_condition.wait g.queued >>= fun () -> write flow
        | Some "" -> tr_st := "giveup"; Lwt.return_unit
        | Some s -> (
            tr_st := "writing " ^ string_of_int (String.length s);
            Qubes.RExec.Client_flow.write flow s >>= function
            | `Eof -> fst (Lwt.wait ()) (* the answer can still come *)
            | `Ok () ->
                g.owed <- g.owed - String.length s;
                tr_out := !tr_out + String.length s; tr_st := "acking";
                if match t.going with Some g' -> g' == g | None -> false then to_bridge t (message out_ack (words [ String.length s ])) >>= fun () -> (tr_ack := !tr_ack + String.length s; write flow)
                else Lwt.return_unit)
      in
      let rec read flow =
        tr_rd := "reading";
        Qubes.RExec.Client_flow.read flow >>= fun r -> tr_rd := (match r with `Stdout s -> "out " ^ string_of_int (String.length s) | `Stderr _ -> "err" | `Eof -> "eof" | `Exit_code _ -> "exit"); match r with
        | `Stdout "" | `Stderr _ -> read flow
        | `Stdout s -> in_pieces max_file_reply s (fun s -> to_bridge t (message out_reply s)) >>= fun () -> read flow
        | `Eof | `Exit_code _ -> Lwt.return_unit
      in
      let failed e =
        Log.warn (fun f -> f "sending a file: %s" (Printexc.to_string e));
        Lwt.return_unit
      in
      (* It runs in a thread of its own: what the other qube makes fail here
         would end the unikernel. *)
      let client r =
        Lwt.catch
          (fun () ->
            match r with
            | `Ok flow -> Lwt.pick [ write flow; read flow ]
            | `Permission_denied | `Closed | `Error _ -> Lwt.return_unit)
          failed
        >|= fun () -> Lwt.wakeup_later finish ()
      in
      Lwt.catch
        (fun () -> Qubes.RExec.qrexec qrexec ~vm:"@default" ~service:"qubes.Filecopy" client >>= function `Ok -> finished | `Closed -> Lwt.return_unit)
        failed
      >>= fun () ->
      t.going <- None;
      to_bridge t (message out_reply "")

(* ---- one browser, from the click to its end ---- *)

type ending =
  | Over  (** it was shown and has been closed *)
  | Not_there of string  (** no backend that answers: worth another try *)
  | Failed of string  (** what the user is told *)

let browse t qrexec ~layout =
  call_backend qrexec >>= function
  | Error e -> Lwt.return (Not_there e)
  | Ok flow ->
      let reader = bridge_reader flow in
      let lock = Lwt_mutex.create () in
      (* A long message goes out in pieces. An [Lwt.pick] may give up waiting
         for it, but it is written to its end all the same: otherwise the
         backend would take the next one for the rest of it. *)
      let write s =
        Lwt.protected
          (Lwt_mutex.with_lock lock (fun () ->
               Qubes.RExec.Client_flow.write flow s >>= function `Ok () -> Lwt.return_unit | `Eof -> Lwt.fail Closed))
      in
      let hello () =
        Reader.message reader ~allowed:(fun ty -> if ty = hello then Some 12 else None) >|= fun (ty, body) ->
        exact ty body 12;
        let version = u32 body 0 and w = u32 body 1 and h = u32 body 2 in
        if version <> bridge_protocol then violation "bridge speaks version %d" version;
        if w < min_width || h < min_height || w > max_width || h > max_height then violation "picture of %dx%d" w h;
        (w, h)
      in
      (* A backend that is going away ends the call here. Later than this
         there is no second try: the pages are lent already. *)
      Lwt.catch (fun () -> hello () >|= Option.some) (function Closed -> Lwt.return None | e -> Lwt.reraise e) >>= (function
      | None -> Lwt.return (Not_there "closed")
      | Some (w, h) ->
          let backend = Qubes.RExec.Client_flow.peer flow in
          picture ~backend w h >>= fun picture ->
          Xen_os.Xs.make () >>= fun xs ->
          Xen_os.Xs.(immediate xs (fun h -> read h "domid")) >>= fun self ->
          write (message grants (words (int_of_string self :: picture.for_backend))) >>= fun () ->
          Log.info (fun f -> f "ready: %dx%d for domain %d" w h backend);
          t.picture <- Some picture;
          t.link <- Some write;
          Lwt.catch
            (fun () ->
              activate_browser t ~layout >>= fun () ->
              Lwt.pick
                [ serve_bridge t picture reader; send_unsent t; (Lwt_condition.wait t.silent >>= fun () -> Lwt.fail Closed) ])
            (function
              | Closed -> Lwt.return (if t.size <> None then Over else Failed "the browser did not start")
              | Busy -> Lwt.return (Failed "all browsers are in use, or memory is short")
              | e -> Lwt.reraise e))

let rec browse_until t qrexec ~layout stop =
  Lwt.catch
    (fun () -> browse t qrexec ~layout)
    (function
      | Closed -> Lwt.return (Failed "the browser did not start")
      | Violation s ->
          Log.err (fun f -> f "backend broke the protocol: %s" s);
          Lwt.return (Failed "the browser had to be stopped")
      | No_memory -> Lwt.return (Failed "the screens need more memory than this proxy has; run install.sh again with --proxy-mib")
      | e -> Lwt.reraise e)
  >>= function
  | Not_there e when seconds () < stop ->
      Log.info (fun f -> f "%s: %s; trying again" service e);
      Mirage_sleep.ns 1_000_000_000L >>= fun () -> browse_until t qrexec ~layout stop
  | Not_there e ->
      Log.err (fun f -> f "%s: %s" service e);
      Lwt.return (Failed "the backend does not answer")
  | (Over | Failed _) as e -> Lwt.return e

(* The menu shows no errors, so a small empty window does, in its title. *)
let notice t text =
  let width = 640 and height = 100 in
  let pages = Io_page.to_pages (Io_page.get (((width * height * 4) + 4095) / 4096)) in
  List.iter (fun p -> Cstruct.memset (Io_page.to_cstruct p) 0x30) pages;
  (if t.shown then to_gui t destroy "" else Lwt.return_unit) >>= fun () ->
  grant ~domid:0 ~writable:false pages >>= fun for_dom0 ->
  t.shown <- false;
  t.link <- None;
  t.picture <- Some { width; height; for_dom0; for_backend = [] };
  t.title <- "Fata Morgana: " ^ text;
  t.cursor <- 0;
  let rec keep_shown () = show t (width, height) >>= fun () -> Lwt_condition.wait t.gui_came >>= keep_shown in
  Lwt.pick [ keep_shown (); Lwt_condition.wait t.notice_closed; Mirage_sleep.ns 60_000_000_000L ]

(* ---- what dom0 calls here ---- *)

type wish = { wanted : unit Lwt.t; want : unit Lwt.u; code : int Lwt.t; finish : int Lwt.u }

let wish () =
  let wanted, want = Lwt.wait () and code, finish = Lwt.wait () in
  { wanted; want; code; finish }

(* "QUBESRPC service+argument caller". Qubes' own calls at the start of a
   qube need a yes; there is nothing here to wait for. *)
let handler wish ~receive ~user:_ cmd flow =
  let refuse why = Qubes.RExec.Flow.ewritef flow "%s" why >|= fun () -> 1 in
  let name, arg, caller =
    match String.split_on_char ' ' cmd with
    | "QUBESRPC" :: s :: rest -> (
        let caller = match rest with c :: _ -> c | [] -> "" in
        match String.index_opt s '+' with
        | Some i -> (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1), caller)
        | None -> (s, "", caller))
    | _ -> ("", "", "")
  in
  match name with
  | "qubes.WaitForRunningSystem" | "qubes.WaitForSession" | "qubes.SetDateTime" -> Lwt.return 0
  | "qubes.StartApp" when arg <> shortcut -> refuse "this qube has only the application tor-browser"
  | "qubes.StartApp" when not (Lwt.is_sleeping wish.wanted) -> refuse "this qube has a browser; every further one needs a new disposable"
  | "qubes.StartApp" ->
      Lwt.wakeup_later wish.want ();
      (* qvm-run removes a disposable when its command ends *)
      wish.code
  | "qubes.Filecopy" -> (
      match receive with
      | { contents = Some receive } when String.length caller <= 64 -> receive ~from:caller flow
      | _ -> refuse "there is no browser here yet")
  | _ ->
      Log.warn (fun f -> f "refused: %S" cmd);
      refuse "not a service of this qube"

let run () =
  let wish = wish () and receiver = ref None in
  Qubes.RExec.connect ~domid:0 () >>= fun qrexec ->
  Lwt.async (fun () -> Qubes.RExec.listen qrexec ~handler:(handler wish ~receive:receiver) ());
  Qubes.DB.connect ~domid:0 () >>= fun db ->
  let layout () = Option.value ~default:"" (Qubes.DB.read db "/keyboard-layout") in
  let t =
    { picture = None; link = None; unsent = Queue.create (); unsent_bytes = 0; more_unsent = Lwt_condition.create ();
      gui = None; shown = false; x = 0; y = 0; size = None; asked = (0, 0); title = "Tor Browser"; cursor = 0;
      paste_asked = false; coming = None; going = None; last_click = neg_infinity; send = ignore; gui_came = Lwt_condition.create (); notice_closed = Lwt_condition.create ();
      heard = 0; silent = Lwt_condition.create () }
  in
  t.send <- (fun () -> Lwt.async (fun () -> send_file t qrexec));
  (* one after the other *)
  let turn = Lwt_mutex.create () in
  receiver :=
    Some
      (fun ~from flow ->
        Lwt_mutex.with_lock turn (fun () ->
            if t.shown && t.link <> None then receive t ~from flow
            else Qubes.RExec.Flow.ewritef flow "there is no browser here yet" >|= fun () -> 1));
  (* A changed layout is passed on, but only to a browser in use. *)
  let rec watch_layout old bindings =
    Qubes.DB.after db bindings >>= fun bindings ->
    let l = layout () in
    (if l <> old then activate_browser t ~layout else Lwt.return_unit) >>= fun () -> watch_layout l bindings
  in
  let app =
    wish.wanted >>= fun () ->
    Log.info (fun f -> f "a browser is wanted");
    browse_until t qrexec ~layout (seconds () +. patience) >>= function
    | Failed why ->
        Log.err (fun f -> f "%s" why);
        notice t why >|= fun () -> 1
    | Over | Not_there _ ->
        Log.info (fun f -> f "over");
        Lwt.return 0
  in
  Lwt.pick [ app; serve_gui t ~layout; watch_layout (layout ()) (Qubes.DB.bindings db) ] >>= fun code ->
  (if t.shown then to_gui t destroy "" else Lwt.return_unit) >>= fun () ->
  Lwt.wakeup_later wish.finish code;
  (* the caller is told before the qube ends *)
  Mirage_sleep.ns 1_000_000_000L

let start () =
  let stop = Xen_os.Lifecycle.await_shutdown_request () >|= fun _ -> () in
  let work =
    Lwt.catch run (fun e ->
        Log.err (fun f -> f "%s" (Printexc.to_string e));
        Lwt.return_unit)
  in
  Lwt.pick [ stop; work ]
