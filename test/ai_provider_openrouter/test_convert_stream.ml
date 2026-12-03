open Alcotest

let collect_stream stream =
  let parts = ref [] in
  Lwt_main.run (Lwt_stream.iter (fun part -> parts := part :: !parts) stream);
  List.rev !parts

let make_sse_event data = { Ai_provider_openrouter.Sse.event_type = ""; data }

let test_basic_text_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"id":"gen-1","model":"anthropic/claude-sonnet","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}]}|};
        make_sse_event {|{"choices":[{"index":0,"delta":{"content":" world"},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  match parts with
  | [ Stream_start _; Text { text = t1 }; Text { text = t2 }; Finish { finish_reason; provider_metadata; _ } ] ->
    (check string) "text1" "Hello" t1;
    (check string) "text2" " world" t2;
    (check string) "finish" "stop" (Ai_provider.Finish_reason.to_string finish_reason);
    let provider =
      Option.bind provider_metadata (fun metadata ->
        Ai_provider.Provider_options.find Ai_provider_openrouter.Convert_response.Openrouter_provider metadata)
    in
    (check (option string)) "serving provider" (Some "Anthropic") provider
  | _ -> fail "expected [Stream_start; Text; Text; Finish]"

(* OpenRouter sends the usage in a chunk after the finish reason. *)
let test_usage_after_finish_reason () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event {|{"choices":[{"index":0,"delta":{"content":"OK"},"finish_reason":"stop"}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":""},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2}}|};
        make_sse_event "[DONE]";
      ]
  in
  match List.rev (collect_stream (Ai_provider_openrouter.Convert_stream.transform events ~warnings:[])) with
  | Finish { usage; provider_metadata = Some metadata; _ } :: Text { text = "OK" } :: _ ->
    (check (pair int int)) "usage" (10, 2) (usage.input_tokens, usage.output_tokens);
    (check bool) "usage metadata without a serving provider" true
      (Option.is_some
         (Ai_provider.Provider_options.find Ai_provider_openrouter.Convert_usage.Openrouter_usage metadata))
  | _ -> fail "expected Text \"OK\" then Finish with usage metadata, with no empty Text"

(* The Finish part carries the cost of the last usage chunk, as the
   non-streaming response does. The usage is the one OpenRouter sent for a
   streamed request without BYOK. *)
let test_usage_cost_metadata () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"id":"gen-1","model":"openai/gpt-4o-mini","provider":"OpenAI","choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}|};
        make_sse_event
          {|{"id":"gen-1","provider":"OpenAI","choices":[{"index":0,"delta":{"content":""},"finish_reason":"stop"}]}|};
        make_sse_event
          {|{"id":"gen-1","provider":"OpenAI","choices":[],"usage":{"prompt_tokens":8,"completion_tokens":6,"total_tokens":14,"cost":0.0000038,"is_byok":false,"prompt_tokens_details":{"cached_tokens":0,"cache_write_tokens":0},"cost_details":{"upstream_inference_cost":0.0000038,"upstream_inference_prompt_cost":8E-7,"upstream_inference_completions_cost":0.000003},"completion_tokens_details":{"reasoning_tokens":0}}}|};
        make_sse_event "[DONE]";
      ]
  in
  match List.rev (collect_stream (Ai_provider_openrouter.Convert_stream.transform events ~warnings:[])) with
  | Finish { usage; provider_metadata = Some metadata; _ } :: _ ->
    (check (pair int int)) "usage" (8, 6) (usage.input_tokens, usage.output_tokens);
    (check (option string))
      "serving provider" (Some "OpenAI")
      (Ai_provider.Provider_options.find Ai_provider_openrouter.Convert_response.Openrouter_provider metadata);
    (match Ai_provider.Provider_options.find Ai_provider_openrouter.Convert_usage.Openrouter_usage metadata with
    | Some usage_metadata ->
      (check (option (float 0.))) "cost" (Some 0.0000038) usage_metadata.cost;
      (check (option (float 0.))) "upstream_inference_cost" (Some 0.0000038) usage_metadata.upstream_inference_cost;
      (check (option bool)) "is_byok" (Some false) usage_metadata.is_byok
    | None -> fail "expected openrouter usage metadata")
  | _ -> fail "expected the parts to end with a Finish part that carries metadata"

let test_response_info_skips_fallback_debug_chunks () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event {|{"id":"debug-1","model":"failed/model","provider":"Failed","choices":[]}|};
        make_sse_event
          {|{"id":"gen-1","model":"serving/model","provider":"Serving","choices":[{"index":0,"delta":{"content":"Hi"}}]}|};
      ]
  in
  match Lwt_main.run (Ai_provider_openrouter.Convert_stream.response_info events) with
  | Some { id; model; _ } ->
    (check (option string)) "response id" (Some "gen-1") id;
    (check (option string)) "serving model" (Some "serving/model") model;
    (check int) "source stream remains intact" 2 (List.length (Lwt_main.run (Lwt_stream.to_list events)))
  | None -> fail "expected serving response metadata"

let test_reasoning_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event {|{"choices":[{"index":0,"delta":{"reasoning":"Let me think..."},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"The answer is 42."},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":20}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  match parts with
  | [ Stream_start _; Reasoning { text = r }; Text { text = t }; Finish _ ] ->
    (check string) "reasoning" "Let me think..." r;
    (check string) "text" "The answer is 42." t
  | _ -> fail "expected [Stream_start; Reasoning; Text; Finish]"

let test_tool_call_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"get_weather","arguments":""}}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":"}}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"London\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":15,"completion_tokens":10}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  (* Stream_start, Tool_call_delta x2, Tool_call_finish, Finish *)
  let tool_deltas =
    List.filter
      (function
        | Ai_provider.Stream_part.Tool_call_delta _ -> true
        | _ -> false)
      parts
  in
  (check int) "tool call deltas" 2 (List.length tool_deltas);
  let finishes =
    List.filter
      (function
        | Ai_provider.Stream_part.Tool_call_finish _ -> true
        | _ -> false)
      parts
  in
  (check int) "tool call finishes" 1 (List.length finishes)

let test_done_signal () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event {|{"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}|};
        make_sse_event "[DONE]";
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let finish_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Finish _ -> true
        | _ -> false)
      parts
  in
  (check int) "one finish" 1 (List.length finish_parts)

let test_reasoning_details_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","text":"Thinking...","signature":"sig_abc"}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"Answer."},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":20}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  match parts with
  | [ Stream_start _; Reasoning { text = r; signature }; Text { text = t }; Finish _ ] ->
    (check string) "reasoning" "Thinking..." r;
    (check (option string)) "signature" (Some "sig_abc") signature;
    (check string) "text" "Answer." t
  | _ -> fail "expected [Stream_start; Reasoning; Text; Finish]"

let test_encrypted_reasoning_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.encrypted","data":"abc123"}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"Result."},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":3}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  (* Encrypted reasoning is skipped in visible stream parts (matches upstream).
     Only Stream_start, Text, and Finish should appear. *)
  let reasoning_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Reasoning _ -> true
        | _ -> false)
      parts
  in
  (check int) "no reasoning parts" 0 (List.length reasoning_parts);
  let text_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Text _ -> true
        | _ -> false)
      parts
  in
  (check int) "one text part" 1 (List.length text_parts)

