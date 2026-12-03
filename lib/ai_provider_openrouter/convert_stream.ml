open Jsonkit.Primitives

type tool_call_state = {
  id : string;
  name : string;
}

type delta_tool_call_function_json = {
  name : string option; [@json.default None]
  arguments : string option; [@json.default None]
}
[@@deriving of_json]

type delta_tool_call_json = {
  index : int;
  id : string option; [@json.default None]
  function_ : delta_tool_call_function_json option; [@json.key "function"] [@json.default None]
}
[@@deriving of_json]

type delta_json = {
  content : string option; [@json.default None]
  reasoning : string option; [@json.default None]
  reasoning_details : Convert_response.reasoning_detail_json list; [@json.default []]
  tool_calls : delta_tool_call_json list; [@json.default []]
  (* option, not bare list: some OpenAI-compatible servers (e.g. vLLM) send an
     explicit [null] here; OpenAI's own client types it Optional[List[...]]. *)
  annotations : Convert_response.annotation_json list option; [@json.default None]
}
[@@deriving of_json]

type choice_json = {
  index : int; [@json.default 0]
  delta : delta_json;
  finish_reason : string option; [@json.default None]
}
[@@deriving of_json]

type chunk_json = {
  id : string option; [@json.default None]
  model : string option; [@json.default None]
  provider : string option; [@json.default None]
  choices : choice_json list; [@json.default []]
  usage : Convert_usage.openrouter_usage option; [@json.default None]
  images : Convert_response.image_json list; [@json.default []]
}
[@@deriving of_json]

let empty_usage = { Ai_provider.Usage.input_tokens = 0; output_tokens = 0; total_tokens = None }

let response_info_of_event (event : Sse.event) =
  if String.equal event.data "[DONE]" then None
  else (
    try
      let body = Yojson.Basic.from_string event.data in
      let chunk = chunk_json_of_json body in
      match chunk.choices, chunk.id, chunk.model with
      | [], _, _ | _, None, None -> None
      | _ :: _, id, model -> Some { Ai_provider.Generate_result.id; model; headers = []; body }
    with Yojson.Json_error _ | Jsonkit.Of_json_error _ -> None)

let response_info events =
  let events = Lwt_stream.clone events in
  let rec find () =
    let%lwt event = Lwt_stream.get events in
    match event with
    | None -> Lwt.return_none
    | Some event ->
    match response_info_of_event event with
    | Some info -> Lwt.return_some info
    | None -> find ()
  in
  find ()

(* Yields the events left in [events], then fails with [exn]. *)
let fail_after_events exn events =
  let failed = ref false in
  Lwt_stream.from (fun () ->
    match !failed with
    | true -> Lwt.return_none
    | false ->
    match%lwt Lwt_stream.get events with
    | Some _ as event -> Lwt.return event
    | None ->
      failed := true;
      Lwt.fail exn)

(* The response info is read from a clone of [events]. When that read fails,
   [events] keeps the events read so far but would then end silently, so the
   failure is replayed after them for the converter to report as an [Error]
   part, as Anthropic and OpenAI do. *)
let peek_response_info events =
  try%lwt
    let%lwt info = response_info events in
    Lwt.return (info, events)
  with
  | Lwt.Canceled as exn -> Lwt.fail exn
  | exn -> Lwt.return (None, fail_after_events exn events)

(** Extract an error message from a streaming error chunk and emit error + finish. *)
let process_error_chunk ~push ~emit_finish fields =
  let error_json = Option.value (List.assoc_opt "error" fields) ~default:(`Assoc fields) in
  let error = Openrouter_error.of_error_json error_json in
  push (Some (Ai_provider.Stream_part.Error { error }));
  emit_finish Ai_provider.Finish_reason.Error

(** Emit reasoning stream parts from structured reasoning_details with legacy fallback. *)
let process_reasoning_deltas ~push ~has_encrypted_reasoning (delta : delta_json) =
  match delta.reasoning_details with
  | _ :: _ as details ->
    List.iter
      (fun (d : Convert_response.reasoning_detail_json) ->
        match d.type_ with
        | "reasoning.text" ->
          Stdlib.Option.iter
            (fun text ->
              push
                (Some
                   (Ai_provider.Stream_part.Reasoning
                      { text; signature = d.signature; provider_options = Ai_provider.Provider_options.empty })))
            d.text
        | "reasoning.encrypted" ->
          (* Encrypted reasoning is preserved for roundtripping only;
             it does not produce a visible reasoning delta (matches upstream). *)
          (match d.data with
          | Some data when String.length data > 0 -> has_encrypted_reasoning := true
          | Some _ | None -> ())
        | "reasoning.summary" ->
          Stdlib.Option.iter
            (fun summary ->
              push
                (Some
                   (Ai_provider.Stream_part.Reasoning
                      { text = summary; signature = None; provider_options = Ai_provider.Provider_options.empty })))
            d.summary
        | _ -> ())
      details
  | [] ->
    (* Fallback to legacy reasoning *)
    Stdlib.Option.iter
      (fun text ->
        push
          (Some
             (Ai_provider.Stream_part.Reasoning
                { text; signature = None; provider_options = Ai_provider.Provider_options.empty })))
      delta.reasoning

(** Process a single tool call delta: register new tool calls and emit argument deltas. *)
let process_tool_call_delta ~push ~has_tool_calls ~tool_calls (tc : delta_tool_call_json) =
  Stdlib.Option.iter
    (fun id ->
      has_tool_calls := true;
      let name =
        match tc.function_ with
        | Some { name = Some n; _ } -> n
        | Some { name = None; _ } | None -> ""
      in
      Hashtbl.replace tool_calls tc.index { id; name })
    tc.id;
  match tc.function_ with
  | Some { arguments = Some args; _ } when String.length args > 0 ->
    (match Hashtbl.find_opt tool_calls tc.index with
    | Some { id; name } ->
      push
        (Some
           (Ai_provider.Stream_part.Tool_call_delta
              { tool_call_type = "function"; tool_call_id = id; tool_name = name; args_text_delta = args }))
    | None -> ())
  | Some _ | None -> ()

let transform ?abort_signal events ~warnings =
  let tool_calls : (int, tool_call_state) Hashtbl.t = Hashtbl.create 4 in
  let is_first = ref true in
  let finished = ref false in
  let last_usage = ref None in
  let last_finish_reason = ref None in
  let has_tool_calls = ref false in
  let has_encrypted_reasoning = ref false in
  let annotation_index = ref 0 in
  let serving_provider = ref None in
  let stream, push = Lwt_stream.create () in
  let emit_start () =
    if !is_first then begin
      push (Some (Ai_provider.Stream_part.Stream_start { warnings }));
      is_first := false
    end
  in
  let finish_open_tool_calls () =
    Hashtbl.iter
      (fun _index (state : tool_call_state) ->
        push (Some (Ai_provider.Stream_part.Tool_call_finish { tool_call_id = state.id })))
      tool_calls;
    Hashtbl.clear tool_calls
  in
  let apply_finish_overrides (fr : Ai_provider.Finish_reason.t) =
    match !has_tool_calls, !has_encrypted_reasoning, fr with
    | true, true, Stop -> Ai_provider.Finish_reason.Tool_calls
    | true, _, Other _ -> Ai_provider.Finish_reason.Tool_calls
    | _ -> fr
  in
  let emit_finish reason =
    if not !finished then begin
      let usage =
        match !last_usage with
        | Some u -> Convert_usage.to_usage u
        | None -> empty_usage
      in
      let final_reason = apply_finish_overrides reason in
      (* The same metadata as [Convert_response.parse_response] gives. *)
      let provider_metadata =
        match !last_usage, !serving_provider with
        | None, None -> None
        | usage, provider ->
          let metadata =
            match usage with
            | Some u ->
              Ai_provider.Provider_options.set Convert_usage.Openrouter_usage (Convert_usage.to_metadata u)
                Ai_provider.Provider_options.empty
            | None -> Ai_provider.Provider_options.empty
          in
          Some
            (match provider with
            | Some p -> Ai_provider.Provider_options.set Convert_response.Openrouter_provider p metadata
            | None -> metadata)
      in
      push (Some (Ai_provider.Stream_part.Finish { finish_reason = final_reason; usage; provider_metadata }));
      finished := true
    end
  in
  Ai_provider.Stream_pump.pump ?abort_signal
    ~on_end:(fun () -> Stdlib.Option.iter emit_finish !last_finish_reason)
    ~provider:"openrouter" ~push
    (fun (evt : Sse.event) ->
      match String.equal evt.data "[DONE]" with
      | true ->
        finish_open_tool_calls ();
        let reason =
          match !last_finish_reason with
          | Some r -> r
          | None -> Ai_provider.Finish_reason.Stop
        in
        emit_finish reason
      | false ->
        let json = Yojson.Basic.from_string evt.data in
        (match json with
        | `Assoc fields when List.mem_assoc "error" fields -> process_error_chunk ~push ~emit_finish fields
        | _ ->
          let chunk = chunk_json_of_json json in
          emit_start ();
          Stdlib.Option.iter (fun provider -> serving_provider := Some provider) chunk.provider;
          Stdlib.Option.iter (fun u -> last_usage := Some u) chunk.usage;
          (* Images at chunk level *)
          List.iter
            (fun img ->
              match Convert_response.convert_image img with
              | Some (Ai_provider.Content.File { data; media_type }) ->
                push (Some (Ai_provider.Stream_part.File { data; media_type }))
              | Some _ | None -> ())
            chunk.images;
          (match List.nth_opt chunk.choices 0 with
          | None -> ()
          | Some choice ->
            let delta = choice.delta in
            process_reasoning_deltas ~push ~has_encrypted_reasoning delta;
            (* Text content. OpenRouter sends [content: ""] alongside each
               reasoning delta; pushing it would split the reasoning into
               one-delta parts. *)
            (match delta.content with
            | Some "" | None -> ()
            | Some text -> push (Some (Ai_provider.Stream_part.Text { text })));
            (* Tool calls *)
            List.iter (process_tool_call_delta ~push ~has_tool_calls ~tool_calls) delta.tool_calls;
            (* Annotations (url_citation -> Source parts) *)
            List.iter
              (fun a ->
                let idx = !annotation_index in
                incr annotation_index;
                match Convert_response.convert_annotation ~index:idx a with
                | Some (Ai_provider.Content.Source { source_type; id; url; title; provider_options }) ->
                  push (Some (Ai_provider.Stream_part.Source { source_type; id; url; title; provider_options }))
                | Some _ | None -> ())
              (Option.value ~default:[] delta.annotations);
            (* Finish reason -- stored, and emitted once the stream ends: the
               usage comes in a later chunk. *)
            Stdlib.Option.iter
              (fun reason ->
                last_finish_reason := Some (Convert_response.map_finish_reason (Some reason));
                finish_open_tool_calls ())
              choice.finish_reason)))
    events;
  stream
