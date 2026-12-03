open Alcotest

let test_basic_usage () =
  let json = Yojson.Basic.from_string {|{"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150}|} in
  let usage = Ai_provider_openrouter.Convert_usage.openrouter_usage_of_json json in
  let sdk_usage = Ai_provider_openrouter.Convert_usage.to_usage usage in
  (check int) "input_tokens" 100 sdk_usage.input_tokens;
  (check int) "output_tokens" 50 sdk_usage.output_tokens;
  (check (option int)) "total_tokens" (Some 150) sdk_usage.total_tokens

let test_usage_with_nested_details () =
  let json =
    Yojson.Basic.from_string
      {|{
        "prompt_tokens": 200,
        "completion_tokens": 100,
        "total_tokens": 300,
        "prompt_tokens_details": { "cached_tokens": 150 },
        "completion_tokens_details": { "reasoning_tokens": 30 },
        "cost": 0.005,
        "cost_details": { "upstream_inference_cost": 0.004 }
      }|}
  in
  let usage = Ai_provider_openrouter.Convert_usage.openrouter_usage_of_json json in
  let metadata = Ai_provider_openrouter.Convert_usage.to_metadata usage in
  (check int) "cache_read_tokens" 150 metadata.cache_read_tokens;
  (check int) "reasoning_tokens" 30 metadata.reasoning_tokens;
  (check (option (float 0.))) "cost" (Some 0.005) metadata.cost;
  (check (option (float 0.))) "upstream_inference_cost" (Some 0.004) metadata.upstream_inference_cost

let test_usage_missing_details () =
  let json = Yojson.Basic.from_string {|{"prompt_tokens": 10, "completion_tokens": 5}|} in
  let usage = Ai_provider_openrouter.Convert_usage.openrouter_usage_of_json json in
  let metadata = Ai_provider_openrouter.Convert_usage.to_metadata usage in
  (check int) "cache_read_tokens defaults" 0 metadata.cache_read_tokens;
  (check int) "reasoning_tokens defaults" 0 metadata.reasoning_tokens;
  (check (option (float 0.))) "cost" None metadata.cost;
  (check (option (float 0.))) "upstream_inference_cost" None metadata.upstream_inference_cost;
  (check (option bool)) "is_byok" None metadata.is_byok

(* With BYOK, [cost] is only OpenRouter's fee and the provider's charge is
   the upstream cost. Without it, both fields hold the total charge. *)
let test_usage_is_byok () =
  let metadata json =
    Ai_provider_openrouter.Convert_usage.to_metadata
      (Ai_provider_openrouter.Convert_usage.openrouter_usage_of_json (Yojson.Basic.from_string json))
  in
  let byok = metadata {|{"cost":0.001,"is_byok":true,"cost_details":{"upstream_inference_cost":0.02}}|} in
  (check (option bool)) "byok" (Some true) byok.is_byok;
  (check (option (float 0.))) "byok cost" (Some 0.001) byok.cost;
  (check (option (float 0.))) "byok upstream_inference_cost" (Some 0.02) byok.upstream_inference_cost;
  let not_byok = metadata {|{"cost":0.0000038,"is_byok":false,"cost_details":{"upstream_inference_cost":0.0000038}}|} in
  (check (option bool)) "not byok" (Some false) not_byok.is_byok;
  (check (option (float 0.))) "not byok cost" (Some 0.0000038) not_byok.cost;
  (check (option (float 0.))) "not byok upstream_inference_cost" (Some 0.0000038) not_byok.upstream_inference_cost

let test_usage_total_tokens_computed () =
  let json = Yojson.Basic.from_string {|{"prompt_tokens": 10, "completion_tokens": 5}|} in
  let usage = Ai_provider_openrouter.Convert_usage.openrouter_usage_of_json json in
  let sdk_usage = Ai_provider_openrouter.Convert_usage.to_usage usage in
  (check (option int)) "total_tokens computed" (Some 15) sdk_usage.total_tokens

let () =
  run "Convert_usage"
    [
      ( "convert_usage",
        [
          test_case "basic_usage" `Quick test_basic_usage;
          test_case "nested_details" `Quick test_usage_with_nested_details;
          test_case "missing_details" `Quick test_usage_missing_details;
          test_case "is_byok" `Quick test_usage_is_byok;
          test_case "total_tokens_computed" `Quick test_usage_total_tokens_computed;
        ] );
    ]
