(** OpenRouter usage conversion with extended metrics. *)

type prompt_tokens_details = {
  cached_tokens : int option;
  cache_write_tokens : int option;
}

type completion_tokens_details = { reasoning_tokens : int option }

type cost_details = { upstream_inference_cost : float option }

type openrouter_usage = {
  prompt_tokens : int option;
  completion_tokens : int option;
  total_tokens : int option;
  prompt_tokens_details : prompt_tokens_details option;
  completion_tokens_details : completion_tokens_details option;
  cost : float option;
  cost_details : cost_details option;
  is_byok : bool option;
}

val openrouter_usage_of_json : Jsonkit.t -> openrouter_usage

(** Extended usage metadata for OpenRouter responses. *)
type openrouter_usage_metadata = {
  cache_read_tokens : int;
  cache_write_tokens : int;
  reasoning_tokens : int;
  cost : float option;
  upstream_inference_cost : float option;
  is_byok : bool option;
    (** [Some true] when the request used the caller's own provider key
        (BYOK): [cost] is then only OpenRouter's fee, and
        [upstream_inference_cost] is what the provider charged. [Some false]
        when it did not: [cost] is then the total charge. [None] when the
        response does not say. *)
}

type _ Ai_provider.Provider_options.key += Openrouter_usage : openrouter_usage_metadata Ai_provider.Provider_options.key

(** Convert to standard SDK usage. *)
val to_usage : openrouter_usage -> Ai_provider.Usage.t

(** Extract extended metadata from usage (defaults to zeros/None if fields are absent). *)
val to_metadata : openrouter_usage -> openrouter_usage_metadata
