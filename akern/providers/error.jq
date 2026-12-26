# error.jq: what a failed request's error says, for every provider
# (jq -L akern/providers 'include "error"; …').

# Whether it is for what was asked, so that asking the same again fails again:
# by its HTTP status or the name of its kind, and its message. A 429 is, if the
# request alone is over the limit.
def rejected($code; $why):
  ($code | tostring) as $c
  | ["400", "413", "422", "invalid_request_error", "request_too_large", "context_length_exceeded"] as $theirs
  | ($theirs | index($c)) != null
    or (($c == "429" or $c == "rate_limit_error" or $c == "rate_limit_exceeded") and ($why | ascii_downcase | contains("too large")));

def failed($why; $code): {type:"error", where:"provider", message:$why, rejected:rejected($code; $why)};
