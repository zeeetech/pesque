defmodule PesqueWeb.Xrpc.Errors do
  @moduledoc """
  The one place a reason from the domain becomes an XRPC error.

  Status, name and message are decided here and nowhere else, so two endpoints
  that fail for the same reason answer the same body. Every clause is a reason
  Pesque.RepoServer, Pesque.Accounts or Pesque.Blob can actually answer; a
  reason without a clause fails loudly rather than turning into a generic
  answer no client can act on.
  """

  alias Pesque.{Blob, Commit}

  # Every way a DPoP proof fails to answer for a request. They share a status,
  # a name and a message, and a client is not told which part was wrong: a
  # proof that does not verify is a proof that does not verify.
  @dpop_proof_failures [
    :missing_dpop_proof,
    :invalid_dpop_proof,
    :unsupported_jwk,
    :htm_mismatch,
    :htu_mismatch,
    :missing_jti,
    :missing_iat,
    :expired_dpop_proof,
    :ath_mismatch,
    :ath_not_allowed,
    :malformed_jwt,
    :dpop_key_mismatch
  ]

  @spec to_xrpc(term()) :: {integer(), String.t(), String.t()}

  def to_xrpc(:record_exists),
    do: {400, "InvalidRecordKey", "a record already exists at that key"}

  def to_xrpc(:invalid_collection), do: {400, "InvalidRequest", "collection is not a valid NSID"}
  def to_xrpc(:invalid_rkey), do: {400, "InvalidRecordKey", "rkey is not valid"}

  def to_xrpc({:type_mismatch, found, collection}),
    do: {400, "InvalidRequest", "record $type #{found} is not #{collection}"}

  def to_xrpc(:invalid_link), do: {400, "InvalidRequest", "a $link is not a parseable CID"}
  def to_xrpc(:invalid_bytes), do: {400, "InvalidRequest", "a $bytes value is not valid base64"}

  def to_xrpc(:unencodable),
    do: {400, "InvalidRequest", "record holds a value DAG-CBOR cannot encode"}

  def to_xrpc(:record_not_found), do: {400, "RecordNotFound", "no record at that key"}

  def to_xrpc(:invalid_swap),
    do: {400, "InvalidSwap", "swapCommit does not match the current repo commit"}

  def to_xrpc(:invalid_writes), do: {400, "InvalidRequest", "writes must be an array"}

  def to_xrpc(:too_many_ops),
    do:
      {400, "InvalidRequest", "a commit cannot contain more than #{Commit.max_ops()} operations"}

  def to_xrpc(:record_too_large),
    do: {400, "InvalidRequest", "record is larger than #{Commit.max_record_bytes()} bytes"}

  def to_xrpc(:commit_too_large),
    do:
      {400, "InvalidRequest", "commit blocks are larger than #{Commit.max_blocks_bytes()} bytes"}

  def to_xrpc(:frame_too_large),
    do: {400, "InvalidRequest", "commit frame is larger than #{Commit.max_frame_bytes()} bytes"}

  def to_xrpc(:sync_too_large),
    do: {400, "InvalidRequest", "sync CAR is larger than 10000 bytes"}

  def to_xrpc(:invalid_write),
    do: {400, "InvalidRequest", "a write is not a create, update or delete"}

  def to_xrpc({:unsupported_write, type}),
    do: {400, "InvalidRequest", "write action #{type} is not supported"}

  def to_xrpc(:invalid_audience),
    do: {400, "InvalidRequest", "aud must be a DID or a did#serviceId reference"}

  def to_xrpc(:invalid_lxm),
    do: {400, "InvalidRequest", "lxm must be a valid NSID"}

  def to_xrpc(:bad_expiration),
    do: {400, "BadExpiration", "the requested expiration is in the past or too far ahead"}

  def to_xrpc(:account_exists),
    do: {400, "AccountExists", "this server already hosts its account"}

  def to_xrpc(:unsupported_did),
    do: {400, "UnsupportedDomain", "did must be a did:web this server serves for the handle"}

  def to_xrpc(:invalid_car),
    do: {400, "InvalidRequest", "the CAR could not be read as a repo"}

  def to_xrpc(:handle_not_available),
    do: {400, "HandleNotAvailable", "handle is already taken on this server"}

  # A handle that is not `label.<handle_domain>` is not one this server hosts,
  # which the client answers to by picking a name on the server's domain rather
  # than a different name. Kept apart from :handle_not_available so the two
  # cases do not share one opaque refusal.
  def to_xrpc(:handle_not_under_domain),
    do: {400, "InvalidHandle", "handle is not under this server's handle domain"}

  # Importing a DID or moving a did:plc handle to a foreign domain requires the
  # handle to resolve to the DID, in both directions. A handle that resolves to
  # nothing or to another DID, and a DID document that does not name the handle,
  # are each refused before a row is written.
  def to_xrpc(:invalid_handle),
    do: {400, "InvalidHandle", "handle is not a valid handle"}

  def to_xrpc(:disallowed_handle),
    do: {400, "InvalidHandle", "handle is under a domain that cannot resolve"}

  def to_xrpc(:handle_unresolved),
    do: {400, "HandleNotFound", "the handle does not resolve to a DID"}

  def to_xrpc(:handle_mismatch),
    do: {400, "HandleNotFound", "the handle resolves to a different DID"}

  def to_xrpc(:handle_not_claimed),
    do: {400, "UnresolvableDid", "the DID document does not claim the handle"}

  def to_xrpc(:key_unavailable),
    do: {500, "InternalServerError", "the server signing key could not be loaded"}

  # The PLC directory. A refused or unreachable submission is a server-side
  # failure: the account was not created, and a retry is the client's move.
  def to_xrpc(reason)
      when reason == :plc_unreachable or
             (is_tuple(reason) and elem(reason, 0) == :plc_unreachable),
      do: {500, "InternalServerError", "the PLC directory could not be reached"}

  def to_xrpc({:plc_status, _status}),
    do: {500, "InternalServerError", "the PLC directory refused the operation"}

  def to_xrpc(:plc_operation_missing),
    do: {500, "InternalServerError", "the account has no PLC operation to update"}

  def to_xrpc({:rotation_key_unreadable, _reason}),
    do: {500, "InternalServerError", "the account rotation key could not be read"}

  def to_xrpc(:pds_mismatch),
    do: {400, "InvalidRequest", "the DID document does not point at this server"}

  def to_xrpc(:pds_missing),
    do: {400, "InvalidRequest", "the DID document names no atproto_pds service"}

  # An operation a migrating account submitted. Each is a constraint this
  # server puts on the identity before it lets the directory see the operation,
  # so each names the one field that did not hold rather than a generic refusal.
  def to_xrpc(:plc_operation_invalid),
    do: {400, "InvalidRequest", "operation is not a valid PLC operation"}

  def to_xrpc(:plc_endpoint_mismatch),
    do: {400, "InvalidRequest", "the operation's PDS endpoint is not this server"}

  def to_xrpc(:plc_signing_key_mismatch),
    do: {400, "InvalidRequest", "the operation's signing key is not this account's"}

  def to_xrpc(:plc_handle_mismatch),
    do: {400, "InvalidRequest", "the operation does not claim this account's handle"}

  def to_xrpc(:not_a_plc_account),
    do: {400, "InvalidRequest", "this account is not a did:plc identity"}

  # An import proves control of the DID it claims with a service-auth token
  # signed by the DID's own key. A token that does not verify, does not name
  # this server, or is for another method proves nothing, so it is refused the
  # same way a missing one is.
  def to_xrpc(:invalid_service_auth),
    do: {401, "AuthenticationRequired", "a valid service auth token is required"}

  def to_xrpc(:unresolvable_did),
    do: {400, "UnresolvableDid", "the DID does not resolve"}

  def to_xrpc(:invalid_did), do: {400, "InvalidRequest", "did is not a valid DID"}

  def to_xrpc(:wrong_account_did),
    do: {400, "InvalidRequest", "did must be the authenticated account"}

  def to_xrpc(:invalid_password),
    do: {401, "AuthenticationRequired", "the account password is wrong"}

  def to_xrpc(:invalid_token),
    do: {401, "InvalidToken", "the token is unknown, already used, or for another account"}

  def to_xrpc(:expired_token), do: {401, "ExpiredToken", "the token has expired"}

  # Issuing any single-use code (a deletion, an email confirmation or update, a
  # password reset, a PLC operation signature) can fail the same one way: the
  # insert did not land. One reason serves the one table the flows share.
  def to_xrpc(:token_failed),
    do: {500, "InternalServerError", "a single-use token could not be issued"}

  def to_xrpc(:email_not_sent),
    do: {502, "EmailNotSent", "the account token email could not be sent"}

  # confirmEmail and resetPassword both spend a code the request endpoint
  # issued. Configured delivery carries it to the account holder, with the CLI
  # as operator fallback; these are the refusals of the two flows' own shapes.
  def to_xrpc(:invalid_email),
    do: {400, "InvalidEmail", "the email does not match the account it confirms"}

  # updateEmail needs a code when the current address is confirmed, and this is
  # a missing one rather than a wrong one: the caller skipped requestEmailUpdate.
  def to_xrpc(:token_required),
    do: {400, "TokenRequired", "a token from requestEmailUpdate is required"}

  def to_xrpc(:email_auth_factor_requires_verified_email),
    do: {400, "InvalidRequest", "Please change and verify your email before enabling OTP"}

  def to_xrpc(:invalid_email_auth_factor),
    do: {400, "InvalidRequest", "emailAuthFactor must be a boolean"}

  def to_xrpc(:auth_factor_required),
    do: {401, "AuthFactorTokenRequired", "an email authentication factor token is required"}

  # A did:plc account moving out needs this server to sign the operation, and
  # the signature is gated on the code requestPlcOperationSignature issued.
  # An unknown, spent or foreign code is the same refusal the deletion token
  # gives; a missing one names the step the caller skipped.
  def to_xrpc(:plc_token_required),
    do: {400, "InvalidRequest", "a plc operation token is required; request one first"}

  def to_xrpc(:session_not_issued),
    do: {500, "InternalServerError", "the session could not be issued"}

  def to_xrpc(:app_password_name_taken),
    do: {400, "InvalidRequest", "an app password with that name already exists"}

  def to_xrpc(:app_password_name_required),
    do: {400, "InvalidRequest", "a name is required"}

  def to_xrpc(:app_password_not_created),
    do: {500, "InternalServerError", "the app password could not be created"}

  def to_xrpc(:password_too_short),
    do: {400, "InvalidRequest", "password must be at least 8 characters"}

  def to_xrpc(:email_required), do: {400, "InvalidRequest", "an email is required"}

  def to_xrpc(:email_taken),
    do: {400, "InvalidRequest", "email is already used as a handle on this server"}

  def to_xrpc(:invalid_invite_code),
    do:
      {400, "InvalidInviteCode",
       "the invitation code is invalid, exhausted, or for another account"}

  def to_xrpc(:invite_code_required),
    do:
      {400, "InvalidInviteCode", "this server is invite only, so an invitation code is required"}

  def to_xrpc(:invalid_code_count),
    do: {400, "InvalidRequest", "codeCount must be a positive integer"}

  def to_xrpc(:invalid_use_count),
    do: {400, "InvalidRequest", "useCount must be a positive integer"}

  def to_xrpc(:missing_fields), do: {400, "InvalidRequest", "account could not be created"}
  def to_xrpc(:wrong_repo), do: {400, "InvalidRequest", "repo must be the authenticated account"}

  def to_xrpc(:account_deactivated),
    do: {400, "InvalidRequest", "the account is deactivated and must be activated first"}

  def to_xrpc(:account_not_updated),
    do: {500, "InternalServerError", "the account status could not be recorded"}

  def to_xrpc(:empty), do: {400, "InvalidRequest", "blob body is empty"}

  def to_xrpc(:too_large),
    do: {400, "InvalidRequest", "blob is larger than #{Blob.max_bytes()} bytes"}

  def to_xrpc(:unwritable), do: {500, "InternalServerError", "blob could not be written to disk"}
  def to_xrpc(:not_found), do: {400, "BlobNotFound", "no blob at that CID for this repo"}

  # SQLite has one writer, so a commit that loses the race for the write lock is
  # a retry, not a failure. 503 is what tells a client to come back rather than
  # treat the write as lost; the commit either happened or it did not, and
  # neither answer is knowable from here.
  def to_xrpc(:busy), do: {503, "InternalServerError", "the repo is busy, retry the request"}
  def to_xrpc(:event_seq_taken), do: to_xrpc(:busy)

  # The Registry reaps a dead process's entry asynchronously, and
  # RepoSupervisor.ensure_started/1 gives up waiting on that gap rather than
  # hand a caller a pid that is gone. Like :busy, a retry is the client's move:
  # the repo was starting, not refusing.
  def to_xrpc(:unavailable),
    do: {503, "InternalServerError", "the repo is starting, retry the request"}

  # The authentication plug. A rejected token, a missing or wrong DPoP proof
  # and a scope that does not reach the route are three different answers,
  # because a client can act on all three differently: get a new token, send
  # the nonce back, or ask for a scope it was not granted.
  def to_xrpc(:no_bearer_token),
    do: {401, "AuthenticationRequired", "a valid access token is required"}

  def to_xrpc(:malformed_authorization),
    do: {401, "AuthenticationRequired", "a valid access token is required"}

  def to_xrpc(:rejected_token),
    do: {401, "AuthenticationRequired", "a valid access token is required"}

  def to_xrpc(:unknown_account),
    do: {401, "AuthenticationRequired", "a valid access token is required"}

  def to_xrpc({:insufficient_scope, permission}),
    do: {403, "InsufficientScope", "this token does not grant #{permission}"}

  # The error name is the OAuth code `use_dpop_nonce`, not this surface's
  # `AuthenticationRequired`, because it is the string a client switches on to
  # know it should retry with the nonce instead of giving up: the reference PDS
  # answers the same XRPC body, and clients written against it (proto_rune among
  # them) match on it. A 401 under the generic auth name reads as a dead token.
  def to_xrpc(:use_dpop_nonce),
    do: {401, "use_dpop_nonce", "the DPoP proof needs the server nonce"}

  def to_xrpc(reason) when reason in @dpop_proof_failures,
    do: {401, "AuthenticationRequired", "a valid DPoP proof is required for this request"}

  # The entryway. An unknown method with no proxy header is the same 501 the
  # catch-all always answered; a named target that cannot be reached or is not
  # usable is the caller's to fix, except for a failure to mint the service
  # token, which is this server's. The target's own status is never mapped
  # here: a non-2xx from the upstream is passed through untouched.
  def to_xrpc(:missing_proxy), do: {501, "MethodNotImplemented", "unknown XRPC method"}

  def to_xrpc(:invalid_proxy),
    do: {400, "InvalidRequest", "atproto-proxy must be a did#serviceId reference"}

  def to_xrpc(:invalid_nsid), do: {400, "InvalidRequest", "not a valid XRPC method name"}

  def to_xrpc(:proxy_target_unresolved),
    do: {400, "InvalidRequest", "the proxy target DID could not be resolved"}

  def to_xrpc(:service_not_found),
    do: {400, "InvalidRequest", "the proxy target names no such service"}

  def to_xrpc(:invalid_service_endpoint),
    do: {400, "InvalidRequest", "the proxy target's service endpoint is not usable"}

  def to_xrpc(:proxy_forbidden_address),
    do: {400, "InvalidRequest", "the proxy target is not a permitted address"}

  def to_xrpc(:proxy_unreachable),
    do: {502, "UpstreamFailure", "the proxy target could not be reached"}

  def to_xrpc(:proxy_timeout),
    do: {504, "UpstreamTimeout", "the proxy target did not answer in time"}

  def to_xrpc(:proxy_response_too_large),
    do: {502, "UpstreamFailure", "the proxy target's response was too large"}

  def to_xrpc(:service_auth_failed),
    do: {500, "InternalServerError", "a service token could not be minted"}

  def to_xrpc(:preferences_too_large),
    do: {400, "InvalidRequest", "preferences are larger than the limit"}

  def to_xrpc(:preferences_not_stored),
    do: {500, "InternalServerError", "preferences could not be stored"}

  def to_xrpc(:invalid_space_uri),
    do: {400, "InvalidSpaceUri", "invalid space URI"}

  def to_xrpc(:space_not_found), do: {400, "SpaceNotFound", "space not found"}

  def to_xrpc(:space_already_exists),
    do: {400, "SpaceAlreadyExists", "space already exists"}

  def to_xrpc(:space_deleted), do: {400, "SpaceDeleted", "space has been deleted"}

  def to_xrpc(:unsupported_policy),
    do: {400, "UnsupportedPolicy", "unsupported space policy"}

  def to_xrpc(:invalid_policy), do: {400, "InvalidRequest", "invalid space policy"}

  def to_xrpc(:invalid_members), do: {400, "InvalidRequest", "invalid members list"}

  def to_xrpc(:not_memberspace),
    do: {400, "InvalidRequest", "space does not use a memberspace policy"}

  def to_xrpc(:app_not_authorized),
    do: {400, "AppNotAuthorized", "application not authorized for this space"}

  def to_xrpc(:not_authorized), do: {400, "NotAuthorized", "not authorized for this space"}

  def to_xrpc(:forbidden_repo), do: {403, "Forbidden", "repo must match authenticated user"}

  def to_xrpc(:policy_record_forbidden),
    do: {400, "InvalidRequest", "cannot directly write policy records"}

  def to_xrpc(:too_many_writes),
    do: {400, "InvalidRequest", "too many writes (max 200)"}

  def to_xrpc(:bad_record_swap), do: {400, "BadRecordSwap", "record CID did not match swapCid"}

  def to_xrpc(:space_record_not_found),
    do: {400, "RecordNotFound", "record not found"}

  def to_xrpc(:space_record_already_exists),
    do: {400, "RecordAlreadyExists", "record already exists"}

  def to_xrpc(:future_rev),
    do: {400, "FutureRev", "revision timestamp is too far in the future"}

  def to_xrpc(:upstream_failure),
    do: {502, "UpstreamFailure", "upstream managing app failed"}

  def to_xrpc(:invalid_space_mac),
    do: {400, "InvalidSpaceMac", "invalid space commit MAC"}

  def to_xrpc(:invalid_credential),
    do: {400, "InvalidCredential", "invalid space sync credential"}

  def to_xrpc(:bad_space_audience),
    do: {401, "BadSpaceAudience", "space credential audience mismatch"}

  def to_xrpc(:invalid_delegation_token),
    do: {400, "InvalidDelegationToken", "invalid delegation token"}

  def to_xrpc(:registration_not_confirmed),
    do: {400, "RegistrationNotConfirmed", "space notification registration not confirmed"}

  def to_xrpc(:repo_deactivated),
    do: {400, "RepoDeactivated", "space host account is deactivated"}

  def to_xrpc(:blob_not_found), do: {404, "BlobNotFound", "Blob not found"}

  def to_xrpc(:invalid_cid), do: {400, "InvalidRequest", "Invalid CID"}

  def to_xrpc(:invalid_request), do: {400, "InvalidRequest", "Invalid request"}

  def to_xrpc({:invalid_request, msg}), do: {400, "InvalidRequest", msg}

  def to_xrpc(:credential_revoked),
    do: {401, "CredentialRevoked", "Space sync credential has been revoked"}

  def to_xrpc(:jwt_replayed),
    do: {401, "InvalidToken", "JWT has already been used"}

  def to_xrpc(:bad_jwt_iss),
    do: {401, "InvalidToken", "JWT issuer does not match expected identity"}

  def to_xrpc(:bad_jwt_audience),
    do: {401, "InvalidToken", "JWT audience does not match this server"}

  def to_xrpc(:bad_space_signature),
    do: {401, "InvalidToken", "HTTP message signature verification failed"}

  def to_xrpc(:invalid_archive),
    do: {400, "InvalidRequest", "Space archive could not be parsed or validated"}

  # The WWW-Authenticate header RFC 9449 and the atproto profile require on a
  # refused request. It is what a client reads to tell the three failures
  # apart, so it is decided here next to the status rather than in the plug
  # that sends it.
  @spec to_challenge(term()) :: String.t()

  def to_challenge(:no_bearer_token), do: "DPoP"
  def to_challenge(:malformed_authorization), do: "DPoP"

  def to_challenge(reason)
      when reason in [:rejected_token, :invalid_token, :expired_token, :unknown_account],
      do: ~s(DPoP error="invalid_token")

  def to_challenge(:bad_space_audience), do: ~s(DPoP error="invalid_token")

  def to_challenge(reason)
      when reason in [
             :invalid_credential,
             :credential_revoked,
             :bad_space_signature,
             :jwt_replayed,
             :bad_jwt_iss,
             :bad_jwt_audience
           ],
      do: ~s(Atproto-Space-Credential error="invalid_token")

  def to_challenge(:use_dpop_nonce),
    do:
      ~s(DPoP error="use_dpop_nonce", error_description="retry with the DPoP-Nonce from this response")

  def to_challenge(reason) when reason in @dpop_proof_failures,
    do: ~s(DPoP error="invalid_dpop_proof")

  def to_challenge({:insufficient_scope, _permission}),
    do: ~s(DPoP error="insufficient_scope")
end