let test_summary_reasoning_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"Brief summary"}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"Done."},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":3}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let reasoning_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Reasoning _ -> true
        | _ -> false)
      parts
  in
  (check int) "one reasoning part" 1 (List.length reasoning_parts);
  match reasoning_parts with
  | [ Reasoning { text } ] -> (check string) "summary" "Brief summary" text
  | _ -> fail "expected Reasoning with summary"

let test_error_chunk_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"error":{"message":"Rate limit exceeded","code":429,"metadata":{"error_type":"rate_limit_exceeded"}}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let error_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Error _ -> true
        | _ -> false)
      parts
  in
  (check int) "one error" 1 (List.length error_parts);
  (* Streaming errors carry no HTTP status, so status is derived from error.code (429 -> retryable).
     The body is a readable message with the error_type appended. *)
  (match error_parts with
  | [ Error { error = { kind = Api_error { status; body }; is_retryable; _ } } ] ->
    (check int) "error status from code" 429 status;
    (check bool) "retryable (429)" true is_retryable;
    (check string) "readable body" "Rate limit exceeded (rate_limit_exceeded)" body
  | _ -> fail "expected one Api_error stream part");
  let finish_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Finish _ -> true
        | _ -> false)
      parts
  in
  (check int) "one finish" 1 (List.length finish_parts);
  match finish_parts with
  | [ Finish { finish_reason; _ } ] ->
    (check string) "error finish" "error" (Ai_provider.Finish_reason.to_string finish_reason)
  | _ -> fail "expected Finish with error reason"

let test_finish_reason_override_encrypted_tool_calls_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.encrypted","data":"enc123"}]},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"search","arguments":"{}"}}]},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let finish_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Finish _ -> true
        | _ -> false)
      parts
  in
  (check int) "one finish" 1 (List.length finish_parts);
  match finish_parts with
  | [ Finish { finish_reason; _ } ] ->
    (check string) "overridden to tool_calls" "tool-calls" (Ai_provider.Finish_reason.to_string finish_reason)
  | _ -> fail "expected Finish with tool_calls reason"

let test_accumulated_finish_reason_on_done () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":"length"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}|};
        make_sse_event "[DONE]";
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let finish_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Finish _ -> true
        | _ -> false)
      parts
  in
  (* Only one finish — the chunk's finish_reason is used, [DONE] doesn't duplicate *)
  (check int) "one finish" 1 (List.length finish_parts);
  match finish_parts with
  | [ Finish { finish_reason; _ } ] ->
    (check string) "length reason" "length" (Ai_provider.Finish_reason.to_string finish_reason)
  | _ -> fail "expected Finish with length reason"

let test_annotations_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"content":"See sources.","annotations":[{"type":"url_citation","url":"https://example.com","title":"Example"}]},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":3}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let source_parts =
    List.filter
      (function
        | Ai_provider.Stream_part.Source _ -> true
        | _ -> false)
      parts
  in
  (check int) "one source" 1 (List.length source_parts);
  match source_parts with
  | [ Source { url; title; source_type; _ } ] ->
    (check string) "source_type" "url" source_type;
    (check string) "url" "https://example.com" url;
    (check (option string)) "title" (Some "Example") title
  | _ -> fail "expected one Source part"

(* OpenAI-compatible servers (e.g. vLLM) send an explicit [null] for an absent
   [annotations]; upstream types it [.nullish()]. *)
let test_null_annotations_stream () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"id":"gen-null","model":"local/model","choices":[{"index":0,"delta":{"content":"Hi","annotations":null},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let sources =
    List.filter
      (function
        | Ai_provider.Stream_part.Source _ -> true
        | _ -> false)
      parts
  in
  (check int) "no sources" 0 (List.length sources);
  (* Response info must still be read from a chunk carrying [annotations: null]. *)
  match parts with
  | Stream_start _ :: Text { text } :: _ -> (check string) "text preserved" "Hi" text
  | _ -> fail "expected Stream_start then Text"

(* The source index is a cross-delta counter: a null delta must not advance it. *)
let test_null_annotations_do_not_advance_source_index () =
  let events =
    Lwt_stream.of_list
      [
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"annotations":[{"type":"url_citation","url":"https://a.com"}]},"finish_reason":null}]}|};
        make_sse_event {|{"choices":[{"index":0,"delta":{"content":"mid","annotations":null},"finish_reason":null}]}|};
        make_sse_event
          {|{"choices":[{"index":0,"delta":{"annotations":[{"type":"url_citation","url":"https://b.com"}]},"finish_reason":"stop"}]}|};
      ]
  in
  let stream = Ai_provider_openrouter.Convert_stream.transform events ~warnings:[] in
  let parts = collect_stream stream in
  let ids =
    List.filter_map
      (function
        | Ai_provider.Stream_part.Source { id; _ } -> Some id
        | _ -> None)
      parts
  in
  (check (list string)) "consecutive source ids" [ "source-0"; "source-1" ] ids

(* The body fails before the first completion chunk, as a stalled one does,
   then ends like [Http_client.body_lines] after a failed read. *)
let peeked_parts exn =
  let failed = ref false in
  let events =
    Lwt_stream.from (fun () ->
      match !failed with
      | true -> Lwt.return_none
      | false ->
        failed := true;
        Lwt.fail exn)
  in
  let info, events = Lwt_main.run (Ai_provider_openrouter.Convert_stream.peek_response_info events) in
  (check bool) "no response info" true (Option.is_none info);
  collect_stream (Ai_provider_openrouter.Convert_stream.transform events ~warnings:[])

let test_peek_failure_reported () =
  let error =
    Ai_provider.Provider_error.make_timeout ~provider:"openrouter" ~phase:Stream_idle ~elapsed_s:0.2 ~limit_s:0.2
  in
  match List.rev (peeked_parts (Ai_provider.Provider_error.Provider_error error)) with
  | Error { error = { kind = Timeout { phase = Stream_idle; _ }; _ } } :: _ -> ()
  | _ -> fail "expected the parts to end with a Stream_idle error"

let () =
  run "Convert_stream"
    [
      ( "convert_stream",
        [
          test_case "basic_text" `Quick test_basic_text_stream;
          test_case "usage_after_finish_reason" `Quick test_usage_after_finish_reason;
          test_case "usage_cost_metadata" `Quick test_usage_cost_metadata;
          test_case "response_info" `Quick test_response_info_skips_fallback_debug_chunks;
          test_case "peek_failure_reported" `Quick test_peek_failure_reported;
          test_case "reasoning" `Quick test_reasoning_stream;
          test_case "tool_calls" `Quick test_tool_call_stream;
          test_case "done_signal" `Quick test_done_signal;
          test_case "reasoning_details" `Quick test_reasoning_details_stream;
          test_case "encrypted_reasoning" `Quick test_encrypted_reasoning_stream;
          test_case "summary_reasoning" `Quick test_summary_reasoning_stream;
          test_case "error_chunk" `Quick test_error_chunk_stream;
          test_case "finish_override_encrypted_tools" `Quick test_finish_reason_override_encrypted_tool_calls_stream;
          test_case "accumulated_finish_reason" `Quick test_accumulated_finish_reason_on_done;
          test_case "annotations" `Quick test_annotations_stream;
          test_case "annotations_null" `Quick test_null_annotations_stream;
          test_case "annotations_null_source_index" `Quick test_null_annotations_do_not_advance_source_index;
        ] );
    ]
